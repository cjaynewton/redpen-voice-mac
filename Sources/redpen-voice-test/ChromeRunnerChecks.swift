import Foundation
import VoiceCore

private final class FixtureChrome: ChromeSession {
    var tabs = [[1388778235, 414388973, 77, 88]]
    var urls: [[String]] = []
    var active = [1]
    var windowsRead = 0
    var windowErrors: [Int: ChromeError] = [:]
    var attempts: [Int] = []
    var answer: (Int) throws -> String? = { _ in "1" }

    func windows() -> [Int] { windowsRead += 1; return Array(tabs.indices) }
    func tabIDs(in window: Int) throws -> [Int] {
        if let error = windowErrors[window] { throw error }
        return tabs[window]
    }
    func tabURLs(in window: Int) -> [String] {
        urls.isEmpty ? tabs[window].map { _ in "" } : urls[window]
    }
    func activeTabIndex(in window: Int) -> Int { active[window] }
    func execute(window: Int, tab: Int, js: String) throws -> String? {
        attempts.append(tab)
        return try answer(tab)
    }
}

func chromeRunnerChecks(_ check: (String, Bool, String) -> Void) {
    func c(_ name: String, _ passed: Bool) { check("browser.chromeGuard." + name, passed, "") }
    let session = FixtureChrome()
    var lines = [String]()
    func discover(_ excluded: Set<Int> = [], permitted: () -> Bool = { true }) -> ChromeRunner.Reply {
        lines = []
        session.attempts = []
        return ChromeRunner.discover(js: "0", excluded: excluded, sites: ["media."], session: session,
                                     permitted: permitted, journal: { lines.append($0) })
    }
    session.answer = { id in
        if id == 414388973 { throw ChromeError(-10000, message: "Apple Events turned off") }
        return id == 77 ? "1" : id == 88 ? "2" : "0"
    }
    var r = discover([1388778235])
    c("skipRefused", r.status == 0 && r.output == "77:1,88:2,refused")
    c("excludeKnown", lines == ["414388973", "?414388973:-10000", "77", "=77:1", "88", "=88:2"])
    session.answer = { id in
        if id == 414388973 { throw ChromeError(-10000, message: "turned OFF") }
        if id == 77 { throw ChromeError(-1712) }
        return nil
    }
    r = discover()
    c("slowAndRefused", r.status == 0 && r.output == "slow,refused")
    c("timeoutJournal", lines == ["1388778235", "=1388778235:0", "414388973", "?414388973:-10000", "77", "?77:-1712", "!77", "88", "=88:0"])
    session.tabs = [Array(1...9)]
    session.answer = { _ in "1" }
    r = discover()
    c("allNineResults", r.output == (1...9).map { "\($0):1" }.joined(separator: ","))
    c("allNineJournal", lines == (1...9).flatMap { ["\($0)", "=\($0):1"] })
    let reads = session.windowsRead
    r = discover(permitted: { false })
    c("revokedBeforeStart", lines.isEmpty && r.output.isEmpty && session.windowsRead == reads)
    r = discover(permitted: { session.attempts.isEmpty })
    c("revokedDuringRun", session.attempts == [1] && r.output.isEmpty && lines == ["1", "=1:1"])

    session.tabs = [[1,2,3],[4,5,6]]
    session.urls = [["", "MEDIA.test", ""], ["media.test", "", ""]]
    session.active = [3,2]
    r = discover()
    c("frontsThenSitesThenOthers", session.attempts == [3,5,2,4,1,6])
    session.windowErrors = [0: ChromeError(-1728)]
    r = discover()
    c("skipFailedWindow", lines.first == "?window:-1728" && r.output == "5:1,4:1,6:1")
    session.windowErrors = [0: ChromeError(-1743, message: "private")]
    r = discover()
    c("windowDenialStops", lines == ["?window:-1743"] && r.status == 1 && r.error == "not authorized (-1743)")
    session.windowErrors = [:]
    session.answer = { _ in throw ChromeError(-1743) }
    r = discover()
    c("tabDenialStops", lines == ["3", "?3:-1743"] && r.status == 1 && r.error == "not authorized (-1743)")
    func page(_ tab: Int) -> ChromeRunner.Reply { ChromeRunner.page(tab: tab, js: "0", session: session) }
    session.answer = { _ in "2" }
    c("pageInSecondWindow", page(6).output == "2")
    r = page(10)
    c("pageGone", r.status == 0 && r.output.isEmpty)
    session.answer = { _ in throw ChromeError(12, message: "private") }
    r = page(4)
    c("codeAloneRefused", r.status == 1 && r.error == "Apple Events turned off (12)" && discover().output == "refused")
    session.answer = { _ in "private" }
    r = page(6)
    c("invalidPageResult", r.status == 1 && r.error == "(-1700)" && r.output.isEmpty)
    r = discover()
    c("invalidDiscoveryResult", r.output.isEmpty && lines.contains("?5:-1700"))

    let real = ChromeTarget(pid: 10, ownsSound: false, wasLast: false, automated: false, regular: true, started: 1)
    func automated(sound: Bool = false, last: Bool = false) -> ChromeTarget {
        ChromeTarget(pid: 11, ownsSound: sound, wasLast: last, automated: true, regular: false, started: 2)
    }
    func pick(_ choices: [ChromeTarget], resume: Bool = false) -> pid_t? {
        ChromeTarget.choose(choices, resuming: resume)?.pid
    }
    c("one", pick([real]) == 10)
    c("none", pick([]) == nil)
    c("headlessOnly", pick([automated()]) == 11)
    c("quietPair", pick([automated(), real]) == 10)
    c("soundOutranksAutomation", pick([real, automated(sound: true)]) == 11)
    let sounding = ChromeTarget(pid: 10, ownsSound: true, wasLast: false, automated: false, regular: true, started: 1)
    c("soundOutranksLastForPause", pick([automated(last: true), sounding]) == 10)
    c("lastFirstForResume", pick([sounding, automated(last: true)], resume: true) == 11)
    c("lastIfQuiet", pick([real, automated(last: true)]) == 11)
    let older = ChromeTarget(pid: 12, ownsSound: false, wasLast: false, automated: false, regular: false, started: 0)
    let regular = ChromeTarget(pid: 13, ownsSound: false, wasLast: false, automated: false, regular: true, started: 3)
    c("regularFirstThenOldest", pick([older, regular, real]) == 10 && pick([older, regular]) == 13)
    c("launchFlags", ["--headless=old","--remote-debugging-pipe","--remote-debugging-port=0","--enable-automation","--user-data-dir=/scratch"].allSatisfy { ChromeTarget.isAutomated(arguments: [$0]) }
        && !ChromeTarget.isAutomated(arguments: ["--headless-other", "text--enable-automation"]))

    // The first event is already in flight when the deadline shortens. Only it may need reconciliation.
    let unblock = DispatchSemaphore(value: 0), workerDone = DispatchSemaphore(value: 0)
    let lock = NSLock()
    var end = ProcessInfo.processInfo.systemUptime + 3
    let ask = ChromeAsk { lock.withLock { end } }
    session.attempts = []
    session.answer = { _ in
        lock.withLock { end = ProcessInfo.processInfo.systemUptime }
        _ = unblock.wait(timeout: .now() + 3)
        return "1"
    }
    let cut = ask.run {
        defer { workerDone.signal() }
        return ChromeRunner.discover(js: "0", excluded: [], session: session, permitted: { ask.remaining > 0 }, journal: ask.record)
    }
    c("abandonedJournal", cut.timedOut && cut.status == 1 && cut.journal == ["3"])
    unblock.signal()
    let drained = workerDone.wait(timeout: .now() + 1) == .success
    c("noExecuteAfterDeadline", drained && session.attempts == [3])
    // A reply past the cutoff must not seal the last journal entry, even before the waiter wakes.
    lock.withLock { end = ProcessInfo.processInfo.systemUptime + 3 }
    let late = ChromeAsk { lock.withLock { end } }
    let cutoff = late.run {
        late.record("7")
        lock.withLock { end = ProcessInfo.processInfo.systemUptime }
        late.record("=7:0")
        return ChromeRunner.Reply()
    }
    c("lateReplyCannotSealAttempt", cutoff.timedOut && cutoff.journal == ["7"])
    do {
        _ = try ChromeEvents(pid: getpid(), ask: ask).windows()
        c("abandonedEvents", false)
    } catch { c("abandonedEvents", (error as? ChromeError)?.code == -1712) }
}
