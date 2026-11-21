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

    public static func isAutomated(arguments: [String]) -> Bool {
        let flags = ["--headless", "--remote-debugging-pipe", "--remote-debugging-port", "--enable-automation", "--user-data-dir"]
        return arguments.contains { flags.contains(String($0.prefix { $0 != "=" })) }
    }

    public static func choose(_ candidates: [ChromeTarget], resuming: Bool) -> ChromeTarget? {
        candidates.min { a, b in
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
