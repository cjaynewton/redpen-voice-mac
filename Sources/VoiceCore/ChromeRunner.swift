import Foundation

public struct ChromeError: Error {
    public let code: Int
    public let message: String
    public let refused: Bool

    public init(_ code: Int, message: String = "") {
        self.code = code
        refused = code != -1743 && (code == 12 || message.localizedCaseInsensitiveContains("Apple Events")
            || message.localizedCaseInsensitiveContains("turned off"))
        self.message = code == -1743 ? "not authorized (-1743)" : refused ? "Apple Events turned off (12)" : "(\(code))"
    }
}

public protocol ChromeSession {
    func windows() throws -> [Int]
    func tabIDs(in window: Int) throws -> [Int]
    func tabURLs(in window: Int) throws -> [String]
    func activeTabIndex(in window: Int) throws -> Int
    func execute(window: Int, tab: Int, js: String) throws -> String?
}

public enum ChromeRunner {
    public struct Reply {
        public let status: Int32
        public let output, error: String
        public init(_ output: String = "") { self.output = output; status = 0; error = "" }
        init(error: Error) { status = 1; output = ""; self.error = (error as? ChromeError ?? ChromeError(-1700)).message }
    }

    private static func count(_ value: String) throws -> Int {
        guard let n = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw ChromeError(-1700) }
        return n
    }

    public static func discover(js: String, excluded: Set<Int>, sites: [String]? = nil, session: ChromeSession,
                                permitted: () -> Bool, journal: (String) -> Void) -> Reply {
        var fronts = [(Int, Int)](), likely = [(Int, Int)](), others = [(Int, Int)]()
        var found = [String](), slow = false, refused = false
        do {
            guard permitted() else { return Reply() }
            for window in try session.windows() {
                guard permitted() else { return Reply() }
                do {
                    let ids = try session.tabIDs(in: window)
                    let urls = try session.tabURLs(in: window)
                    guard ids.count == urls.count else { throw ChromeError(-1728) }
                    let active = try session.activeTabIndex(in: window)
                    for (i, id) in ids.enumerated() {
                        if i + 1 == active { fronts.append((window, id)) }
                        else if (sites ?? BrowserMedia.mediaSites).contains(where: { urls[i].localizedCaseInsensitiveContains($0) }) {
                            likely.append((window, id))
                        } else { others.append((window, id)) }
                    }
                } catch {
                    let issue = error as? ChromeError ?? ChromeError(-1700)
                    journal("?window:\(issue.code)")
                    if issue.code == -1743 { throw issue }
                }
            }

            for (window, id) in fronts + likely + others {
                guard permitted() else { return Reply() }
                guard !excluded.contains(id) else { continue }
                journal(String(id))
                do {
                    let n = try session.execute(window: window, tab: id, js: js).map(count) ?? 0
                    journal("=\(id):\(n)")
                    if n > 0 { found.append("\(id):\(n)") }
                } catch {
                    let issue = error as? ChromeError ?? ChromeError(-1700)
                    journal("?\(id):\(issue.code)")
                    if issue.code == -1743 { throw issue }
                    if issue.code == -1712 { slow = true; journal("!\(id)") }
                    if issue.refused { refused = true }
                }
            }
            if slow { found.append("slow") }
            if refused { found.append("refused") }
            return Reply(found.joined(separator: ","))
        } catch { return Reply(error: error) }
    }

    public static func page(tab: Int, js: String, session: ChromeSession) -> Reply {
        do {
            for window in try session.windows() where try session.tabIDs(in: window).contains(tab) {
                guard let value = try session.execute(window: window, tab: tab, js: js) else { return Reply() }
                return Reply(String(try count(value)))
            }
            return Reply()
        } catch { return Reply(error: error) }
    }
}

/// One worker's monotonic deadline and in-memory journal. A caller can take the journal and leave
/// immediately while a previously dispatched Apple event finishes on the worker.
public final class ChromeAsk: @unchecked Sendable {
    private let lock = NSLock()
    private let deadline: () -> TimeInterval
    private var stopped = false
    private var lines: [String] = []
    private var reply: ChromeRunner.Reply?

    public init(deadline: @escaping () -> TimeInterval) { self.deadline = deadline }

    public var remaining: TimeInterval {
        lock.withLock { stopped ? 0 : max(0, deadline() - ProcessInfo.processInfo.systemUptime) }
    }

    public func record(_ line: String) {
        lock.withLock {
            if !stopped && ProcessInfo.processInfo.systemUptime < deadline() { lines.append(line) }
        }
    }

    public struct Result {
        public let status: Int32
        public let output, error: String
        public let timedOut: Bool
        public let journal: [String]
    }

    public func run(_ work: @escaping () -> ChromeRunner.Reply) -> Result {
        let finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            defer { finished.signal() }
            guard self.remaining > 0 else { return }
            let result = work()
            self.lock.withLock {
                if !self.stopped && self.deadline() > ProcessInfo.processInfo.systemUptime { self.reply = result }
            }
        }
        while true {
            let left = remaining
            if left <= 0 || finished.wait(timeout: .now() + min(left, 0.05)) == .success { break }
        }
        return lock.withLock {
            stopped = true
            return Result(status: reply?.status ?? 1, output: reply?.output ?? "", error: reply?.error ?? "",
                          timedOut: reply == nil, journal: lines)
        }
    }
}
