import Foundation

/// State changes in ~/Library/Logs/RedpenVoice.log: timings, app names, counts and errors. Never the words you said.
enum Log {
    /// A whole number for a log line that can never crash: infinite or NaN (a timing that never started) gives -1.
    /// A log line once crashed dictation this way (Oct 25 01:09, Whisper's first-word time).
    static func int(_ x: Double) -> Int { x.isFinite ? Int(max(-1e12, min(1e12, x))) : -1 }
    static func ms(_ seconds: Double) -> Int { int(seconds * 1000) }

    static let url = ProcessInfo.processInfo.environment["REDPEN_VOICE_TEST_LOG"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/RedpenVoice.log")
    static let cap = 1_000_000
    nonisolated(unsafe) static var written = 0

    private static let lock = NSLock()

    static func note(_ s: String) { append(s, to: url) }

    static func append(_ s: String, to file: URL) {
        lock.lock()
        defer { lock.unlock() }
        if written % 500 == 0, let size = try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int, size > cap {
            try? FileManager.default.removeItem(at: file)
        }
        written += 1
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
        let fd = open(file.path, O_CREAT | O_APPEND | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try? handle.write(contentsOf: Data(line.utf8))
    }
}
