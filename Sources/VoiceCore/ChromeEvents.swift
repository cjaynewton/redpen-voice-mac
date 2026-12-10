import Foundation

/// Chrome's scripting dictionary, addressed to a running process, with no Launch Services lookup.
public struct ChromeEvents: ChromeSession {
    private typealias Descriptor = NSAppleEventDescriptor
    private let target: Descriptor
    private let ask: ChromeAsk

    public init(pid: pid_t, ask: ChromeAsk) {
        target = Descriptor(processIdentifier: pid)
        self.ask = ask
    }

    private func code(_ s: String) -> FourCharCode {
        s.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) }
    }

    private func object(_ kind: String, _ form: String, _ value: Descriptor, in parent: Descriptor) throws -> Descriptor {
        let record = Descriptor.record()
        record.setDescriptor(Descriptor(typeCode: code(kind)), forKeyword: code("want"))
        record.setDescriptor(Descriptor(enumCode: code(form)), forKeyword: code("form"))
        record.setDescriptor(value, forKeyword: code("seld"))
        record.setDescriptor(parent, forKeyword: code("from"))
        guard let spec = record.coerce(toDescriptorType: code("obj ")) else { throw ChromeError(-1700) }
        return spec
    }

    private func every(_ kind: String, in parent: Descriptor) throws -> Descriptor {
        var ordinal = code("all ")
        guard let all = Descriptor(descriptorType: code("abso"), bytes: &ordinal, length: 4) else { throw ChromeError(-1700) }
        return try object(kind, "indx", all, in: parent)
    }

    private func window(_ id: Int) throws -> Descriptor {
        try object("cwin", "ID  ", Descriptor(string: String(id)), in: .null())
    }

    private func send(_ eventClass: String, _ id: String, to object: Descriptor, js: String? = nil) throws -> Descriptor? {
        let event = Descriptor(eventClass: code(eventClass), eventID: code(id), targetDescriptor: target,
                               returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(object, forKeyword: code("----"))
        if let js { event.setParam(Descriptor(string: js), forKeyword: code("JvSc")) }

        // Apple event timeouts use ticks. Rounding down also avoids sending with a zero-tick timeout.
        let ticks = floor(min(1, ask.remaining) * 60)
        guard ticks >= 1 else { throw ChromeError.outOfTime }
        let reply: Descriptor
        do { reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: ticks / 60) }
        catch { throw ChromeError((error as NSError).code, message: error.localizedDescription) }
        if let error = reply.paramDescriptor(forKeyword: code("errn")), error.int32Value != 0 {
            throw ChromeError(Int(error.int32Value), message: reply.paramDescriptor(forKeyword: code("errs"))?.stringValue ?? "")
        }
        return reply.paramDescriptor(forKeyword: code("----"))
    }

    private func property(_ name: String, of parent: Descriptor) throws -> Descriptor {
        let prop = try object("prop", "prop", Descriptor(typeCode: code(name)), in: parent)
        guard let value = try send("core", "getd", to: prop) else { throw ChromeError(-1700) }
        return value
    }

    private func strings(_ list: Descriptor) throws -> [String] {
        guard list.descriptorType == code("list") else { throw ChromeError(-1700) }
        return try (0..<list.numberOfItems).map { index in
            guard let value = list.atIndex(index + 1)?.stringValue else { throw ChromeError(-1700) }
            return value
        }
    }

    private func ids(of group: Descriptor) throws -> [Int] {
        try strings(property("ID  ", of: group)).map {
            guard let id = Int($0) else { throw ChromeError(-1700) }
            return id
        }
    }

    public func windows() throws -> [Int] { try ids(of: every("cwin", in: .null())) }
    public func tabIDs(in id: Int) throws -> [Int] { try ids(of: every("CrTb", in: window(id))) }
    public func tabURLs(in id: Int) throws -> [String] { try strings(property("URL ", of: every("CrTb", in: window(id)))) }
    public func activeTabIndex(in id: Int) throws -> Int {
        guard let text = try property("acTI", of: window(id)).stringValue, let index = Int(text) else { throw ChromeError(-1700) }
        return index
    }

    public func execute(window id: Int, tab: Int, js: String) throws -> String? {
        let tabSpec = try object("CrTb", "ID  ", Descriptor(string: String(tab)), in: window(id))
        guard let value = try send("CrSu", "ExJa", to: tabSpec, js: js), value.descriptorType != code("null"),
              !(value.descriptorType == code("type") && value.typeCodeValue == code("msng")) else { return nil }
        guard let text = value.stringValue else { throw ChromeError(-1700) }
        return text
    }
}
