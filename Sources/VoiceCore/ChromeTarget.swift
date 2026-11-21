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
