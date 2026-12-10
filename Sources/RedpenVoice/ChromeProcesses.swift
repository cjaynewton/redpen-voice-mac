import AppKit
import VoiceCore

enum ChromeProcesses {
    private static let lock = NSLock()
    private static var last: ChromeTarget?

    private static var sends = ChromeSends()

    static func confirmed(_ target: ChromeTarget) { lock.withLock { last = target } }

    /// The Chrome a pause ask goes to, written down before anything is sent and whatever it then answers.
    static func sent(token: String, to target: ChromeTarget) { lock.withLock { sends.note(token: token, target.identity) } }

    static func sentTo(_ tokens: [String]) -> [ChromeTarget.Identity] { lock.withLock { sends.identities(for: tokens) } }

    private static func info(_ pid: pid_t) -> proc_bsdinfo? {
        var value = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: value))
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &value, size) == size ? value : nil
    }

    /// Nil when the arguments cannot be read, for example while the process is exiting.
    private static func arguments(_ pid: pid_t) -> [String]? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        // The second call rewrites `size`. An exiting process can answer with fewer bytes than the first call.
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0, size > 0, size <= bytes.count else { return nil }
        return ChromeTarget.arguments(procargs: Array(bytes.prefix(size)))
    }

    static func candidates(playerPIDs: [pid_t], suffix: String? = nil) -> [ChromeTarget] {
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
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
            let executable = String(cString: path)
            guard executable.hasSuffix(suffix ?? ChromeTarget.mainExecutableSuffix),
                  let process = info(pid) else { return nil }
            let app = NSRunningApplication(processIdentifier: pid)
            guard ChromeTarget.matchesBrowserProcess(path: executable, bundleIdentifier: app?.bundleIdentifier,
                                                     executableURLPath: app?.executableURL?.path, suffix: suffix) else { return nil }
            let started = process.pbi_start_tvsec * 1_000_000 + process.pbi_start_tvusec
            return ChromeTarget(pid: pid, ownsSound: ancestors.contains(pid), wasLast: last?.pid == pid && last?.started == started,
                                automated: ChromeTarget.isAutomated(arguments: arguments(pid)),
                                regular: app?.activationPolicy == .regular, started: started)
        }
    }

    /// Each pause or release chooses once, even when its first tab stops producing audio.
    /// Accessed only on that operation's serial queue (or synchronously for quit).
    final class Selection {
        private let resuming: Bool
        private let tokens: [String]
        private let playerPIDs: () -> [pid_t]
        private let findCandidates: ([pid_t]) -> [ChromeTarget]
        private let note: (String) -> Void

        /// `tokens` are the pause asks a release undoes, its own first. A pause passes none.
        init(resuming: Bool, tokens: [String] = [],
             findCandidates: @escaping ([pid_t]) -> [ChromeTarget] = { ChromeProcesses.candidates(playerPIDs: $0) },
             note: @escaping (String) -> Void = Log.note, playerPIDs: @escaping () -> [pid_t]) {
            self.resuming = resuming
            self.tokens = tokens
            self.playerPIDs = playerPIDs
            self.findCandidates = findCandidates
            self.note = note
        }

        lazy var target: ChromeTarget? = {
            let players = playerPIDs()
            let candidates = findCandidates(players)
            if candidates.isEmpty {
                note("media browser target: chromes=0 resuming=\(resuming ? 1 : 0) players=\(players.count)")
                return nil
            }
            let sentTo = resuming ? ChromeProcesses.sentTo(tokens) : []
            let choice = ChromeTarget.choose(candidates, resuming: resuming, sentTo: sentTo)
            if candidates.count > 1, let choice {
                let reason: String
                if sentTo.contains(choice.identity) { reason = "sent" }
                else if resuming && choice.wasLast { reason = "last" }
                else if choice.ownsSound { reason = "sound" }
                else if choice.wasLast { reason = "last" }
                else if !choice.automated { reason = "nonautomated" }
                else if choice.regular { reason = "regular" }
                else { reason = "oldest" }
                note("media browser target: chromes=\(candidates.count) automated=\(candidates.filter(\.automated).count) chosen=\(reason)")
            }
            return choice
        }()
    }
}
