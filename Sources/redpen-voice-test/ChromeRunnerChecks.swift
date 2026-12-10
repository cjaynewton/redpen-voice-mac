import Foundation
import VoiceCore

private final class FixtureChrome: ChromeSession {
    var tabs = [[1388778235, 414388973, 77, 88]]
    var urls: [[String]] = []
    var active = [1]
    var windowsRead = 0
    var windowErrors: [Int: ChromeError] = [:]
    var activeErrors: [Int: ChromeError] = [:]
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
    func activeTabIndex(in window: Int) throws -> Int {
        if let error = activeErrors[window] { throw error }
        return active[window]
    }
    func execute(window: Int, tab: Int, js: String) throws -> String? {
        attempts.append(tab)
        return try answer(tab)
    }
}

func chromeRunnerChecks(_ check: (String, Bool, String) -> Void) {
    func c(_ name: String, _ passed: Bool) { check("browser.chromeGuard." + name, passed, "") }
    let session = FixtureChrome()
    var lines = [String]()
    func discover(_ excluded: Set<Int> = [], permitted: () -> Bool = { true },
                  hasTime: () -> Bool = { true }) -> ChromeRunner.Reply {
        lines = []
        session.attempts = []
        return ChromeRunner.discover(js: "0", excluded: excluded, sites: ["media."], session: session,
                                     permitted: permitted, hasTime: hasTime, journal: { lines.append($0) })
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
    // Review, Nov 20 2026: a failed read of the front tab is 0, as in the AppleScript. The window is still asked.
    session.activeErrors = [0: ChromeError(-1728)]
    r = discover()
    c("activeIndexFailureKeepsWindow", session.attempts == [5,2,4,1,3,6] && !lines.contains { $0.hasPrefix("?window") }
        && r.output == [5,2,4,1,3,6].map { "\($0):1" }.joined(separator: ","))
    session.activeErrors = [0: .outOfTime]
    r = discover()
    c("activeIndexUnsentCuts", r.cut && lines.isEmpty && session.attempts.isEmpty)
    session.activeErrors = [:]
    // Review, Nov 20 2026: with less than one tick left nothing can be sent. The run stops as timed out. It
    // must not write the remaining tabs down as tried and slow, or release would chase tabs never asked.
    r = discover(hasTime: { session.attempts.count < 2 })
    c("noTimeStopsBeforeJournal", r.cut && r.status == 1 && session.attempts == [3,5] && lines == ["3", "=3:1", "5", "=5:1"])
    session.answer = { id in
        if id == 5 { throw ChromeError.outOfTime }
        return "1"
    }
    r = discover()
    c("unsentStopsTheRun", r.cut && session.attempts == [3,5] && lines == ["3", "=3:1", "5"])
    session.windowErrors = [1: .outOfTime]
    r = discover()
    c("unsentWindowCuts", r.cut && lines.isEmpty && session.attempts.isEmpty)
    session.windowErrors = [:]
    c("unsentPageCuts", ChromeRunner.page(tab: 5, js: "0", session: session).cut && !ChromeRunner.page(tab: 4, js: "0", session: session).cut)
    // A cut run is a timed-out run even when it returns before the deadline, and keeps what was confirmed.
    let roomy = ChromeAsk { ProcessInfo.processInfo.systemUptime + 3 }
    let unsentRun = roomy.run {
        ChromeRunner.discover(js: "0", excluded: [], sites: ["media."], session: session, permitted: { true }, journal: roomy.record)
    }
    c("cutRunIsTimedOut", unsentRun.timedOut && unsentRun.status == 1 && unsentRun.journal == ["3", "=3:1", "5"])
    let cutReport = BrowserActionReport(action: .discover(excluding: []), status: unsentRun.status, output: unsentRun.output,
                                        error: unsentRun.error, timedOut: unsentRun.timedOut, journal: unsentRun.journal)
    if case .discovered(let counts, let touched, _, _, let unanswered, _, _) = cutReport.reply {
        c("cutRunKeepsConfirmed", counts == [3: 1] && touched == [3, 5] && unanswered == [5])
    } else { c("cutRunKeepsConfirmed", false) }
    // Always 10 ms from the end: time is left, but less than one tick, so no event may be sent or journalled.
    let sliver = ChromeAsk { ProcessInfo.processInfo.systemUptime + 0.01 }
    c("sliverCannotSend", sliver.remaining > 0 && !sliver.canSend)
    do {
        _ = try ChromeEvents(pid: getpid(), ask: sliver).windows()
        c("sliverEventUnsent", false)
    } catch { c("sliverEventUnsent", (error as? ChromeError)?.unsent == true) }
    session.answer = { _ in "1" }
    r = discover(permitted: { sliver.remaining > 0 }, hasTime: { sliver.canSend })
    c("sliverJournalsNothing", r.cut && lines.isEmpty && session.attempts.isEmpty)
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

    let installed = "/Applications/Google Chrome.app"
    let staged = "/private/var/folders/ab/cdef123456/T/com.google.Chrome.code_sign_clone/code_sign_clone.AbCdEf/Google Chrome.app.bundle"
    let main = "/Contents/MacOS/Google Chrome"
    let helper = "/Contents/Frameworks/Google Chrome Framework.framework/Versions/142/Helpers/Google Chrome Helper (Aperitif).app/Contents/MacOS/Google Chrome Helper (Aperitif)"
    let chromeID = BrowserMedia.chromeBundleID
    c("installedRoutesToChrome", BrowserMedia.isChrome(path: installed + main) && BrowserMedia.isChrome(path: installed + helper))
    c("stagedBrowserRoutesToChrome", BrowserMedia.isChrome(path: staged + main))
    c("stagedHelperRoutesToChrome", BrowserMedia.isChrome(path: staged + helper))
    c("installedBrowserWithoutAppMetadata", ChromeTarget.matchesBrowserProcess(path: installed + main))
    c("stagedBrowserWithoutAppMetadata", ChromeTarget.matchesBrowserProcess(path: staged + main))
    c("stagedBrowserWithInstalledAppMetadata", ChromeTarget.matchesBrowserProcess(path: staged + main,
        bundleIdentifier: chromeID, executableURLPath: installed + main))
    for bundle in [installed, staged] {
        c("helperIsNotBrowser." + (bundle == installed ? "installed" : "staged"),
            !ChromeTarget.matchesBrowserProcess(path: bundle + helper, bundleIdentifier: chromeID, executableURLPath: installed + main))
    }
    let renamed = "/private/var/folders/ab/cdef123456/T/Renamed Staging Bundle" + main
    c("renamedStageWithBundleID", ChromeTarget.matchesBrowserProcess(path: renamed, bundleIdentifier: chromeID))
    c("renamedStageWithInstalledAppMetadata", ChromeTarget.matchesBrowserProcess(path: renamed,
        bundleIdentifier: chromeID, executableURLPath: installed + main))
    c("renamedStageWithWrongOrMissingBundleID", !ChromeTarget.matchesBrowserProcess(path: renamed)
        && !ChromeTarget.matchesBrowserProcess(path: renamed, bundleIdentifier: "com.google.Chrome.beta", executableURLPath: installed + main))
    let testingSuffix = "/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing"
    c("explicitSuffixMatchesOnlyTheHarness", ChromeTarget.matchesBrowserProcess(path: "/tmp" + testingSuffix, suffix: testingSuffix)
        && !ChromeTarget.matchesBrowserProcess(path: installed + main, bundleIdentifier: chromeID, suffix: testingSuffix)
        && !ChromeTarget.matchesBrowserProcess(path: staged + main, bundleIdentifier: chromeID, suffix: testingSuffix))
    c("explicitStockSuffixDoesNotWiden", ChromeTarget.matchesBrowserProcess(path: installed + main, suffix: "/Google Chrome.app" + main)
        && !ChromeTarget.matchesBrowserProcess(path: staged + main, bundleIdentifier: chromeID, suffix: "/Google Chrome.app" + main))
    for name in ["Google Chrome for Testing", "Google Chrome Beta", "Google Chrome Canary", "Music", "Safari"] {
        let path = "/Applications/\(name).app/Contents/MacOS/\(name)"
        c("otherApp." + name, !BrowserMedia.isChrome(path: path) && !ChromeTarget.matchesBrowserProcess(path: path))
    }
    for process in ["chrome_crashpad_handler", "GoogleUpdater"] {
        let path = staged + "/Contents/MacOS/" + process
        c("notMainExecutable." + process,
            !ChromeTarget.matchesBrowserProcess(path: path, bundleIdentifier: chromeID, executableURLPath: installed + main))
    }

    let real = ChromeTarget(pid: 10, ownsSound: false, wasLast: false, automated: false, regular: true, started: 1)
    let stagedHeadless = [staged + main].filter { ChromeTarget.matchesBrowserProcess(path: $0) }.map { executable in
        ChromeTarget(pid: 15, ownsSound: false, wasLast: false,
                     automated: ChromeTarget.isAutomated(arguments: [executable, "--headless=new"]), regular: true, started: 0)
    }
    c("stagedAutomationStillRanksBehindRegularChrome", stagedHeadless.first?.automated == true
        && ChromeTarget.choose(stagedHeadless + [real], resuming: false) == real)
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
    // Second review, Nov 20 2026: a release goes back to the Chrome its pause was sent to, confirmed or not.
    func undo(_ choices: [ChromeTarget], _ sentTo: [ChromeTarget.Identity]) -> pid_t? {
        ChromeTarget.choose(choices, resuming: true, sentTo: sentTo)?.pid
    }
    // The pause went to the real Chrome and timed out. A test copy makes sound when the look comes.
    c("unconfirmedReleaseSkipsSoundingCopy", undo([real, automated(sound: true)], [real.identity]) == 10
        && pick([real, automated(sound: true)], resume: true) == 11)
    // The last confirmed pause was in one Chrome, the timed-out one went to another.
    let lastOne = ChromeTarget(pid: 20, ownsSound: false, wasLast: true, automated: false, regular: true, started: 5)
    c("unconfirmedReleaseSkipsLastChrome", undo([lastOne, real], [real.identity]) == 10
        && pick([lastOne, real], resume: true) == 20)
    c("releaseOwnAskBeforeInherited", undo([lastOne, real], [real.identity, lastOne.identity]) == 10
        && undo([lastOne, real], [lastOne.identity, real.identity]) == 20)
    // A process id used again by a later Chrome is not the Chrome the pause went to.
    let reused = ChromeTarget.Identity(pid: 10, started: 99)
    c("reusedPidIsNotTheTarget", undo([lastOne, real], [reused]) == 20 && undo([lastOne, real], [reused, real.identity]) == 10)
    c("goneTargetFallsBack", undo([lastOne], [real.identity]) == 20 && undo([], [real.identity]) == nil)
    var sends = ChromeSends(limit: 2)
    sends.note(token: "a", real.identity); sends.note(token: "b", lastOne.identity)
    c("sendsInAskedOrder", sends.identities(for: ["b", "missing", "a"]) == [lastOne.identity, real.identity])
    sends.note(token: "a", reused)
    c("sendsKeepNewest", sends.identities(for: ["a"]) == [reused])
    sends.note(token: "c", real.identity); sends.note(token: "", lastOne.identity)
    c("sendsAreBounded", sends.identities(for: ["b", "a", "c", ""]) == [reused, real.identity])
    // Review, Nov 20 2026: a process-arguments buffer of any length must parse or give nil, never trap.
    func procargs(_ argc: Int32, _ parts: [String], padding: Int = 3) -> [UInt8] {
        var bytes = withUnsafeBytes(of: argc) { Array($0) }
        for (i, part) in parts.enumerated() {
            bytes += Array(part.utf8) + [UInt8](repeating: 0, count: i == 0 ? padding : 1)
        }
        return bytes
    }
    let full = procargs(2, ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "Google Chrome", "--headless=old", "HOME=/private"])
    c("procargsRead", ChromeTarget.arguments(procargs: full) == ["Google Chrome", "--headless=old"])
    c("procargsEveryLength", (0...full.count).allSatisfy { n in
        let parsed = ChromeTarget.arguments(procargs: Array(full.prefix(n)))
        return n <= 4 ? parsed == nil : (parsed?.count ?? 0) <= 2
    })
    c("procargsBadCount", ChromeTarget.arguments(procargs: procargs(-1, ["/x", "a"])) == nil
        && ChromeTarget.arguments(procargs: procargs(Int32.max, ["/x", "a", "b"])) == ["a", "b"])
    c("unreadableCountsAsAutomated", ChromeTarget.isAutomated(arguments: nil) && !ChromeTarget.isAutomated(arguments: []))
    let unread = ChromeTarget(pid: 14, ownsSound: false, wasLast: false, automated: ChromeTarget.isAutomated(arguments: nil), regular: false, started: 0)
    c("readableOutranksUnreadable", pick([unread, real]) == 10)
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
    } catch { c("abandonedEvents", (error as? ChromeError)?.code == -1712 && (error as? ChromeError)?.unsent == true) }
}
