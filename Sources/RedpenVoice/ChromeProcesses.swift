import AppKit
import VoiceCore

enum ChromeProcesses {
    static let executableSuffix = "/Google Chrome.app/Contents/MacOS/Google Chrome"

    private static let lock = NSLock()
    private static var last: ChromeTarget?

    static func confirmed(_ target: ChromeTarget) { lock.withLock { last = target } }

    private static func info(_ pid: pid_t) -> proc_bsdinfo? {
        var value = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: value))
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &value, size) == size ? value : nil
    }

    private static func arguments(_ pid: pid_t) -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0 else { return [] }
        // argc, executable path, NUL padding, then exactly argc NUL-terminated arguments.
        let count = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        let data = bytes[MemoryLayout<Int32>.size..<size]
        guard count > 0, let end = data.firstIndex(of: 0),
              var start = data[end...].firstIndex(where: { $0 != 0 }) else { return [] }
        var result = [String]()
        for _ in 0..<count {
            guard let end = data[start...].firstIndex(of: 0) else { break }
            result.append(String(decoding: data[start..<end], as: UTF8.self))
            start = end + 1
        }
        return result
    }

    static func candidates(playerPIDs: [pid_t], suffix: String = executableSuffix) -> [ChromeTarget] {
        let capacity = Int(proc_listallpids(nil, 0)) + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size))
        guard count > 0 else { return [] }
        let last = lock.withLock { self.last }
        var ancestors = Set<pid_t>()
        for var pid in playerPIDs {
            while pid > 1, ancestors.insert(pid).inserted, let parent = info(pid)?.pbi_ppid {
                pid = pid_t(parent)
            }
        }
        var path = [CChar](repeating: 0, count: 4096)
        return pids.prefix(Int(count)).compactMap { pid in
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0, String(cString: path).hasSuffix(suffix),
                  let process = info(pid) else { return nil }
            let started = process.pbi_start_tvsec * 1_000_000 + process.pbi_start_tvusec
            return ChromeTarget(pid: pid, ownsSound: ancestors.contains(pid), wasLast: last?.pid == pid && last?.started == started,
                                automated: ChromeTarget.isAutomated(arguments: arguments(pid)),
                                regular: NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular, started: started)
        }
    }

    /// Each pause or release chooses once, even when its first tab stops producing audio.
    /// Accessed only on that operation's serial queue (or synchronously for quit).
    final class Selection {
        private let resuming: Bool
        private let playerPIDs: () -> [pid_t]
        init(resuming: Bool, playerPIDs: @escaping () -> [pid_t]) {
            self.resuming = resuming
            self.playerPIDs = playerPIDs
        }
        lazy var target: ChromeTarget? = {
            let candidates = ChromeProcesses.candidates(playerPIDs: playerPIDs())
            let choice = ChromeTarget.choose(candidates, resuming: resuming)
            if candidates.count > 1, let choice {
                let reason: String
                if resuming && choice.wasLast { reason = "last" }
                else if choice.ownsSound { reason = "sound" }
                else if choice.wasLast { reason = "last" }
                else if !choice.automated { reason = "nonautomated" }
                else if choice.regular { reason = "regular" }
                else { reason = "oldest" }
                Log.note("media browser target: chromes=\(candidates.count) automated=\(candidates.filter(\.automated).count) chosen=\(reason)")
            }
            return choice
        }()
    }
}
