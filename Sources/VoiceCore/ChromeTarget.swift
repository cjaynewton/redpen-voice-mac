import Foundation

public struct ChromeTarget: Equatable {
    public let pid: pid_t
    public let ownsSound, wasLast, automated, regular: Bool
    public let started: UInt64

    public init(pid: pid_t, ownsSound: Bool, wasLast: Bool, automated: Bool, regular: Bool, started: UInt64) {
        self.pid = pid
        self.ownsSound = ownsSound
        self.wasLast = wasLast
        self.automated = automated
        self.regular = regular
        self.started = started
    }

    /// One Chrome process. The start time keeps a process id that was reused from matching.
    public struct Identity: Equatable, Sendable {
        public let pid: pid_t
        public let started: UInt64
        public init(pid: pid_t, started: UInt64) { self.pid = pid; self.started = started }
    }

    public var identity: Identity { Identity(pid: pid, started: started) }

    public static let mainExecutableSuffix = "/Contents/MacOS/Google Chrome"

    /// macOS can move a running browser into a code-sign clone while Chrome waits to restart after an update.
    /// A harness using an explicit suffix only matches its own browser executable.
    public static func matchesBrowserProcess(path: String, bundleIdentifier: String? = nil,
                                             executableURLPath: String? = nil, suffix: String? = nil) -> Bool {
        if let suffix { return path.hasSuffix(suffix) }
        guard path.hasSuffix(mainExecutableSuffix) else { return false }
        if path.hasSuffix("/Google Chrome.app" + mainExecutableSuffix)
            || path.hasSuffix("/Google Chrome.app.bundle" + mainExecutableSuffix) { return true }
        return bundleIdentifier == BrowserMedia.chromeBundleID
            && executableURLPath?.hasSuffix(mainExecutableSuffix) != false
    }

    /// Launch arguments that could not be read count as automated, so a Chrome that can be read ranks ahead.
    public static func isAutomated(arguments: [String]?) -> Bool {
        guard let arguments else { return true }
        let flags = ["--headless", "--remote-debugging-pipe", "--remote-debugging-port", "--enable-automation", "--user-data-dir"]
        return arguments.contains { flags.contains(String($0.prefix { $0 != "=" })) }
    }

    /// Launch arguments from a KERN_PROCARGS2 buffer: argc, the executable path, NUL padding, then argc
    /// NUL-terminated arguments. Nil when the buffer is too short to hold them, never a trap.
    public static func arguments(procargs bytes: [UInt8]) -> [String]? {
        let header = MemoryLayout<Int32>.size
        guard bytes.count > header else { return nil }
        let count = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        let data = bytes[header...]
        guard count > 0, let pathEnd = data.firstIndex(of: 0),
              var start = data[pathEnd...].firstIndex(where: { $0 != 0 }) else { return nil }
        var result = [String]()
        for _ in 0..<count {
            guard let end = data[start...].firstIndex(of: 0) else { break }
            result.append(String(decoding: data[start..<end], as: UTF8.self))
            start = end + 1
        }
        return result
    }

    /// `sentTo` is where the pause being undone was sent, its own ask first. A release goes back to that Chrome
    /// while it is still running, confirmed or not: a pause that timed out can still land in its page, and only
    /// that Chrome can undo it. With none of them running, the usual order decides.
    public static func choose(_ candidates: [ChromeTarget], resuming: Bool, sentTo: [Identity] = []) -> ChromeTarget? {
        for identity in sentTo {
            if let match = candidates.first(where: { $0.identity == identity }) { return match }
        }
        return candidates.min { a, b in
            if resuming, a.wasLast != b.wasLast { return a.wasLast }
            if a.ownsSound != b.ownsSound { return a.ownsSound }
            if a.wasLast != b.wasLast { return a.wasLast }
            if a.automated != b.automated { return !a.automated }
            if a.regular != b.regular { return a.regular }
            if a.started != b.started { return a.started < b.started }
            return a.pid < b.pid
        }
    }
}

/// Which Chrome each pause ask was sent to, newest last. Bounded, so it never grows with use.
public struct ChromeSends {
    private var entries: [(token: String, identity: ChromeTarget.Identity)] = []
    private let limit: Int

    public init(limit: Int = 32) { self.limit = max(1, limit) }

    public mutating func note(token: String, _ identity: ChromeTarget.Identity) {
        guard !token.isEmpty else { return }
        entries.removeAll { $0.token == token }
        entries.append((token, identity))
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
    }

    /// In the order asked for, so a release's own ask comes before the ones it inherited.
    public func identities(for tokens: [String]) -> [ChromeTarget.Identity] {
        tokens.compactMap { token in entries.first { $0.token == token }?.identity }
    }
}
