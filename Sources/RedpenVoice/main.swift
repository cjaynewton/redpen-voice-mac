import AppKit
import Combine
import AVFoundation
import CoreAudio
import Speech
import Carbon.HIToolbox
import SwiftUI
import VoiceCore

/// AppKit needs exactly one reply to a deferred quit. A deadline returns control to the
/// user; only a second, explicitly confirmed quit can throw away unfinished words.
enum DictationQuit {
    case idle, waiting, timedOut

    enum Request { case quit, finishFirst, alreadyWaiting, askBeforeDiscarding }

    mutating func request(unfinished: Bool) -> Request {
        guard self != .waiting else { return .alreadyWaiting }
        guard unfinished else { self = .idle; return .quit }
        guard self != .timedOut else { return .askBeforeDiscarding }
        self = .waiting
        return .finishFirst
    }

    mutating func workChanged(unfinished: Bool) -> Bool {
        guard !unfinished else { return false }
        let answerQuit = self == .waiting
        self = .idle
        return answerQuit
    }

    mutating func timeout() -> Bool {
        guard self == .waiting else { return false }
        self = .timedOut
        return true
    }
}

/// Finished dictations save in delivery order, independently of the edit queue and talk-key gate.
@MainActor
final class EndingBookkeeping {
    private var tail: Task<Void, Never>?
    private var count = 0
    var pending: Bool { count > 0 }

    @discardableResult
    func enqueue(after enter: DispatchTime? = nil, _ work: @escaping @MainActor () async -> Void,
                 onFinished: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        let previous = tail
        count += 1
        let task = Task(priority: .utility) {
            await previous?.value
            if let enter, enter > .now() {
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.asyncAfter(deadline: enter) { continuation.resume() }
                }
            }
            await work()
            count -= 1
            if count == 0 { tail = nil }
            onFinished()
        }
        tail = task
        return task
    }
}

/// Redpen Voice: hold a key, talk, let go, and the words land where the cursor is. Apple's on-device engine, raw by
/// default, everything kept on this Mac.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var status: NSStatusItem!
    private var config = Config.load()
    private let keys = HoldKey()
    /// Enter stops and sends once every word is in (D-1008).
    private let enterTap = EnterSendTap.shared
    /// The held Enter and the dictation it waits for.
    private var enterWait: (id: Int, gen: Int, sameField: () -> Bool)?
    private var lastEndingGen = 0
    /// The newest ending is a long talk's (D-1023), and how long it ran, for an Enter pressed after you stopped.
    private var lastEndingLong: (long: Bool, seconds: Double) = (false, 0)
    private var enterArmTimer: Timer?
    private lazy var recorder: Recorder = {
        let recorder = Recorder()
        recorder.canRetryWarmMic = { [weak self] in
            guard let self else { return false }
            return self.session == nil && self.pendingStart == nil && self.testFile == nil
                && self.meeting == nil && !self.quitting
        }
        return recorder
    }()
    private let engine = Transcriber()
    private let hud: HUD

    init(hud: HUD) {
        self.hud = hud
        super.init()
    }
    private let history = History(url: Config.historyURL, onArchiveFailure: {
        Log.note("history: archive failed, overflow=\($0)")
    })
    private let wordSuggestions = WordSuggestions(url: Config.suggestionsURL)
    private var suggestionWork: DispatchWorkItem?
    private var firstRun: FirstRunWindow?
    private var historyWindow: HistoryWindow?
    /// Daily counts, numbers only (D-837), in their own file: the history's keep choice never touches them.
    private let stats = StatsStore(url: Config.statsURL, load: false)
    private var statsWindow: StatsWindow?
    /// Send a report (D-1034): counts and settings only, shown before anything leaves the Mac.
    private var reportWindow: SendReportWindow?
    /// The last dictation, in memory, for Paste last when nothing is kept on disk (D-825).
    private var lastSaid: Entry?
    private var pendingLastSaid: Entry?
    private let endingBookkeeping = EndingBookkeeping()
    private var historyClearRevision = 0
    private var statsResetRevision = 0
    private var settings: SettingsWindow?
    private var session: Transcriber.Session?
    /// Keep live meeting work waiting through insertion too, after the engine's own lease has ended.
    private var liveWordsDictation: LiveWordsPriority.Lease?
    private var startedAt = Date()
    private var pressedUptime: TimeInterval = 0
    /// The engine the dictation in progress started with, for its day's numbers (D-837).
    private var sessionEngine = "dictation"
    private let mediaPauseMonitor = MediaPauseMonitor()
    private var mediaPause = MediaPauseOwnership()
    private var browserPause: BrowserPauseOperation?
    private var browserResume: BrowserResumeOperation?
    private var browserInheritedTokens: [String] = []
    private var browserTakeover: (candidates: [Int], tabs: Set<Int>, tokens: [String])?
    /// Tabs that never answered a Chrome ask which paused nothing. One look when the talking ends, then forgotten.
    private var mediaLooseEnds = MediaLooseEnds()

    private var heldMedia: Media.Paused {
        if case .chrome(let token, _) = pausedHow, let operation = browserPause, operation.token == token {
            return .chrome(token: token, hold: operation.hold)
        }
        return pausedHow
    }
    private var pausedMedia: Bool {
        get { mediaPause.paused }
        set {
            if newValue { mediaPause.hold(); mediaPauseMonitor.resume() }
            else { mediaPause.release(); mediaPauseMonitor.stop() }
        }
    }
    private var busy = false
    private var press = 0
    private var pasteKey: Shortcut?
    private var undoKey: Shortcut?
    /// Escape presses while you talk (D-987). Not a hot key any more: one press reaches your app as normal, two close
    /// together throw the recording away. Nil when nothing is recording.
    private var escapePresses: EscapeTwice?
    /// ⌃⌥S, only while "Point out words to check" is on: swaps in the other engine's hearing of the marked word.
    private var swapKey: Shortcut?
    private var riskSwap: (swapped: String, gen: Int, element: AXUIElement, typed: String)?
    private var typingWatch: Any?
    private var clickWatch: Any?
    private var activationWatch: NSObjectProtocol?
    /// The last time you typed a key or clicked, to know that the end of the box is still Voice's own typing.
    private var userActedAt = Date.distantPast
    private var names = Names(text: "")
    private let menu = MenuModel()
    private let panel = NSPopover()
    /// The app you were in when the panel opened, so Paste and Take back land there.
    private var panelOrigin: NSRunningApplication?
    /// Meeting notes (D-951): the meeting being recorded, the recordings waiting for notes, and the one being written.
    private var meeting: MeetingRecording?
    private var notesQueue: [URL] = []
    private var notesWorking: URL?
    private var notesStatus: String?
    private var notesRetryFile: URL?
    /// The meeting control on screen (D-957), and its two shortcuts, held only while a meeting records.
    private let meetingBar = MeetingBar()
    private let liveWords = LiveWords()
    private var meetingBarReady = false
    /// The newest notes written, for the bar's Better summary button (D-956).
    private var lastNotes: URL?
    private var stopMeetingKey: Shortcut?
    private var pauseMeetingKey: Shortcut?

    func applicationDidFinishLaunching(_ n: Notification) {
        StartTrace.launch()
        StartTarget.startWatching()
        // Test modes return before settings, microphone, menus, updates, recovery, or any provider can start.
        if let i = CommandLine.arguments.firstIndex(of: "--live-words-shot"), i + 1 < CommandLine.arguments.count {
            let width = CommandLine.arguments.firstIndex(of: "--width").flatMap { $0 + 1 < CommandLine.arguments.count ? Double(CommandLine.arguments[$0 + 1]) : nil } ?? 700
            LiveWordsWindow.shot(to: CommandLine.arguments[i + 1], width: width, paused: CommandLine.arguments.contains("--paused"), downloading: CommandLine.arguments.contains("--downloading"))
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--live-words-test") {
            let args = Array(CommandLine.arguments[(i + 1)...].prefix { !$0.hasPrefix("--") })
            Task { exit(await LiveWordsTest.run(args)) }
            return
        }
        mediaPauseMonitor.onPlaybackResumed = { [weak self] peak in
            guard let self, self.mediaPause.relinquishIfPlaying(peak: peak) else { return }
            self.mediaPauseMonitor.stop()
            self.resumeWork?.cancel(); self.resumeWork = nil
            let released = self.mediaPause.generation
            self.browserPause?.stop(cancelled: true)
            Media.resume(self.heldMedia, play: false, inheriting: self.browserInheritedTokens, allowed: { [weak self] in self?.mediaPause.generation == released })
            Log.note("media: someone else pressed play, Voice lets go of the pause")
        }
        // `--hud-demo [style]` shows the talking bar for four seconds with a fake voice, then two of writing, so its
        // look can be checked on screen.
        if let i = CommandLine.arguments.firstIndex(of: "--hud-demo") {
            if i + 1 < CommandLine.arguments.count, !CommandLine.arguments[i + 1].hasPrefix("--") { hud.style = CommandLine.arguments[i + 1] }
            hud.show("", level: true)
            // `--hud-caption "text"`: words in the bar as you talk (Instant).
            if let k = CommandLine.arguments.firstIndex(of: "--hud-caption"), k + 1 < CommandLine.arguments.count {
                let text = CommandLine.arguments[k + 1]
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [hud] in hud.caption(text) }
            }
            var t = 0.0
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [hud] _ in
                t += 0.05
                MainActor.assumeIsolated {
                    if t < 4 { hud.level(Float(0.45 + 0.35 * sin(t * 9) * sin(t * 2.3))) } else if t < 4.06 { hud.writing() }
                    // `--hud-snapshot dir` also saves the talking and writing bars as PNGs.
                    if let k = CommandLine.arguments.firstIndex(of: "--hud-snapshot"), k + 1 < CommandLine.arguments.count,
                       abs(t - 2) < 0.026 || abs(t - 5) < 0.026 {
                        hud.snapshot(to: URL(fileURLWithPath: CommandLine.arguments[k + 1]).appendingPathComponent("\(hud.style)-\(t < 4 ? "talking" : "writing").png"))
                    }
                }
                if t > 6 { exit(0) }
            }
            return
        }
        // `--hud-message "text" [ok]` shows a message in the talking bar for three seconds, so its look can be checked.
        if let i = CommandLine.arguments.firstIndex(of: "--hud-message"), i + 1 < CommandLine.arguments.count {
            hud.flash(CommandLine.arguments[i + 1], ok: CommandLine.arguments.contains("ok"), for: 3)
            if let k = CommandLine.arguments.firstIndex(of: "--hud-snapshot"), k + 1 < CommandLine.arguments.count {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [hud] in
                    hud.snapshot(to: URL(fileURLWithPath: CommandLine.arguments[k + 1]).appendingPathComponent("message.png"))
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) { exit(0) }
            return
        }
        // `--after-call-shot notes.md out.png [--open] [--quote]` draws the After the call page for a notes file (D-1126).
        if let i = CommandLine.arguments.firstIndex(of: "--after-call-shot"), i + 2 < CommandLine.arguments.count {
            AfterCall.shot(CommandLine.arguments[i + 1], to: CommandLine.arguments[i + 2])
            return
        }
        // `--stats-shot out.png [dark]` draws the Stats window with made-up sample numbers, never the ones on this Mac.
        if let i = CommandLine.arguments.firstIndex(of: "--stats-shot"), i + 1 < CommandLine.arguments.count {
            Ink.registerFonts()
            NSApp.appearance = NSAppearance(named: CommandLine.arguments.contains("dark") ? .darkAqua : .aqua)
            let now = Date()
            let sample = StatsModel.sample(now: now)
            let model = StatsModel(typing: 40) { sample }; model.now = { now }
            model.landed = StatsModel.sampleLanded(now: now)
            let v = NSHostingView(rootView: StatsView(model: model).buttonBorderShape(.roundedRectangle(radius: 4)))
            // Enough height to include Words landed, Fun facts and the footer, drawn offscreen without showing a window.
            v.frame = NSRect(x: 0, y: 0, width: StatsView.width, height: 1200)
            Self.shoot(v, to: CommandLine.arguments[i + 1])
            return
        }
        Config.ensureNamesFile()
        names = Names(text: Config.loadNames()); Insert.keepNames = Set(names.spellings)
        // `--meeting-test me.wav others.wav out-folder` runs everything after a meeting stops on two files (D-951),
        // before the engine's ready hook would warm the mic.
        if let i = CommandLine.arguments.firstIndex(of: "--meeting-test") {
            let args = Array(CommandLine.arguments[(i + 1)...].prefix { !$0.hasPrefix("--") })
            Task { [config, engine] in exit(await MeetingTest.run(args, engine: engine, config: config, names: Names(text: Config.loadNames()))) }
            return
        }
        // `--writer-test model-folder notes.md out.md`: Better summary on this Mac from a downloaded writer (D-1010).
        if let i = CommandLine.arguments.firstIndex(of: "--writer-test") {
            let args = Array(CommandLine.arguments[(i + 1)...].prefix { !$0.hasPrefix("--") })
            Task { exit(await MeetingTest.writer(args)) }
            return
        }
        // `--diarize-test audio.wav out.json [--voice my.wav]`: speakers in the room on one track (D-1034).
        if let i = CommandLine.arguments.firstIndex(of: "--diarize-test") {
            let args = Array(CommandLine.arguments[(i + 1)...].prefix { !$0.hasPrefix("--") })
            Task { exit(await MeetingTest.diarize(args)) }
            return
        }
        // `--writer-download-test` with REDPEN_VOICE_DIR set: the writer download's small files, cancel and Remove (D-1010).
        if CommandLine.arguments.contains("--writer-download-test") {
            Task { exit(await MeetingTest.download()) }
            return
        }
        // `--summary-test notes.md out.md [--better claude]`: the summary alone, on notes already written (D-956).
        if let i = CommandLine.arguments.firstIndex(of: "--summary-test") {
            let args = Array(CommandLine.arguments[(i + 1)...].prefix { !$0.hasPrefix("--") })
            Task { exit(await MeetingTest.summary(args)) }
            return
        }
        engine.onState = { [weak self] s in
            self?.refreshMenu()
            self?.firstRun?.refresh()
            self?.settings?.model.engineState = s
            if s == .ready {
                self?.warmMic()
                if self?.restarted == true { self?.restarted = false; self?.hud.flash("Restarted, ready", ok: true, for: 2.5) }
                else if self?.loadingShown == true { self?.hud.flash("Redpen is ready", ok: true, for: 2.5) }
                self?.loadingShown = false
            } else if s != .checking, self?.loadingShown == true {
                self?.loadingShown = false
                self?.flashNotReady()
            }
        }
        // `--draft-replace-test out.txt` checks draft replacement in the app in front: with "Mine stays. " already in the
        // box and the cursor after it, types two drafts, replaces the first with Whisper's version (and retypes the
        // second), then reads the box back. Writes pass or fail to out.txt.
        if let i = CommandLine.arguments.firstIndex(of: "--draft-replace-test"), i + 1 < CommandLine.arguments.count {
            let out = CommandLine.arguments[i + 1]
            let want = i + 2 < CommandLine.arguments.count ? CommandLine.arguments[i + 2] : "TextEdit"
            let ids = ["TextEdit": "com.apple.TextEdit", "Google Chrome": "com.google.Chrome"]
            if let id = ids[want], let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first { app.activate() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                Task { @MainActor in
                    var lines: [String] = ["app: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")", "trusted: \(AXIsProcessTrusted())"]
                    // Never type or delete anywhere but the test document: the app in front must be the expected one and
                    // the focus a text box.
                    guard NSWorkspace.shared.frontmostApplication?.localizedName == want, Insert.focus().kind == .text else {
                        lines.append("SKIPPED: \(want) with a text box was not in front")
                        try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
                        exit(2)
                    }
                    let el = Insert.focusedElement()?.0
                    func box() -> String { el.flatMap { Insert.value($0) } ?? "(can't read)" }
                    // Cursor to the end of the box (Command-Down).
                    if let pair = VoiceEvents.keyboardPair(key: 125, flags: .maskCommand) {
                        pair.down.post(tap: .cgSessionEventTap); pair.up.post(tap: .cgSessionEventTap)
                    }
                    usleep(300_000)
                    lines.append("before: \(box().debugDescription)")
                    // Drafts over 20 characters (more than one typed chunk each), with the same guard live drafts use.
                    let start = Date()
                    let quiet = { AppDelegate.userQuietSince(start) }
                    let d1 = "one two three four five six", d2 = "seven eight nine ten eleven"
                    let ok1 = await Insert.text(d1, while: quiet)
                    let a = String(repeating: " ", count: Insert.typedPadding) + d1
                    usleep(300_000)
                    let ok2 = await Insert.text(d2, while: quiet)
                    let b = String(repeating: " ", count: Insert.typedPadding) + d2
                    lines.append("draft 1 typed \(ok1), draft 2 typed \(ok2), still quiet \(quiet())")
                    usleep(300_000)
                    lines.append("drafts: \(box().debugDescription)")
                    let fixed = (a.first == " " ? " " : "") + "One, two, three, four, five, six."
                    let n = await Insert.backspace((a + b).count, while: quiet)
                    let ok = await Insert.type(fixed + b, while: quiet)
                    usleep(400_000)
                    let final = box()
                    lines.append("deleted \(n) of \((a + b).count), retyped \(ok)")
                    lines.append("after: \(final.debugDescription)")
                    let want = "Mine stays. One, two, three, four, five, six. seven eight nine ten eleven"
                    lines.append(final.hasSuffix(want) || final == want ? "PASS" : "FAIL (wanted \(want.debugDescription))")
                    try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
                    exit(0)
                }
            }
            return
        }
        // `--back-test out.txt AppName` checks typing into a box that is no longer in front: notes the focused box in the
        // named app, brings Finder forward, types into the noted box without bringing it back, and reads it.
        if let i = CommandLine.arguments.firstIndex(of: "--back-test"), i + 2 < CommandLine.arguments.count {
            let out = CommandLine.arguments[i + 1], want = CommandLine.arguments[i + 2]
            let ids = ["TextEdit": "com.apple.TextEdit", "Google Chrome": "com.google.Chrome"]
            if let id = ids[want], let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first { app.activate() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                var lines = ["app: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")"]
                guard NSWorkspace.shared.frontmostApplication?.localizedName == want, Insert.focus().kind == .text, let (el, _) = Insert.focusedElement() else {
                    lines.append("SKIPPED"); try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8); exit(2)
                }
                let before = Insert.value(el) ?? "?"
                NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.activate()
                usleep(600_000)
                lines.append("front now: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")
                let ok = Insert.textInto(el, "back where I started")
                lines.append("typed into the box in the background: \(ok)")
                lines.append("before: \(before.debugDescription)")
                lines.append("after: \((Insert.value(el) ?? "?").debugDescription)")
                try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
                exit(0)
            }
            return
        }
        // `--session-test clips.txt [pauseSeconds]` feeds each clip through a live dictation at talking speed and times
        // the wait after letting go.
        if let i = CommandLine.arguments.firstIndex(of: "--session-test"), i + 1 < CommandLine.arguments.count {
            let list = (try? String(contentsOfFile: CommandLine.arguments[i + 1], encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
            let pause = i + 2 < CommandLine.arguments.count ? Double(CommandLine.arguments[i + 2]) ?? 0.4 : 0.4
            var config = config
            // `--engine live` runs the Instant engine instead of Whisper.
            config.engine = CommandLine.arguments.firstIndex(of: "--engine").flatMap { $0 + 1 < CommandLine.arguments.count ? CommandLine.arguments[$0 + 1] : nil } ?? "whisper"
            Task { [config, engine] in
                await engine.prepare(config)
                for path in list where !path.isEmpty {
                    do { let r = try await engine.sessionTest(URL(fileURLWithPath: path), pause: pause, engine: config.engine); print("\((path as NSString).lastPathComponent): \(r.ms) ms after release: \(r.text)") }
                    catch { print("failed: \(error)") }
                    fflush(stdout)
                }
                exit(0)
            }
            return
        }
        // `--speed-test clip.wav [idleSeconds]` times Whisper on one clip, warm and after sitting idle.
        if let i = CommandLine.arguments.firstIndex(of: "--speed-test"), i + 1 < CommandLine.arguments.count {
            let path = CommandLine.arguments[i + 1]
            let idle = i + 2 < CommandLine.arguments.count ? Double(CommandLine.arguments[i + 2]) ?? 60 : 60
            var config = config
            config.engine = "whisper"
            Task { [config, engine] in
                await engine.prepare(config)
                do { try await engine.speedTest(URL(fileURLWithPath: path), idle: idle) } catch { print("failed: \(error)") }
                fflush(stdout); exit(0)
            }
            return
        }
        // `--stream-test files.txt out.jsonl [pauseSeconds]` writes each file whole and streamed (cut at pauses as a
        // live dictation would be), one JSON line each, with the wait after release. Whisper only.
        if let i = CommandLine.arguments.firstIndex(of: "--stream-test"), i + 2 < CommandLine.arguments.count {
            let list = (try? String(contentsOfFile: CommandLine.arguments[i + 1], encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
            let outPath = CommandLine.arguments[i + 2]
            let pause = i + 3 < CommandLine.arguments.count ? Double(CommandLine.arguments[i + 3]) ?? 0.5 : 0.5
            var config = config
            config.engine = "whisper"
            if ProcessInfo.processInfo.environment["VOICE_DRAFT"] == "1" { config.draftMode = true }
            FileManager.default.createFile(atPath: outPath, contents: nil)
            Task { [config, engine] in
                await engine.prepare(config)
                guard let h = FileHandle(forWritingAtPath: outPath) else { print("cannot write \(outPath)"); exit(1) }
                for path in list where !path.isEmpty {
                    do {
                        let env = ProcessInfo.processInfo.environment
                        if env["VOICE_DRAFT"] == "1" {
                            let row = try await engine.draftTest(URL(fileURLWithPath: path))
                            if let d = try? JSONSerialization.data(withJSONObject: row) { h.write(d); h.write(Data("\n".utf8)) }
                            print("\((path as NSString).lastPathComponent) done"); fflush(stdout)
                            continue
                        }
                        let row = try await engine.streamTest(URL(fileURLWithPath: path), chunker: Chunker(pauseSeconds: pause),
                                                              hints: env["VOICE_HINTS"] ?? "", carry: env["VOICE_CARRY"] == "1")
                        if let d = try? JSONSerialization.data(withJSONObject: row) { h.write(d); h.write(Data("\n".utf8)) }
                        print("\((path as NSString).lastPathComponent) done"); fflush(stdout)
                    } catch { print("\(path): \(error)") }
                }
                try? h.close()
                exit(0)
            }
            return
        }
        // `--transcribe file.wav` runs the engine over a file and prints the text: the engine checked without a mic.
        // `--transcribe-list files.txt out.jsonl` runs the engine over many files, one JSON line each, and skips
        // files already in the output so a stopped run picks up where it left off. Used for the accuracy benchmark.
        if let i = CommandLine.arguments.firstIndex(of: "--transcribe-list"), i + 2 < CommandLine.arguments.count {
            let list = (try? String(contentsOfFile: CommandLine.arguments[i + 1], encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
            let outPath = CommandLine.arguments[i + 2]
            var config = config
            if let e = CommandLine.arguments.firstIndex(of: "--engine"), e + 1 < CommandLine.arguments.count { config.engine = CommandLine.arguments[e + 1] }
            let done = Set(((try? String(contentsOfFile: outPath, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { line -> String? in
                (try? JSONSerialization.jsonObject(with: Data(line.utf8))) .flatMap { ($0 as? [String: Any])?["file"] as? String }
            })
            if !FileManager.default.fileExists(atPath: outPath) { FileManager.default.createFile(atPath: outPath, contents: nil) }
            Task { [config, engine] in
                await engine.prepare(config)
                guard let h = FileHandle(forWritingAtPath: outPath) else { print("cannot write \(outPath)"); exit(1) }
                h.seekToEndOfFile()
                var n = done.count
                for path in list where !path.isEmpty && !done.contains((path as NSString).lastPathComponent) {
                    let start = Date()
                    var row: [String: Any] = ["file": (path as NSString).lastPathComponent]
                    do { row["hyp"] = try await engine.transcribeFile(URL(fileURLWithPath: path), config: config) }
                    catch { row["error"] = "\(error)" }
                    row["secs"] = Date().timeIntervalSince(start)
                    if let d = try? JSONSerialization.data(withJSONObject: row) { h.write(d); h.write(Data("\n".utf8)) }
                    n += 1
                    if n % 25 == 0 { print("\(n) of \(list.count)"); fflush(stdout) }
                }
                try? h.close()
                print("done \(n) of \(list.count)")
                exit(0)
            }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--transcribe"), i + 1 < CommandLine.arguments.count {
            let url = URL(fileURLWithPath: CommandLine.arguments[i + 1])
            var config = config
            if let e = CommandLine.arguments.firstIndex(of: "--engine"), e + 1 < CommandLine.arguments.count { config.engine = CommandLine.arguments[e + 1] }
            Task { [config, engine] in
                await engine.prepare(config)
                do { print(try await engine.transcribeFile(url, config: config)) } catch { print("error: \(error)") }
                exit(0)
            }
            return
        }
        // `--media-check` logs which apps hold the speakers and how loud the Mac is playing right now.
        // `--tap-test pid seconds out.wav` records what one app plays through the same tap a dictation uses and writes
        // the 16 kHz copy the engines hear, for checking that the video's words can be written down (D-817).
        if let i = CommandLine.arguments.firstIndex(of: "--tap-test"), i + 3 < CommandLine.arguments.count,
           var pid = pid_t(CommandLine.arguments[i + 1]), let secs = Double(CommandLine.arguments[i + 2]) {
            let out = URL(fileURLWithPath: CommandLine.arguments[i + 3])
            var obj = AudioObjectID(0), size = UInt32(MemoryLayout<AudioObjectID>.size)
            var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                  mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj)
            let rec = SoundTap.Recording()
            SoundTap.loudness(of: [obj], for: secs, record: rec) { peak in
                let a = rec.mono16k()
                let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
                if let f = try? AVAudioFile(forWriting: out, settings: fmt.settings), let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(max(1, a.count))) {
                    b.frameLength = AVAudioFrameCount(a.count)
                    a.withUnsafeBufferPointer { if let base = $0.baseAddress { b.floatChannelData![0].update(from: base, count: a.count) } }
                    try? f.write(from: b)
                }
                print("tap-test: process \(obj), peak \(peak.map { String(format: "%.3f", $0) } ?? "none"), \(String(format: "%.2f", Double(a.count) / 16000)) s kept")
                exit(0)
            }
            return
        }
        // `--box-test pid` checks the start-box fingerprint on a real app (D-817): the focused box read again must
        // match, every other text box in its window must not, and the same box emptied (a sent message) must not.
        if let i = CommandLine.arguments.firstIndex(of: "--box-test"), i + 1 < CommandLine.arguments.count, let pid = pid_t(CommandLine.arguments[i + 1]) {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            usleep(800_000)
            func attr(_ e: AXUIElement, _ k: String) -> CFTypeRef? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, k as CFString, &v) == .success ? v : nil }
            var focused: CFTypeRef?
            for _ in 0..<20 where focused == nil { focused = attr(app, kAXFocusedUIElementAttribute); if focused == nil { usleep(250_000) } }
            guard let f = focused else { print("box-test: no focused box"); exit(1) }
            let el = f as! AXUIElement
            let start = Self.boxPrint(el, withText: true)
            print("box-test: start \(start.role ?? "?"), id \(start.identifier ?? "none"), frame \(start.frame.map { "\($0)" } ?? "none"), text \(start.text.map { "\($0.count) chars" } ?? "unreadable")")
            print("box-test: same box again -> \(BoxMatch.same(start: start, now: Self.boxPrint(el, withText: false), nowText: Insert.value(el), sameElement: true))")
            var boxes: [AXUIElement] = []
            func walk(_ e: AXUIElement, _ depth: Int) {
                guard depth < 40 else { return }
                if (attr(e, kAXRoleAttribute) as? String) == "AXTextArea" || (attr(e, kAXRoleAttribute) as? String) == "AXTextField" { boxes.append(e) }
                for c in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { walk(c, depth + 1) }
            }
            if let w = attr(el, kAXWindowAttribute) { walk(w as! AXUIElement, 0) }
            for o in boxes where !CFEqual(o, el) {
                print("box-test: other box in the window -> \(BoxMatch.same(start: start, now: Self.boxPrint(o, withText: false), nowText: Insert.value(o), sameElement: false))")
            }
            // Emptying is tried only on the test page, and the text is put back after.
            if ((start.url ?? "") + (start.title ?? "")).contains("rv-box-test") {
                let before = Insert.value(el) ?? ""
                AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, "" as CFString)
                usleep(300_000)
                print("box-test: same box after it was emptied -> \(BoxMatch.same(start: start, now: Self.boxPrint(el, withText: false), nowText: Insert.value(el), sameElement: true))")
                AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, before as CFString)
            } else { print("box-test: not the rv-box-test page, the box is left as it is") }
            exit(0)
        }
        // `--paste-test out.txt` checks the backup route on a real app (D-825): a new TextEdit document in front, the
        // text pasted in, read back, and the clipboard checked to be exactly what it was before.
        if let i = CommandLine.arguments.firstIndex(of: "--paste-test"), i + 1 < CommandLine.arguments.count {
            let out = CommandLine.arguments[i + 1]
            let before = NSWorkspace.shared.frontmostApplication
            let clip = ClipboardSnapshot.take()
            let doc = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("rv-paste-test-\(UUID().uuidString.prefix(6)).txt")
            try? "".write(to: doc, atomically: true, encoding: .utf8)
            NSWorkspace.shared.open([doc], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"), configuration: NSWorkspace.OpenConfiguration())
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { Task { @MainActor in
                var lines: [String] = []
                let te = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").first
                te?.activate()
                usleep(600_000)
                // Only into the test document: anything else in front and nothing is pasted.
                func attr(_ e: AXUIElement, _ k: String) -> CFTypeRef? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, k as CFString, &v) == .success ? v : nil }
                var ok = false
                if let pid = te?.processIdentifier, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                   let f = attr(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute),
                   let w = attr(f as! AXUIElement, kAXWindowAttribute), ((attr(w as! AXUIElement, kAXTitleAttribute) as? String) ?? "").contains("rv-paste-test") {
                    let el = f as! AXUIElement
                    let first = Task { await Insert.paste("Pasted by the backup route.") }
                    try? await Task.sleep(for: .milliseconds(10))
                    let second = await Insert.paste(" Twice.")
                    let result = await first.value
                    lines.append("pasted: \(result.landed)")
                    lines.append("overlapping paste refused: \(!second.landed)")
                    lines.append("box now: \((Insert.value(el) ?? "?").debugDescription)")
                    ok = true
                } else { lines.append("refused: the test document wasn't in front") }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    lines.append("clipboard back exactly as before: \(clip.matches())")
                    let close = NSAppleScript(source: "tell application \"TextEdit\" to close (every document whose name starts with \"rv-paste-test\") saving no")
                    close?.executeAndReturnError(nil)
                    try? FileManager.default.removeItem(at: doc)
                    before?.activate()
                    lines.append(ok ? "done" : "not run")
                    try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
                    exit(0)
                }
            } }
            return
        }
        if CommandLine.arguments.contains("--media-check") {
            let players = Media.playingApps()
            SoundTap.loudness(of: players.map(\.object), for: 0.25) { peak in
                Log.note("media-check: apps [\(players.map(\.name).joined(separator: ", "))], loudness \(peak.map { String(format: "%.4f", $0) } ?? "no tap"), playing \(MediaGate.isPlaying(peak: peak))")
                exit(0)
            }
            return
        }
        // `--settings-shot out.png [dark]` draws the settings window to a picture and quits: the layout checked without clicking.
        if let i = CommandLine.arguments.firstIndex(of: "--settings-shot"), i + 1 < CommandLine.arguments.count {
            Ink.registerFonts()
            NSApp.appearance = NSAppearance(named: CommandLine.arguments.contains("dark") ? .darkAqua : .aqua)
            // `command`: drawn with Better summary set to your own command. Given at init, so nothing is saved.
            var shown = config
            if CommandLine.arguments.contains("command") { shown.betterSummaryWith = "command"; shown.betterSummaryCommand = "ollama run llama3.2" }
            // `room`: drawn with Tell people apart in person and Know my voice on (D-1034).
            if CommandLine.arguments.contains("room") { shown.roomVoices = true; shown.knowMyVoice = true }
            let model = SettingsModel(config: shown, engine: engine) { _ in }
            let sample = StatsModel.sample(now: Date())
            model.statsTotal = { let s = Stats.score(sample); return (s.words, s.seconds) }
            // `ready`: drawn as a Mac where the chosen engine has finished loading (for the README pictures).
            if CommandLine.arguments.contains("ready") { model.engineState = .ready }
            // Drawn as a Mac with Claude Code and Codex signed in, for Better summary's row (D-956).
            if CommandLine.arguments.contains("ready") { model.summaryInstalled = ["claude", "chatgpt"] }
            let v = NSHostingView(rootView: SettingsView(model: model).buttonBorderShape(.roundedRectangle(radius: 4)))
            v.frame = NSRect(x: 0, y: 0, width: 540, height: 2900)
            let w = NSWindow(contentRect: v.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            w.contentView = v; v.layoutSubtreeIfNeeded(); v.display()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                // Twice the size, as a Retina screen shows it.
                if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(v.bounds.width * 2), pixelsHigh: Int(v.bounds.height * 2),
                                              bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                              bytesPerRow: 0, bitsPerPixel: 0) {
                    rep.size = v.bounds.size
                    v.cacheDisplay(in: v.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
                }
                exit(0)
            }
            return
        }
        // `--meeting-bar-shot folder` draws the meeting bar in each of its states to pictures and quits (D-957).
        if let i = CommandLine.arguments.firstIndex(of: "--meeting-bar-shot"), i + 1 < CommandLine.arguments.count {
            meetingBar.snapshots(to: URL(fileURLWithPath: CommandLine.arguments[i + 1], isDirectory: true)) { exit(0) }
            return
        }
        // `--menu-shot out.png [dark]` draws the menu bar panel to a picture and quits.
        if let i = CommandLine.arguments.firstIndex(of: "--menu-shot"), i + 1 < CommandLine.arguments.count {
            Ink.registerFonts()
            NSApp.appearance = NSAppearance(named: CommandLine.arguments.contains("dark") ? .darkAqua : .aqua)
            menu.state = menuState()
            let now = Date()
            let sample = StatsModel.sample(now: now)
            let today = Stats.today(sample, now: now, typing: 40), total = Stats.score(sample, typing: 40)
            menu.state.todayWords = today.words; menu.state.todayWPM = today.wordsPerMinute; menu.state.todaySaved = today.minutesSaved
            menu.state.totalWords = total.words; menu.state.totalSaved = total.minutesSaved
            // `ready`: drawn as a set-up Mac (engine loaded, Fn key already set), for the README pictures.
            if CommandLine.arguments.contains("ready") { menu.state.ready = true; menu.state.status = "Ready"; menu.state.warning = nil }
            // `meeting`: drawn 12:34 into meeting notes, with an earlier meeting's notes being written (D-951); the README picture leaves the earlier meeting out.
            if CommandLine.arguments.contains("meeting") {
                menu.state.meetingStarted = Date().addingTimeInterval(-754)
                if !CommandLine.arguments.contains("ready") { menu.state.notesStatus = "Writing notes 40%" }
            }
            let v = NSHostingView(rootView: MenuPanel(model: menu))
            v.frame = NSRect(origin: .zero, size: v.fittingSize)
            Self.shoot(v, to: CommandLine.arguments[i + 1])
            return
        }
        // `--history-shot out.png [dark]` draws the history window with the history in the folder in use (README).
        if let i = CommandLine.arguments.firstIndex(of: "--history-shot"), i + 1 < CommandLine.arguments.count {
            Ink.registerFonts()
            NSApp.appearance = NSAppearance(named: CommandLine.arguments.contains("dark") ? .darkAqua : .aqua)
            let model = HistoryModel(history: history, keep: config.historyKeep ?? "all"); model.reload()
            model.entries = Array(model.entries.prefix(5))
            let v = NSHostingView(rootView: HistoryView(model: model, eager: true).buttonBorderShape(.roundedRectangle(radius: 4)))
            v.frame = NSRect(x: 0, y: 0, width: 560, height: 600)
            Self.shoot(v, to: CommandLine.arguments[i + 1])
            return
        }
        // `--firstrun-shot out.png [dark]` draws the first-run window as a new Mac sees it, nothing allowed yet.
        if let i = CommandLine.arguments.firstIndex(of: "--firstrun-shot"), i + 1 < CommandLine.arguments.count {
            Ink.registerFonts()
            NSApp.appearance = NSAppearance(named: CommandLine.arguments.contains("dark") ? .darkAqua : .aqua)
            // Drawn after a newcomer has set up and said the practice sentence (`fresh`: before anything is allowed).
            let host = FirstRunHost(engineState: { "ready" }, micName: { "MacBook Pro Microphone" }, watchLevel: { _ in }, stopLevel: {},
                                    setMic: { _ in }, setTalkKey: { _ in }, restartKeys: {}, relaunch: {}, openSettings: {})
            let model = FirstRunModel(config: config, host: host)
            model.fnProblem = nil; model.micName = "MacBook Pro Microphone"; model.engine = "ready"
            if CommandLine.arguments.contains("fresh") {
                model.mic = .notDetermined; model.access = false
            } else if CommandLine.arguments.contains("fn") {
                model.mic = .authorized; model.access = true; model.level = 0.4; model.fnProblem = "Fn also starts Apple's dictation"
            } else {
                model.mic = .authorized; model.access = true; model.level = 0.62; model.keySeen = true
                model.practice = "Redpen Voice is ready to go."; model.practiced = true
            }
            let v = NSHostingView(rootView: FirstRunView(model: model).buttonBorderShape(.roundedRectangle(radius: 4)))
            v.frame = NSRect(x: 0, y: 0, width: 540, height: 700)
            Self.shoot(v, to: CommandLine.arguments[i + 1])
            return
        }
        if CommandLine.arguments.contains("--mics") {
            for d in Mics.all() { print("\(d.uid)\t\(d.name)") }
            print("default\t\(Mics.defaultInput()?.name ?? "?")")
            exit(0)
        }
        recorder.deviceUID = config.inputDevice
        followDefaultMic()
        // `--mic-test 3` listens for three seconds on the configured mic and prints frames, peak and the engine's text.
        if let i = CommandLine.arguments.firstIndex(of: "--mic-test"), i + 1 < CommandLine.arguments.count, let secs = Double(CommandLine.arguments[i + 1]) {
            Task { [config, engine, recorder] in
                await engine.prepare(config)
                guard let f = engine.audioFormat else { print("no format"); exit(1) }
                do { try recorder.start(format: f) } catch { print("mic start failed: \(error)"); exit(1) }
                try? await Task.sleep(for: .seconds(1))
                let (s, m) = engine.session(config)
                s.start(module: m, vocabulary: [])
                recorder.begin(onBuffer: { s.push($0) }, onLevel: { _ in })
                try? await Task.sleep(for: .seconds(secs))
                let line = "frames \(recorder.pushedFrames) (\(Double(recorder.pushedFrames) / 16000)s) peak \(recorder.peak) from \(recorder.inputName)"
                print(line); Log.note("mic-test: " + line)
                recorder.end()
                do { let t = try await s.finish(); print("text: " + t); Log.note("mic-test text: \(t.count) chars") } catch { print("finish error: \(error)") }
                exit(0)
            }
            return
        }
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.image = VoiceMenuBarIcon.image()
        status.button?.target = self
        status.button?.action = #selector(togglePanel)
        setUpPanel()
        Self.applyAppearance(config)
        SFSpeechRecognizer.requestAuthorization { s in Log.note("speech permission: \(s.rawValue)") }
        Task { await engine.prepare(config) }
        keys.keys = HoldKey.keys(for: config.talkKeyChoice); keys.doubleTap = config.doubleTap ?? true
        fixWatch.onLearn = { [weak self] f in self?.learn(f) }
        keys.onHandsFree = { [weak self] in self?.handsFreeOn() }
        keys.canBegin = { [weak self] in
            guard let self else { return false }
            return !self.quitting && !self.busy && self.session == nil && self.writing == 0 && self.testFile == nil
        }
        keys.onDown = { [weak self] at in self?.begin(at: at); return self?.pendingStart != nil || self?.session != nil }
        keys.onBlocked = { [weak self] in
            self?.hud.blockedHoldNotice()
        }
        keys.onUp = { [weak self] at in self?.end(at: at) }
        keys.onCancel = { [weak self] reason in self?.cancel(reason: reason) }
        keys.onConfirm = { [weak self] in self?.confirmStart() }
        keys.onPendingTap = { [weak self] until in
            self?.deliveries.deferTap(until: Date().addingTimeInterval(max(0, until - ProcessInfo.processInfo.systemUptime)))
        }
        keys.onEscape = { [weak self] at, repeated in
            guard let self else { return false }
            if self.waitingText != nil { return self.escapePressed(at: at, repeated: repeated) }
            if self.hud.dismissExtras() { self.escapePresses = EscapeTwice(); return true }
            return self.escapePressed(at: at, repeated: repeated)
        }
        keys.heldByEnter = { [enterTap] at in enterTap.held(at: at) }
        enterTap.setTalkKeys(keys.keys.map(\.code))
        keys.start()
        // After the key watchers, so this tap sees Enter first and the others never see a held one.
        enterTap.onHold = { [weak self] id, at in MainActor.assumeIsolated { self?.enterHeld(id, at: at) } }
        enterTap.onSent = { [weak self] id, why in MainActor.assumeIsolated { self?.enterSent(id, why: why) } }
        enterTap.onDropped = { [weak self] id, why in MainActor.assumeIsolated { self?.enterDropped(id, why: why) } }
        enterTap.start()
        let armTimer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refreshEnterArm() } }
        RunLoop.main.add(armTimer, forMode: .common)
        enterArmTimer = armTimer
        hud.onRested = { [weak self] in self?.pasteNotice = false }
        let barGuard = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hud.restIfStuck(idle: self.session == nil && self.pendingStart == nil && self.writing == 0 && !self.busy
                                     && self.testFile == nil && self.finishingDrafting == nil && self.meeting == nil)
                self.hud.recoverIfPending()
            }
        }
        RunLoop.main.add(barGuard, forMode: .common)
        pasteKey = Shortcut(id: 1, keyCode: kVK_ANSI_V, name: "Control-Option-V") { [weak self] in self?.pasteLastNow(triggerKey: CGKeyCode(kVK_ANSI_V)) }
        undoKey = Shortcut(id: 2, keyCode: kVK_ANSI_Z, name: "Control-Option-Z") { [weak self] in self?.takeBack() }
        updateSwapKey()
        installWatches()
        if !config.firstRunDone || !AXIsProcessTrusted() {
            let w = FirstRunWindow(config: config, host: firstRunHost())
            w.onDone = { [weak self] in guard let self else { return }; self.config = Config.load(); self.syncSettings(); self.refreshMenu(); self.warmMic() }
            firstRun = w
            w.show()
        }
        // One copy at a time: a second one (opened by hand while the watchdog reopens it) goes quietly.
        // The loser leaves no quit note: the note is per copy, and the running copy's watchdog must still guard it.
        if !Watchdog.takeLock() { Log.note("another copy is running, this one quits"); exit(0) }
        // Stats are read only now that this is the only copy (D-837), and counted from the history once, before the
        // history is trimmed to what you chose to keep.
        stats.reload()
        if let p = stats.problem { Log.note("stats: \(p)") }
        if !stats.backfilled {
            let saved = stats.backfillIfNeeded(history.all())
            Log.note("stats: counted \(stats.days.reduce(0) { $0 + $1.dictations }) dictations from the history" + (saved ? "" : ", not saved yet (stats.json couldn't be written)"))
        }
        history.apply(keep: config.historyKeep ?? "all", atLaunch: true)
        if config.historyKeep == "none" { wordSuggestions.clear() }
        refreshMenu()
        Watchdog.start()
        restarted = CommandLine.arguments.contains("--restarted")
        Updates.shared.start()
        updateWatch = Updates.shared.$waiting.sink { [weak self] _ in DispatchQueue.main.async { self?.refreshMenu() } }
        // Which build (D-1034): the words-landed count starts "since this build" from its first launch.
        Log.note("launched \(AppInfo.buildLine)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.offerUnfinishedMeetings(asked: false) }
        Log.note("keyboard: AppleFnUsageType \(FnKey.usage)\(FnKey.problem.map { ", \($0)" } ?? "")")
    }

    private var pasteNotice = false
    private var pasteNoticeWatch: Any?

    private func keepForPaste(_ text: String = "Press ⌃⌥V to paste your words") {
        pasteNotice = true
        hud.show(text, level: false)
        hud.expireNotice(after: 8)
    }

    private func dismissPasteNotice() {
        guard pasteNotice else { return }
        pasteNotice = false
        // Dismiss directly to the configured idle state, without a Done tick.
        hud.rest()
    }

    /// Watches for your own typing and clicks. Set up again when Accessibility arrives (watchers made before it can
    /// stay deaf).
    private func installWatches() {
        if let t = typingWatch { NSEvent.removeMonitor(t) }
        if let c = clickWatch { NSEvent.removeMonitor(c) }
        if let a = activationWatch { NSWorkspace.shared.notificationCenter.removeObserver(a) }
        if let monitor = pasteNoticeWatch { NSEvent.removeMonitor(monitor) }
        pasteNoticeWatch = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            if event.type != .keyDown {
                OwnWindowClicks.shared.record(event.type == .leftMouseDown ? .left : event.type == .rightMouseDown ? .right : .other, at: event.timestamp)
            } else { MainActor.assumeIsolated { self?.dismissPasteNotice() } }
            return event
        }
        // Any key you type yourself after a dictation means take-back must not guess. Our own typing is skipped.
        let me = Int64(ProcessInfo.processInfo.processIdentifier)
        typingWatch = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) != me, self?.enterTap.held(at: e.timestamp) != true {
                MainActor.assumeIsolated {
                    self?.dismissPasteNotice()
                    if let self, !DraftInput.isTalkKey(Int(e.keyCode), configured: self.keys.keys.map(\.code)) {
                        Insert.typedSince = true
                        self.userActedAt = Date()
                        // Escape now reaches your app while you talk (D-987). It types nothing, so the box still
                        // reads as Voice left it; its text is still checked at the ending.
                        if EscapeTwice.marksBoxEdited(keyCode: Int(e.keyCode)) {
                            let sent = EnterSend.owns(keyCode: Int(e.keyCode), flags: UInt64(e.modifierFlags.rawValue))
                            self.userTypedInStartBox(sent: sent)
                            if sent, self.startTargetUncertain { self.uncheckedSendDelivery = self.delivery }
                        }
                    }
                }
            }
        }
        // A click pauses drafts. Recovery reads the original element after the mouse settles.
        clickWatch = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                let button: OwnWindowClicks.Button = event.type == .leftMouseDown ? .left : event.type == .rightMouseDown ? .right : .other
                guard OwnWindowClicks.shared.recordExternal(button, at: event.timestamp),
                      let self else { return }
                self.dismissPasteNotice()
                self.userActedAt = Date()
                if self.waitingText != nil { self.scheduleWaitingClickCheck(at: event.timestamp) }
                self.liveClick(at: event.timestamp)
            }
        }
        activationWatch = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.liveAppActivated(pid: app.processIdentifier)
            }
        }
    }

    private func liveAppActivated(pid: pid_t) {
        if let d = drafting, session === d.owner, let start = d.startBox, pid != start.pid { lockDraftFocus(d) }
        if let d = finishingDrafting, session == nil, let start = d.startBox, pid != start.pid { lockDraftFocus(d) }
        if session != nil, !onBar, drafting == nil, let start = startBox, pid != start.pid { lockPieceFocus(liveTyping) }
    }

    private func liveClick(at time: Double) {
        guard let s = session, !onBar else { return }
        if let d = drafting {
            guard !d.leftStartBox, !d.draftsStopped || d.clickPaused else { return }
            d.clickPaused = true; d.checksStopped = true; d.stopWhy = .clicked
            stopDrafts(d)
            scheduleClickRecovery(d)
        } else if let start = startBox, !liveTyping.stopped {
            let live = liveTyping
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(FinishInBox.mouseSettle))
                guard let self, self.session === s, self.liveTyping === live,
                      OwnWindowClicks.shared.snapshot().userClickAt == time else { return }
                _ = self.livePieceAtStart(live, start)
            }
        }
    }

    private func watchSetupMic(_ level: @escaping (Float) -> Void) {
        recorder.watchLevel(level)
        let format = engine.audioFormat ?? AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        do { try recorder.ensureWarm(format: format) }
        catch { Log.note("first run: mic failed \((error as NSError).code)") }
    }

    /// What the first window needs (D-825).
    private func firstRunHost() -> FirstRunHost {
        FirstRunHost(
            engineState: { [weak self] in self?.engineWord ?? "" },
            micName: { [weak self] in self?.recorder.inputName ?? "" },
            watchLevel: { [weak self] f in
                guard let self else { return }
                self.watchSetupMic(f)
            },
            stopLevel: { [weak self] in self?.recorder.watchLevel(nil) },
            setMic: { [weak self] uid in
                guard let self else { return }
                self.config.inputDevice = uid; self.recorder.deviceUID = uid; self.syncSettings()
                let fmt = self.engine.audioFormat ?? AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
                do { try self.recorder.start(format: fmt) } catch { Log.note("first run: mic failed \(error.localizedDescription)") }
            },
            setTalkKey: { [weak self] choice in
                guard let self else { return }
                self.config.talkKey = choice; self.keys.keys = HoldKey.keys(for: choice); self.enterTap.setTalkKeys(self.keys.keys.map(\.code)); self.syncSettings(); self.refreshMenu()
            },
            restartKeys: { [weak self] in
                guard let self else { return }
                self.keys.restart(); self.installWatches(); self.enterTap.start()
                Log.note("first run: Accessibility arrived, key watchers set up again")
            },
            relaunch: { [weak self] in self?.relaunch() },
            openSettings: { [weak self] in self?.openSettings() },
            changed: { [weak self] in guard let self else { return }; self.config = Config.load(); self.syncSettings(); self.refreshMenu() }
        )
    }

    /// Opens a fresh copy and quits this one: a clean quit (the watchdog stays quiet), the new copy starts after.
    private func relaunch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The app's path goes in as an argument, never inside the command text.
        p.arguments = ["-c", "sleep 1.5; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? p.run()
        Log.note("first run: restarting")
        NSApp.terminate(nil)
    }

    /// Finish and save every outstanding dictation before answering AppKit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch dictationQuit.request(unfinished: hasUnfinishedDictation) {
        case .finishFirst:
            Log.note("quit asked mid-dictation, finishing first")
            let timer = Timer(timeInterval: 60, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.quitWaitExpired() }
            }
            quitDeadline = timer
            RunLoop.main.add(timer, forMode: .common)
            RunLoop.main.add(timer, forMode: .modalPanel)
            // Starting can fail synchronously in end(). Let AppKit receive terminateLater before replying.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.quitting, self.session != nil || self.pendingStart != nil else { return }
                self.end()
            }
            return .terminateLater
        case .alreadyWaiting:
            return .terminateLater
        case .askBeforeDiscarding:
            let alert = NSAlert()
            alert.messageText = "Quit before Voice finishes writing?"
            alert.informativeText = "Quitting now can lose words from your unfinished dictation."
            alert.addButton(withTitle: "Keep Writing")
            alert.addButton(withTitle: "Quit Anyway")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        case .quit:
            break
        }
        if pausedMedia || browserTakeover != nil || browserResume != nil { releaseMediaOnQuit() }
        return .terminateNow
    }

    private var dictationQuit = DictationQuit.idle
    private var quitting: Bool { dictationQuit == .waiting }
    private var quitDeadline: Timer?
    private var hasUnfinishedDictation: Bool { pendingStart != nil || session != nil || writing > 0 || endingBookkeeping.pending }

    private func replyIfQuitDone() {
        guard dictationQuit.workChanged(unfinished: hasUnfinishedDictation) else { return }
        quitDeadline?.invalidate()
        quitDeadline = nil
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    private func quitWaitExpired() {
        guard hasUnfinishedDictation else { replyIfQuitDone(); return }
        guard dictationQuit.timeout() else { return }
        quitDeadline = nil
        NSApp.reply(toApplicationShouldTerminate: false)
        hud.writing("Still writing. Quit again for options.", showNotice: true)
    }

    private var updateWatch: AnyCancellable?
    /// The dictation a video decision belongs to, kept even after you let go, and how much of it came from before the
    /// key went down. A new one for every press.
    @MainActor final class PendingMedia { weak var session: Transcriber.Session?; var preRoll = 0 }
    private var pendingMedia = PendingMedia()

    /// Calls back once the apps' sound has gone quiet (checked every tenth of a second), or after `tries` checks.
    /// Draws a view to a PNG at twice its size, as a Retina screen shows it, then quits. For the README pictures.
    static func shoot(_ v: NSView, to path: String) {
        let w = NSWindow(contentRect: v.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        w.contentView = v; v.layoutSubtreeIfNeeded(); v.display()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(v.bounds.width * 2), pixelsHigh: Int(v.bounds.height * 2),
                                          bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                          bytesPerRow: 0, bitsPerPixel: 0) {
                rep.size = v.bounds.size
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
            exit(0)
        }
    }

    nonisolated static func waitForQuiet(_ apps: [AudioObjectID], tries: Int, record: SoundTap.Recording? = nil, done: @escaping @Sendable (Date) -> Void) {
        SoundTap.loudness(of: apps, for: 0.1, record: record) { peak in
            if !MediaGate.isPlaying(peak: peak) || tries <= 0 { done(Date()) } else { waitForQuiet(apps, tries: tries - 1, record: record, done: done) }
        }
    }
    /// Reopened by the watchdog after a crash: the bar says so once the engine is ready.
    private var restarted = false

    func applicationWillTerminate(_ n: Notification) {
        // A deferred quit can still be cancelled. Keep capturing until AppKit commits to termination.
        liveWords.stop()
        if let m = meeting {
            _ = m.stop()
            meeting = nil
            Log.note("meeting: quit mid-meeting, the recording is kept for the next launch")
        }
        Watchdog.markCleanQuit()
    }
    /// Dictations whose words are still being written. The pause is held until the last one is done.
    private var writing = 0
    /// The press whose recording the mic is feeding. Only that press may stop it.
    private var micOwner = 0
    /// A cancelled short tap returns delivery to the previous dictation; microphone ownership never goes back.
    private var deliveries = DictationDelivery()
    private var delivery: Int { deliveries.current }

    private var engineWord: String {
        switch engine.state {
        case .ready: return "ready"
        case .checking: return "checking"
        case .unsupported: return "unsupported"
        case .downloading(let p): return "downloading\(p)"
        case .failed(let s): return "failed: " + s
        }
    }

    // MARK: Dictation

    /// Keeps the mic open with a short memory, so the first syllable is never lost. Needs the mic allowed first.
    /// When the Mac's input changes (lid closed, interface plugged in), move the warm mic with it,
    /// unless a specific mic was picked in Settings.
    private func followDefaultMic() {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.remicIfDefaultMoved(reason: "Mac input changed") }
        }
    }

    /// Restarts the warm mic on the Mac's current input if it has moved. Waits if a dictation is running.
    private func remicIfDefaultMoved(reason: String) {
        guard config.inputDevice.isEmpty, session == nil, pendingStart == nil, testFile == nil, meeting == nil,
              !recorder.isCapturing,
              let now = Mics.defaultInput()?.uid, now != recorder.currentUID else { return }
        Log.note("mic: \(reason), moving to \(Mics.defaultInput()?.name ?? now)")
        guard let format = engine.audioFormat, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        recorder.restartWarm(format: format)
    }

    private func warmMic() {
        // Restarting the mic mid-meeting would end the Me track: the change waits for the meeting to stop.
        guard meeting == nil else { Log.note("mic: change waits until the meeting stops"); return }
        guard let format = engine.audioFormat, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        do { try recorder.start(format: format) } catch { Log.note("mic warm failed: \(error.localizedDescription)") }
    }

    /// The warm path shows the bar and attaches bounded memory. A cold mic starts on this same press.
    @MainActor private final class PendingStart {
        let id: Int
        let audio: TalkCapture<AVAudioPCMBuffer>
        let format: AVAudioFormat
        let targetStamp: StartTarget.Stamp
        let began = Date()
        let beganUptime = ProcessInfo.processInfo.systemUptime
        var targetWait: StartTargetWait
        var input: DraftInput?
        var preRoll = 0
        var confirmed = false
        var targetDone = false
        var targetUncertain = false
        var activated = false
        var releasedUptime: TimeInterval?
        var activate: (() -> Void)?
        var mediaRecording: SoundTap.Recording?
        init(id: Int, format: AVAudioFormat, stamp: StartTarget.Stamp) {
            self.id = id; self.format = format; targetStamp = stamp
            targetWait = StartTargetWait(at: beganUptime)
            audio = TalkCapture(maxFrames: Int(format.sampleRate * 3))
        }
    }
    private var pendingStart: PendingStart?
    private var startTargetUncertain = false
    /// The dictation whose start box couldn't be checked and during which Enter went out (D-1603): the one send
    /// Voice can see without a box record.
    private var uncheckedSendDelivery: Int?
    private var slowTargets = 0, cappedTargets = 0

    /// A press came while the engine was loading, so the bar is saying so until that changes.
    private var loadingShown = false
    private func flashNotReady() { hud.flash(engineWord == "ready" ? "Not ready" : "Engine " + engineWord) }

    private func begin(at timestamp: TimeInterval) {
        dismissPasteNotice()
        if pendingStart != nil { cancel(reason: .tapTimeout) }
        if meeting != nil { hud.flash("Meeting notes are on", for: 1.5); return }
        guard !busy, session == nil, testFile == nil else { return }
        guard engine.state == .ready, let format = engine.audioFormat else {
            // Right after a login the engine can take minutes. The message stays up until onState reports a change.
            if engine.state == .checking { loadingShown = true; hud.show(HUD.loadingMessage, level: false) } else { flashNotReady() }
            return
        }
        loadingShown = false  // a press that got through: the "ready" message must not cover its bar
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { hud.flash("Allow the microphone"); return }
        let capture = PendingStart(id: keys.captureID, format: format, stamp: StartTarget.stamp())
        capture.input = keys.trackDraft(since: capture.beganUptime)
        if let held = enterTap.waitingID() { enterTap.drop(held, why: "a new press began") }
        pendingStart = capture
        // Take over the existing pause on accepted down, before any asynchronous discovery can race its resume.
        resumeWork?.cancel(); resumeWork = nil
        if case .chrome(let token, let hold) = heldMedia, !token.isEmpty,
           pausedMedia || browserResume != nil || browserTakeover != nil {
            let operation = browserPause
            let askRunning = operation.map { !$0.finished } ?? false
            if MediaHold.nextPressTakesOver(hold, askRunning: askRunning) || browserTakeover != nil {
                // Only tabs that are held, never answered, or are being played again right now are asked again.
                // A tab that answered with nothing playing is left to the new pass's own search.
                let known = Set(hold.releaseTabs).union(browserResume?.tabs ?? []).union(browserTakeover?.candidates ?? [])
                browserTakeover = (known.sorted(), Set(hold.held).union(browserTakeover?.tabs ?? []),
                                   operation?.reconciliationTokens ?? (browserInheritedTokens + [token]))
            } else {
                // The last ask paused nothing, so there is no pause to take over: this press starts fresh.
                dropEmptyChromeAsk()
            }
        }
        if pausedMedia { pausedMedia = true } // Invalidate an older in-flight resume listen too.
        else { mediaPause.release() }
        browserResume?.cancel(); browserResume = nil
        browserPause?.transfer(to: mediaPause.generation)
        press += 1
        deliveries.begin()
        startedAt = capture.began
        pressedUptime = timestamp
        startBox = nil
        startTargetUncertain = false
        // No target, names file or media discovery before show/attach. A cold mic starts after ordering the bar.
        hud.traceID = capture.id
        hud.captureImmediately()
        hud.style = config.levelLook == "off" ? "pen" : config.levelLook
        hud.micName = recorder.inputName
        hud.show("", level: true)
        guard attachPressMic(capture) else { return }
        escapePresses = EscapeTwice()
        hud.flushInitialDisplay()
        // Return to AppKit so the already-ordered panel can paint before engine/target/media work.
        DispatchQueue.main.async { [weak self] in self?.prepareStart(capture) }
    }

    private func attachPressMic(_ capture: PendingStart) -> Bool {
        let cold = !recorder.isRunning
        if cold { hud.flushInitialDisplay() }
        // Attach before opening hardware. A warm stream keeps its pre-roll and any late callback.
        capture.preRoll = Int(recorder.begin(at: pressedUptime, onBuffer: { capture.audio.append($0, frames: Int($0.frameLength)) },
            onLevel: { [weak self] v in DispatchQueue.main.async { self?.hud.level(v) } },
            onFirstLiveBuffer: { frames in StartTrace.note(.firstMicBuffer, gesture: capture.id, count: frames) }))
        micOwner = press
        StartTrace.note(.captureAttached, gesture: capture.id, count: capture.preRoll)
        if cold {
            do { try recorder.startForPress(format: capture.format) }
            catch {
                Log.note("mic failed: \((error as NSError).code)"); failStart("No microphone"); return false
            }
        }
        let owner = micOwner
        let format = capture.format
        DispatchQueue.main.asyncAfter(deadline: .now() + Recorder.bufferGrace) { [weak self] in
            self?.recoverPressMic(owner: owner, format: format)
        }
        return true
    }

    private func recoverPressMic(owner: Int, format: AVAudioFormat) {
        let stillPressed: () -> Bool = { [weak self] in
            guard let self, self.micOwner == owner, self.meeting == nil, self.testFile == nil else { return false }
            return self.pendingStart.map { $0.confirmed && $0.releasedUptime == nil } ?? (self.session != nil)
        }
        guard stillPressed() else { return }
        do { try recorder.recoverPressIfEmpty(format: format, stillPressed: stillPressed) }
        catch { Log.note("mic: press reopen failed code \((error as NSError).code)") }
    }

    private func prepareStart(_ capture: PendingStart) {
        guard pendingStart === capture else { return }
        liveWordsDictation = LiveWordsPriority.shared.begin()
        if firstRun?.isOpen == true { firstRun?.keySeen() }
        suggestionWork?.cancel(); hud.hideSuggestion()
        if waitingText != nil { stopWaiting(); Log.note("insert: new press, the waiting words stay for paste") }
        fixWatch.finish()
        let (s, module) = engine.session(config)
        session = s
        s.traceID = capture.id
        sessionEngine = config.engine
        refreshEnterArm()
        let pending = PendingMedia()
        pending.session = s; pending.preRoll = capture.preRoll
        pendingMedia = pending
        // Freeze media cleanup against a timeout before any stream can use the opening.
        if config.pauseMedia && !pausedMedia { s.holdForMedia() }
        capture.activate = { [weak self, weak s, weak capture] in
            guard let self, let s, let capture else { return }
            self.activateStart(capture, session: s, module: module)
        }
        StartTarget.discover(capture.targetStamp) { [weak self, weak capture] target in
            DispatchQueue.main.async {
                guard let self, let capture, self.pendingStart === capture, !capture.targetDone else { return }
                self.resolveStartTarget(capture, target: target)
            }
        }
        // Keep audio buffered through the full discovery budget. Only then use the original synchronous path.
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, capture.beganUptime + StartTargetWait.cap - ProcessInfo.processInfo.systemUptime)) { [weak self, weak capture] in
            guard let self, let capture, self.pendingStart === capture, !capture.targetDone else { return }
            self.resolveStartTarget(capture, target: nil)
        }
        let thisPress = press
        StartTrace.note(.mediaStart, gesture: capture.id)
        let receivePlayers: @MainActor @Sendable ([Media.Player]) -> Void = { [weak self, weak s, weak capture] players in
            guard let self, let s, let capture else { return }
            guard self.session === s, self.press == thisPress else {
                s.mediaUnchecked(reason: "pressEndedBeforeMediaDiscovery"); s.mediaSettled(); return
            }
            self.startMedia(players, session: s, pending: pending, capture: capture, press: thisPress)
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let players = Media.playingApps()
            DispatchQueue.main.async { receivePlayers(players) }
        }
        activateIfReady(capture)
    }

    private func startTargetUnchanged(_ capture: PendingStart) -> Bool {
        StartTarget.stamp() == capture.targetStamp && capture.input?.snapshot().typingAt == nil
    }

    /// The pre-change synchronous capture, used only after the background cap. The same full identity/input
    /// checks apply before and after it; focus, window and fingerprint must also survive the blocking reads.
    private func fallbackStartTarget(_ capture: PendingStart) -> StartTarget.Snapshot? {
        guard startTargetUnchanged(capture), Insert.focus().kind == .text,
              let (element, pid) = Insert.focusedElement(), pid == capture.targetStamp.pid else { return nil }
        let window = Self.boxWindow(element)
        let print = Self.boxPrint(element, withText: true)
        guard let (current, currentPID) = Insert.focusedElement(), currentPID == pid, CFEqual(current, element),
              let window, let currentWindow = Self.boxWindow(current), CFEqual(currentWindow, window),
              print == Self.boxPrint(current, withText: true), startTargetUnchanged(capture) else { return nil }
        return StartTarget.Snapshot(element: element, window: window, print: print, windowFrame: nil)
    }

    private func resolveStartTarget(_ capture: PendingStart, target: StartTarget.Snapshot?) {
        guard pendingStart === capture, !capture.targetDone else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let action = capture.targetWait.result(found: target != nil, unchanged: startTargetUnchanged(capture), at: now)
        var accepted: StartTarget.Snapshot?
        let capped = now >= capture.beganUptime + StartTargetWait.cap
        switch action {
        case .wait: return
        case .adopt: accepted = target
        case .fallback:
            accepted = fallbackStartTarget(capture)
        case .keepForPaste: break
        }
        if capped { cappedTargets += 1 }
        if let target = accepted, startTargetUnchanged(capture) {
            startBox = StartBox(pid: capture.targetStamp.pid, element: target.element,
                app: NSRunningApplication(processIdentifier: capture.targetStamp.pid)?.localizedName ?? "that app",
                window: target.window, print: target.print)
            hud.refineCapture(textBox: target.print.frame, window: target.windowFrame)
        }
        capture.targetUncertain = startBox == nil
        capture.targetDone = true
        let elapsed = ProcessInfo.processInfo.systemUptime - capture.beganUptime
        if elapsed >= 0.3 { slowTargets += 1 }
        Log.note("start target: elapsed_ms=\(Log.ms(elapsed)) slow_count=\(slowTargets) capped_count=\(cappedTargets) capped=\(capped ? 1 : 0) accepted=\(startBox == nil ? 0 : 1)")
        if capture.targetUncertain { Log.note("start target: unverified or changed; the words go where the cursor is at the end unless a send is seen") }
        StartTrace.note(.targetResult, gesture: capture.id, value: startBox == nil ? 0 : capped ? 2 : 1)
        activateIfReady(capture)
    }

    private func confirmStart() {
        guard let capture = pendingStart else { return }
        capture.confirmed = true
        deliveries.confirm()
        activateIfReady(capture)
    }

    private func activateIfReady(_ capture: PendingStart) {
        guard pendingStart === capture, capture.confirmed, capture.targetDone else { return }
        capture.activate?()
    }

    private func activateStart(_ capture: PendingStart, session s: Transcriber.Session, module: (any SpeechModule)?) {
        guard pendingStart === capture, session === s, !capture.activated else { return }
        guard !capture.audio.overflowed else { failStart("Talk again. The start took too long."); return }
        startTargetUncertain = capture.targetUncertain
        names = Names(text: Config.loadNames()); Insert.keepNames = Set(names.spellings)
        if config.sounds { NSSound(named: "Pop")?.play() }
        // The engine is listening before the pre-roll arrives, so nothing waits in a queue.
        s.start(module: module, vocabulary: names.vocabulary)
        // Whisper writes each stretch at a pause while you talk, so only the last few seconds are left at the end.
        liveTyping = LiveTyping(hasStartBox: startBox != nil)
        // Words on the bar, nothing typed until the end (D-972), decided once per dictation.
        onBar = config.whileTalking == .bar || (config.mode == "rewrite" && s.drafter != nil); barWords = BarWords(); barText = ""
        // A dictation still finishing keeps its drafts as typed: the new one's words come after them.
        interruptedDrafting = finishingDrafting.map { ($0, $0.checksStopped, $0.draftsStopped) }
        finishingDrafting?.checksStopped = true; finishingDrafting?.draftsStopped = true
        drafting = nil
        if config.engine == "whisper", s.drafter != nil, onBar {
            // Words on the bar with the quick draft: the drafts show there as you talk and Whisper's checks take their
            // place. Nothing is typed, so nothing can stop partway; the whole checked text goes in once at the end.
            s.onDraft = { [weak self, weak s] i, t in DispatchQueue.main.async { if let s { self?.barDraft(i, t, from: s) } } }
            s.onCheck = { [weak self, weak s] r, t in DispatchQueue.main.async { if let s { self?.barCheck(r, t, from: s) } } }
            s.streamDrafts()
            s.stream(Chunker(pauseSeconds: talk.pauseSeconds))
        } else if config.engine == "whisper", s.drafter != nil, config.mode != "rewrite" {
            drafting = Drafting(owner: s, generation: delivery, startBox: startBox, keys: keys, since: capture.began,
                                uptime: capture.beganUptime, input: capture.input)
            if startBox == nil { drafting?.draftsStopped = true; drafting?.checksStopped = true; drafting?.stopWhy = .noBox }
            s.onDraft = { [weak self, weak s] i, t in DispatchQueue.main.async { if let self, let s { self.edits.enqueue { await self.draft(i, t, from: s) } } } }
            s.onCheck = { [weak self, weak s] r, t in DispatchQueue.main.async { if let self, let s { self.edits.enqueue { await self.check(r, t, from: s) } } } }
            s.streamDrafts()
            s.stream(Chunker(pauseSeconds: talk.pauseSeconds))
        } else if config.engine == "whisper" {
            // Off unless switched on: Whisper reads a hint word by word before it starts, and his 355-character names
            // list added about 3 s to every dictation (2.0 s to 5.2 s on the same clip, Oct 25). The names list still
            // fixes the words after Whisper writes them.
            s.hints = (config.screenHints ?? false) ? Hints.line(names: names.spellings, screen: screenWords()) : ""
            s.onPiece = { [weak self, weak s] piece in DispatchQueue.main.async { if let self, let s { self.edits.enqueue { await self.piece(piece, from: s) } } } }
            s.stream(Chunker(pauseSeconds: talk.pauseSeconds))
        } else if config.engine == "live" {
            // Instant (D-816): its words show in the bar as you talk; the box gets the text once, at the end, in
            // either choice (D-972). Words on the bar also bring the bar back when the level bar is off.
            s.onPartial = { [weak self, weak s] text in
                DispatchQueue.main.async {
                    guard let self, let s, self.session === s, !text.isEmpty else { return }
                    if self.onBar { self.showBarWords(self.names.apply(text)) } else { self.hud.caption(self.names.apply(text)) }
                }
            }
        }

        // Replay the first tap and gap before attaching the ongoing stream, in capture order.
        guard capture.audio.activate({ s.push($0) }) else { failStart("Talk again. The start took too long."); return }
        StartTrace.note(.firstSampleKept, gesture: capture.id, count: 0)
        capture.activated = true
        capture.activate = nil
        pendingStart = nil
        Log.note("recording from \(recorder.inputName)")
        if let released = capture.releasedUptime { end(at: released) }
    }

    /// Media actions need a confirmed physical hold or hands-free latch, regardless of slow setup callbacks.
    private func whenMediaConfirmed(session s: Transcriber.Session, press token: Int, played: SoundTap.Recording, waitForTarget: Bool = true,
                                    action: @escaping () -> Void) {
        guard session === s, press == token else { played.stop(); s.mediaSettled(); return }
        if keys.mediaAllowed, !waitForTarget || pendingStart == nil { action(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self, weak s] in
            guard let self, let s else { played.stop(); return }
            self.whenMediaConfirmed(session: s, press: token, played: played, waitForTarget: waitForTarget, action: action)
        }
    }

    private func startMedia(_ players: [Media.Player], session s: Transcriber.Session, pending: PendingMedia,
                            capture: PendingStart, press thisPress: Int) {
        if let takeover = browserTakeover, config.pauseMedia {
            // Re-pause any tab already resumed and adopt the others under a fresh token. Confirmation still
            // gates every action. A quick tap keeps the old hold for ordinary cleanup and starts no pause.
            let unused = SoundTap.Recording(continuous: true)
            whenMediaConfirmed(session: s, press: thisPress, played: unused, waitForTarget: false) { [weak self, s] in
                unused.stop()
                guard let self, self.session === s else { return }
                // A batch can learn additional touched tabs after the next press. Collect that terminal
                // journal before handing off so every old mark is adopted, including timed-out attempts.
                if let previous = self.browserPause, !previous.finished {
                    previous.onSettled = { [weak self, weak previous, weak s] in
                        guard let self, let previous, let s, self.session === s, self.press == thisPress else { return }
                        self.browserTakeover = (Set(takeover.candidates).union(previous.hold.releaseTabs).sorted(),
                            takeover.tabs.union(previous.hold.held), takeover.tokens)
                        self.startMedia(players, session: s, pending: pending, capture: capture, press: thisPress)
                    }
                    return
                }
                self.browserTakeover = nil
                // The earlier ask can confirm a pause after the press read its hold and end before this runs.
                // Read what it left once more, so a video it paused is taken over and never dropped.
                let left = self.browserPause?.hold ?? .none
                let heldTabs = takeover.tabs.union(left.held)
                let candidates = Set(takeover.candidates).union(left.releaseTabs).sorted()
                guard !heldTabs.isEmpty else {
                    // The earlier ask ended with nothing paused: nothing to take over, so this press asks fresh.
                    self.dropEmptyChromeAsk()
                    self.startMedia(players, session: s, pending: pending, capture: capture, press: thisPress)
                    return
                }
                self.pausedMedia = true
                self.mediaPauseMonitor.stop()
                let owner = self.mediaPause.generation
                self.browserInheritedTokens = takeover.tokens
                self.browserPause = Media.pauseBrowser(owner: owner, players: players, requestedAt: capture.beganUptime, candidates: candidates,
                    inheritedTokens: takeover.tokens, inheritedTabs: heldTabs,
                    stillPaused: { [weak self] in self?.mediaPause.owns(owner) == true },
                    needsPause: { [weak self, weak s] in self?.session === s && s != nil }) { [weak self, weak s] how, outcome in
                    guard let self, let s, self.mediaPause.owns(owner), self.session === s else { return }
                    self.chromeAnswer(outcome)
                    if let how { self.pausedHow = how } else { self.dropEmptyChromeAsk() }
                    if self.browserPause?.counts.isEmpty == false { _ = self.mediaPauseMonitor.start(players) }
                }
                if let operation = self.browserPause {
                    self.pausedHow = .chrome(token: operation.token, hold: operation.hold)
                }
            }
            s.mediaSettled() // The new pass cannot revise the prior opening-audio decision.
        } else if pausedMedia {
            Log.note("media: still paused from the last press")
        } else if config.pauseMedia {
            if players.contains(where: Media.isChrome) || (players.isEmpty && !NSRunningApplication.runningApplications(withBundleIdentifier: BrowserMedia.chromeBundleID).isEmpty) {
                startChromeMedia(players, session: s, pending: pending, capture: capture, press: thisPress)
                return
            }

            if players.isEmpty { Log.note("media: no app playing") }
            else {
                // Capture the app reference early; only a confirmed hold or hands-free latch can pause it.
                let pressedAt = startedAt
                let mine = pending
                // What the app plays from here until it goes quiet is kept, so its words can come off the start.
                let played = SoundTap.Recording(continuous: true)
                capture.mediaRecording = played
                SoundTap.loudness(of: players.map(\.object), for: 0.25, record: played) { [weak self] peak in
                    DispatchQueue.main.async { [weak self] in
                        StartTrace.note(.mediaEnd, gesture: capture.id, value: MediaGate.isPlaying(peak: peak) ? 1 : 0)
                        let wait = max(0, TalkKeyState.tapLength - Date().timeIntervalSince(pressedAt))
                        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                            guard let self else { played.stop(); return }
                            self.whenMediaConfirmed(session: s, press: thisPress, played: played) { [weak self] in
                                guard let self, let s = mine.session else { played.stop(); return }
                                // Let go (or pressed again) before Voice could decide: this dictation still gets a decision,
                                // so the video's words can't slip through. A press that short was all video if anything played.
                                guard self.press == thisPress, self.session === s, !self.pausedMedia else {
                                    played.stop()
                                    // D-1400: keep original audio and normal delivery. A cancelled tap stays cancelled.
                                    if MediaGate.isPlaying(peak: peak) { s.mediaUnchecked(reason: "pressEndedBeforeMediaDecision") }
                                    s.mediaSettled(); return
                                }
                                let playing = MediaGate.isPlaying(peak: peak)
                                let askChrome = MediaGate.askChromeWhenQuiet(peak: peak, chromePlaying: players.contains { Media.isChrome($0) })
                                Log.note("media: apps [\(players.map(\.name).joined(separator: ", "))], loudness \(peak.map { String(format: "%.4f", $0) } ?? "no tap"), paused \(playing)\(askChrome ? ", quiet, asking Chrome" : "")")
                                guard playing || askChrome else { played.stop(); s.mediaSettled(); return }  // nothing playing: every word kept
                                self.pausedMedia = true
                                // The last pause's watch would see this video still playing while Chrome answers and give
                                // the new pause up (Nov 2 2026). It starts again, for this pause, once the pause is made.
                                self.mediaPauseMonitor.stop()
                                let pauseToken = self.mediaPause.generation
                                // Until Chrome answers, a resume has nothing to put back, so it presses nothing.
                                self.pausedHow = .chrome(token: "", hold: .none)
                                self.browserInheritedTokens = []
                                self.browserPause = Media.pause(players, chromeOnly: !playing, owner: pauseToken,
                                    stillPaused: { [weak self] in self?.mediaPause.owns(pauseToken) == true },
                                    needsPause: { [weak self, weak s] in self?.session === s && s != nil }) { how, outcome in
                                    // A stopped/transferred result may reconcile marks, but cannot mutate a newer hold.
                                    guard self.mediaPause.owns(pauseToken), self.session === s else {
                                        played.stop(); s.mediaSettled(); return
                                    }
                                    StartTrace.note(.chromeAnswer, gesture: capture.id, value: how == nil ? 0 : 1)
                                    self.chromeAnswer(outcome)
                                    guard let how else {
                                        played.stop()
                                        if playing { s.mediaUnchecked(reason: "chromePauseFailed") }
                                        // Asked only because the listen was quiet, and Chrome had nothing playing: nothing was
                                        // paused, so nothing is held to resume later.
                                        else if self.mediaPause.owns(pauseToken) { self.pausedMedia = false; Log.note("media: Chrome had nothing playing, left alone") }
                                        s.mediaSettled(); return
                                    }
                                    self.pausedHow = how
                                    let pauseWatch = self.mediaPauseMonitor.start(players)
                                    let pausedAt = Date()
                                    // Listen until the app goes quiet. Its words can then come off the opening transcript
                                    // without deleting the user's microphone audio, including speech before the pause.
                                    played.waitForQuiet { quietAt in
                                        DispatchQueue.main.async {
                                            StartTrace.note(.quietResult, gesture: capture.id, value: played.truncated ? 0 : 1)
                                            guard self.mediaPause.owns(pauseToken) else { s.mediaSettled(); return }
                                            self.mediaPauseMonitor.didSettle(pauseWatch)
                                            // Every word you said is kept and the video's words come off the start (D-817),
                                            // by removing a measured copy of app sound before Whisper/Parakeet hear the
                                            // opening. Drafts and checks wait for that audio. Other engines retain
                                            // original mic audio instead of blanking the speaker's opening.
                                            let audio = played.mono16k()
                                            let canTakeOff = ["whisper", "parakeet"].contains(self.config.engine)
                                            if canTakeOff, !played.truncated, played.peak > 0, audio.count > 1600 {
                                                s.mediaEcho(audio, through: s.sampleAt(quietAt.addingTimeInterval(0.15)), unreferencedPrefix: mine.preRoll)
                                                s.mediaSettled()
                                                Log.note("media: kept the microphone opening; checking \(String(format: "%.1f", Double(audio.count) / 16000)) s of app sound, quiet \(Log.ms(quietAt.timeIntervalSince(pausedAt)))ms after the pause")
                                                return
                                            }
                                            if canTakeOff {
                                                // No usable reference is not permission to erase the user's opening words.
                                                s.mediaUnchecked(reason: "unusableVideoReference"); s.mediaSettled()
                                                return
                                            }
                                            s.mediaUnchecked(reason: "engineKeepsOpeningAudio")
                                            s.mediaSettled()
                                        }
                                    }
                                }
                                if let operation = self.browserPause {
                                    // Store the token before any answer. Resume can recover unacknowledged marks.
                                    self.pausedHow = .chrome(token: operation.token, hold: .none)
                                }
                            }
                        }
                    }
                }
            }
        }
        if players.isEmpty || !config.pauseMedia || pausedMedia { s.mediaSettled() }
    }

    /// Chrome and the short reference listen begin independently. The physical gesture still gates the
    /// pause, but neither the sound result nor the Accessibility target can hold up the browser request.
    /// Two separate decisions come out (Nov 13 2026). The opening audio: when the listen heard nothing it is
    /// settled at once, so the first live words never wait on Chrome; when sound was heard it waits for
    /// Chrome's answer as before. The hold: Chrome's answer alone decides it, and an ask that paused nothing
    /// leaves none. A quiet listen also cuts the ask to about 2.5 seconds with no retry (D-1446 still asks).
    private func startChromeMedia(_ players: [Media.Player], session s: Transcriber.Session, pending: PendingMedia,
                                  capture: PendingStart, press thisPress: Int) {
        let played = SoundTap.Recording(continuous: true)
        capture.mediaRecording = played
        var heard = false, peak: Float?, answered = false
        var answer: Media.Paused?
        var pauseToken: Int?
        var settled = false
        var operation: BrowserPauseOperation?
        // The listen was quiet and the opening went ahead, yet Chrome did pause a video. Its sound may be in
        // the opening, so that audio is not used to learn the voice. The pause is watched like any other.
        let quietHold: (Transcriber.Session) -> Void = { [weak self] s in
            guard let self else { return }
            s.mediaUnchecked(reason: "pausedAfterQuietListen")
            self.mediaPauseMonitor.didSettle(self.mediaPauseMonitor.start(players))
        }
        let settle: () -> Void = { [weak self, weak s] in
            guard heard, !settled else { return }
            let waits = MediaPauseBudget.openingWaitsForChrome(heardSound: MediaGate.isPlaying(peak: peak))
            guard answered || !waits else { return }
            settled = true
            // Heard nothing: every word is kept and nothing waits. Chrome carries on only to pause.
            guard waits else {
                played.stop()
                if answer != nil, let self, let s, let pauseToken, self.mediaPause.owns(pauseToken), self.session === s { quietHold(s) }
                s?.mediaSettled(); return
            }
            guard let self, let s, self.session === s else { played.stop(); s?.mediaSettled(); return }
            guard answer != nil, let pauseToken, self.mediaPause.owns(pauseToken) else {
                played.stop()
                // Sound was heard and Chrome paused nothing: the opening keeps its original audio.
                if answer == nil { s.mediaUnchecked(reason: "chromePauseFailed") }
                s.mediaSettled(); return
            }
            let watch = self.mediaPauseMonitor.start(players)
            played.waitForQuiet { quietAt in
                DispatchQueue.main.async {
                    guard self.mediaPause.owns(pauseToken), self.session === s else { s.mediaSettled(); return }
                    self.mediaPauseMonitor.didSettle(watch)
                    // Target discovery may still be buffering the mic. Its sample clock is not established
                    // until activation, so keep the original opening instead of guessing an echo offset.
                    guard capture.activated else {
                        s.mediaUnchecked(reason: "pauseBeforeCaptureActivation"); s.mediaSettled(); return
                    }
                    let audio = played.mono16k()
                    let canTakeOff = ["whisper", "parakeet"].contains(self.config.engine)
                    if canTakeOff, !played.truncated, played.peak > 0, audio.count > 1600 {
                        s.mediaEcho(audio, through: s.sampleAt(quietAt.addingTimeInterval(0.15)), unreferencedPrefix: pending.preRoll)
                    } else { s.mediaUnchecked(reason: canTakeOff ? "unusableVideoReference" : "engineKeepsOpeningAudio") }
                    s.mediaSettled()
                }
            }
        }
        SoundTap.loudness(of: players.map(\.object), for: 0.25, record: played) { value in
            DispatchQueue.main.async {
                peak = value; heard = true
                StartTrace.note(.mediaEnd, gesture: capture.id, value: MediaGate.isPlaying(peak: value) ? 1 : 0)
                // The ask may already be out. A quiet listen shortens it and drops its retry.
                operation?.limit(to: MediaPauseBudget.after(heardSound: MediaGate.isPlaying(peak: value)))
                settle()
            }
        }
        whenMediaConfirmed(session: s, press: thisPress, played: played, waitForTarget: false) { [weak self, weak s] in
            guard let self, let s, self.session === s, self.press == thisPress else { played.stop(); return }
            self.pausedMedia = true
            let owner = self.mediaPause.generation; pauseToken = owner
            self.mediaPauseMonitor.stop(); self.browserInheritedTokens = []
            self.pausedHow = .chrome(token: "", hold: .none)
            let budget = MediaPauseBudget.after(heardSound: heard ? MediaGate.isPlaying(peak: peak) : nil)
            self.browserPause = Media.pauseBrowser(owner: owner, players: players, requestedAt: capture.beganUptime, budget: budget,
                stillPaused: { [weak self] in self?.mediaPause.owns(owner) == true },
                needsPause: { [weak self, weak s] in self?.session === s && s != nil }) { how, result in
                guard self.mediaPause.owns(owner), self.session === s else { played.stop(); s.mediaSettled(); return }
                StartTrace.note(.chromeAnswer, gesture: capture.id, value: how == nil ? 0 : 1)
                self.chromeAnswer(result)
                answer = how; answered = true
                if let how {
                    self.pausedHow = how
                    if settled { quietHold(s) }
                }
                settle()
                // Nothing paused: no hold, so the next press starts fresh and nothing is played later.
                if how == nil { self.dropEmptyChromeAsk() }
            }
            operation = self.browserPause
            if let operation = self.browserPause { self.pausedHow = .chrome(token: operation.token, hold: .none) }
        }
    }

    /// A Chrome ask that paused nothing leaves no hold (Nov 13 2026): the next press is a fresh start, never a
    /// takeover. Tabs that never answered are kept for one look when the talking ends, then forgotten.
    private func dropEmptyChromeAsk() {
        if let operation = browserPause { mediaLooseEnds.add(token: operation.token, tabs: operation.hold.unanswered) }
        else if case .chrome(let token, let hold) = pausedHow { mediaLooseEnds.add(token: token, tabs: hold.unanswered) }
        browserPause = nil
        browserInheritedTokens = []
        pausedHow = .chrome(token: "", hold: .none)
        pausedMedia = false
    }

    /// The one look at tabs that never answered. If a pause landed late in one of them, the page plays back
    /// only the video that ask marked. Whatever Chrome says, or if it says nothing, they are then forgotten.
    private func tidyMediaLooseEnds() {
        guard session == nil, pendingStart == nil, writing == 0, let loose = mediaLooseEnds.take() else { return }
        let began = ProcessInfo.processInfo.systemUptime
        Media.resume(.chrome(token: loose.token, hold: MediaHold(held: [], unanswered: loose.tabs)),
                     play: config.resumeMedia ?? true, inheriting: loose.inheriting, allowed: { [weak self] in
            guard let self else { return false }
            return self.session == nil && self.pendingStart == nil && self.writing == 0
        }, done: { [weak self] result in
            Log.note("media browser: release held=0 played=\(result.resumed.count) cleared=\(result.cleared.count) dropped=\(result.unresolved.count) cancelled=\(result.cancelled) elapsed_ms=\(Log.ms(ProcessInfo.processInfo.systemUptime - began))")
            // A press cut the look short: the tabs it never reached keep their one look for later.
            if result.cancelled { self?.mediaLooseEnds.restore(loose, unreached: result.waiting) }
        })
    }

    private func failStart(_ message: String) {
        StartTrace.note(.cancelled, gesture: keys.gestureID, capture: keys.captureID, value: 3)
        keys.discard()
        cancel(reason: .startFailure)
        hud.flash(message)
    }

    /// Fn was a shortcut, not talking: drop the audio, put the music back, no words written.
    private func cancel(reason: TalkKeyState.CancelReason = .otherKey) {
        defer { replyIfQuitDone() }
        let pending = pendingStart
        pendingStart = nil
        pending?.audio.discard(); pending?.mediaRecording?.stop(); pending?.activate = nil
        let s = session
        guard s != nil || pending != nil else { return }
        escapePresses = nil
        // Drafts already typed: finish and keep this dictation (no more edits to the box) rather than drop it with
        // words already on screen and nothing in history.
        if let d = drafting, let s, d.owner === s, d.typedAny { d.checksStopped = true; d.draftsStopped = true; end(); return }
        wasHandsFree = false
        session = nil
        browserPause?.stop(cancelled: true)
        recorder.end()
        s?.cancel()
        liveWordsDictation?.end(); liveWordsDictation = nil
        let ignoredTap = deliveries.cancel(disposableTap: pending?.confirmed == false || reason != .otherKey)
        if ignoredTap, let (d, checks, drafts) = interruptedDrafting, finishingDrafting === d {
            d.checksStopped = checks; d.draftsStopped = drafts
        }
        interruptedDrafting = nil
        hud.hide()
        DispatchQueue.main.async { [weak self] in self?.remicIfDefaultMoved(reason: "input moved during a cancelled press") }
        resumeMedia()
        if reason == .startFailure { Log.note("cancelled: start failed") }
        else if ignoredTap, writing > 0 { Log.note("hold key: tap after stop ignored; finishing dictation keeps its insertion") }
        else { Log.note(reason == .tapTimeout ? "cancelled: quick tap" : "cancelled: another key while holding") }
    }

    /// Escape twice while you talk: the dictation is thrown away, nothing goes into history or onto the clipboard, and
    /// the words Voice already typed come back out if the box still ends with them. The next press starts fresh.
    /// Armed while a dictation runs or its words are on their way, and renewed every half second. While the words are on
    /// their way it covers the whole ending, which can keep this thread busy typing for seconds. Meeting notes, the
    /// switch off, or nothing happening: Enter is ordinary.
    private func refreshEnterArm() {
        guard config.enterSends ?? true, meeting == nil, testFile == nil, session != nil || pendingStart != nil || writing > 0 else {
            enterTap.disarm(); return
        }
        enterTap.arm(for: writing > 0 ? EnterSend.endingArmLength : EnterSend.armLength)
    }

    /// A plain Enter was held (D-1008). In a text box while you talk: the dictation stops and Enter goes out once its
    /// words are in. While the words are still on their way (you stopped with Fn): Enter waits for them. Anywhere
    /// else (a page, a control, Voice's own window): it goes straight on.
    private func enterHeld(_ id: Int, at eventAt: TimeInterval) {
        guard enterTap.waitingID() == id, enterWait?.id != id else { return }
        let textBox = !Insert.ownWindowInFront && Insert.focus().kind != .notText
        guard config.enterSends ?? true, meeting == nil, textBox else {
            enterTap.release(id, why: textBox ? "not dictating" : "not a text box"); return
        }
        if session != nil || pendingStart != nil {
            let seconds = Date().timeIntervalSince(startedAt)
            let long = LongTalk.isLong(seconds: seconds)
            enterWait = (id, delivery, Insert.returnField())
            if long { enterTap.waitLonger(id) }
            Log.note("enter: stops the dictation, sends when the words are in\(long ? " (long talk, waits up to a minute)" : "")")
            keys.stopFromEnter()
            end(at: eventAt)
            hud.writing(long ? LongTalk.sendingNote(seconds: seconds) : EnterSend.waitingNote)
        } else if writing > 0 {
            let long = lastEndingLong.long
            enterWait = (id, lastEndingGen, Insert.returnField())
            if long { enterTap.waitLonger(id) }
            Log.note("enter: waits for the words on their way\(long ? " (long talk, waits up to a minute)" : "")")
            hud.writing(long ? LongTalk.sendingNote(seconds: lastEndingLong.seconds) : EnterSend.waitingNote)
        } else {
            // The ending may have just finished: the same moment for the app to take the words in.
            enterTap.release(id, why: "nothing on its way")
        }
    }

    /// The dictation's ending is done: the held Enter goes, after a moment for the app when the words went in.
    private func finishEnter(gen: Int, wordsIn: Bool, checked: String) -> DispatchTime? {
        // Claim a hardware press even if its main-thread callback is queued behind this ending.
        let lastWriter = writing == 1 && session == nil && pendingStart == nil
        let pending = enterTap.waitingID(disarming: lastWriter)
        if enterWait == nil, lastWriter, gen == lastEndingGen, let pending {
            enterWait = (pending, gen, Insert.returnField())
        }
        guard let w = enterWait, w.gen == gen, w.id == pending else { return nil }
        guard wordsIn, w.sameField(), let unchanged = Insert.verifiedReturnTarget(checked) else {
            enterTap.drop(w.id, why: "not every word could be confirmed")
            return nil
        }
        // Confirmed just before a deadline: keep the same press through the settle and edit boundary.
        enterTap.waitLonger(w.id)
        enterTap.release(w.id, after: EnterSend.settle, why: "words in") { [weak self] in
            self?.delivery == gen && unchanged()
        }
        return .now() + EnterSend.settle
    }

    /// A held Enter was dropped. Part of the dictation may already be in the box.
    private func enterDropped(_ id: Int, why: String) {
        Log.note("enter: not sent (\(why))")
        // Dropped for a new press: that press has the bar now.
        guard let w = enterWait, w.id == id else { return }
        enterWait = nil
        if session == nil { hud.flash(LongTalk.notSent, for: 4) }
    }

    /// A held Enter went out. Take back must not guess after it. Sent early (a second Enter): the words still
    /// go where the ending puts them, and the bar drops its note.
    private var enterRevision = 0
    private func enterSent(_ id: Int, why: String) {
        Log.note("enter: sent (\(why))")
        guard let w = enterWait, w.id == id else { return }
        enterWait = nil
        guard w.gen == delivery else { return }
        enterRevision += 1
        Insert.typedSince = true
        Insert.forgetLast()
        userTypedInStartBox(sent: true)
        if writing > 0 { hud.writing("") }
    }

    private func settleEarlyEnterNotice(gen: Int, revision: Int, hasWords: Bool, cancelled: Bool) {
        // Both a send and a new press can revoke insertion. Only the new press takes over the bar.
        let ownsBar = session == nil && pendingStart == nil && delivery == gen
        guard !pasteNotice,
              WordsLand.settlesEarlyEnter(ownsBar: ownsBar, enterSent: enterRevision != revision, cancelled: cancelled) else { return }
        if hasWords { keepForPaste(DictationEnding.changedNote) }
        else { hud.hide() }
    }

    private func discard() {
        defer { replyIfQuitDone() }
        if let capture = pendingStart {
            pendingStart = nil; capture.audio.discard(); capture.mediaRecording?.stop(); capture.activate = nil
            keys.discard(); recorder.end(); session?.cancel(); session = nil; browserPause?.stop(cancelled: true)
            liveWordsDictation?.end(); liveWordsDictation = nil; escapePresses = nil
            _ = deliveries.cancel(disposableTap: true)
            hud.flash("Thrown away. Talk again when you're ready.", for: 2.5)
            resumeMedia()
            return
        }
        guard let s = session else { escapePresses = nil; return }
        escapePresses = nil
        keys.discard()
        wasHandsFree = false
        session = nil
        browserPause?.stop(cancelled: true)
        recorder.end()
        s.cancel()
        liveWordsDictation?.end(); liveWordsDictation = nil
        _ = deliveries.cancel()
        interruptedDrafting = nil
        let discardedDraft = drafting
        drafting = nil
        edits.enqueue {
            var left = false
            if let d = discardedDraft, d.owner === s {
                d.checksStopped = true; d.draftsStopped = true
                if d.typedAny || d.deliveryUncertain { left = !(await self.removeDrafts(d)) }
            }
            if self.session == nil {
                self.hud.flash(left ? "Thrown away. Some words were already typed and stay in the box."
                                    : "Thrown away. Talk again when you're ready.", for: 2.5)
            }
            Log.note("cancelled: Escape, \(left ? "typed words left in the box" : "nothing left in the box")")
        }
        resumeMedia()
    }

    /// An Escape key-down while you talk (D-987). It was a hot key that took every press from the app in front, so
    /// leaving a full-screen video or closing a pop-up threw the recording away. Now each press goes to your app as
    /// normal and the recording goes on; a second press within half a second throws it away. Returns false when
    /// nothing is recording, so the key is ordinary.
    private func escapePressed(at time: Double, repeated: Bool) -> Bool {
        dismissPasteNotice()
        if waitingText != nil {
            if !repeated, hud.escapeOverWaitingPrompt() { return true }
            if waitingEscapePresses.press(at: time, repeated: repeated) { cancelWaiting() }
            return true
        }
        guard session != nil || pendingStart != nil, var presses = escapePresses else { return false }
        let twice = presses.press(at: time, repeated: repeated)
        escapePresses = presses
        if twice { DispatchQueue.main.async { [weak self] in self?.discard() } }
        else if !repeated { Log.note("escape: one press, passed to the app, still recording") }
        return true
    }

    /// Deletes everything this dictation typed, only while the box still ends with it at the cursor and you press
    /// nothing after Escape.
    private func removeDrafts(_ d: Drafting) async -> Bool {
        // The queued draft has now finished bookkeeping, including any cancelled partial post.
        if d.deliveryUncertain {
            // A browser or Electron box can show its new text a moment after the keys were posted. Give the exact
            // match a few short tries (about 200 ms in all) before keeping the words, and stop if a newer press begins.
            let gen = delivery
            reconcileLateDraft(d)
            var tries = 0
            while d.lateDraft != nil, tries < 4, delivery == gen, session == nil {
                try? await Task.sleep(for: .milliseconds(50))
                reconcileLateDraft(d); tries += 1
            }
            guard d.lateDraft == nil else { return false }
        }
        let typed = d.runs.map(\.text).joined()
        guard !typed.isEmpty else { return !d.deliveryUncertain }
        guard let b = d.box, NSWorkspace.shared.frontmostApplication?.processIdentifier == b.pid,
              let expected = d.startBox?.print.text else { return false }
        if let start = d.startBox, !isAt(start) { return false }
        let after = Date().addingTimeInterval(0.05)
        let gen = delivery
        let quiet: () async -> Bool = {
            guard self.delivery == gen, self.session == nil else { return false }
            if Date() < after { return true }
            let quiet = await AppDelegate.userQuietSinceAsync(after)
            return quiet && self.delivery == gen && self.session == nil
        }
        guard await Insert.replaceDraft(typed, with: "", expectedBox: expected, in: b.element, while: quiet) else { return false }
        rememberOwnTyping(in: d.startBox)
        Insert.forgetLast()
        return true
    }

    /// Pieces of the current dictation written so far, how many of them are already typed into the box, and the text
    /// shown in the bar.
    /// How you talk, learned from your dictations: numbers only, in talk.json beside your settings.
    private static let talkURL = Config.dir.appendingPathComponent("talk.json")
    private var talk = TalkProfile.load(AppDelegate.talkURL)
    private final class LiveTyping {
        var pieces = 0, typed = 0
        var shown = "", leftover = "", text = ""
        var stopped = false
        var stop: TalkingWords.Stop?
        var focusLock: LiveFocusLock
        init(hasStartBox: Bool = false) { focusLock = LiveFocusLock(hasStartBox: hasStartBox) }
    }
    private var liveTyping = LiveTyping()
    /// Learns names you fix by hand after a dictation.
    private let fixWatch = FixWatch()
    /// This dictation shows its words on the bar and types nothing until the end (D-972), and what the bar shows.
    private var onBar = false
    private var barWords = BarWords()
    private var barText = ""

    /// Words on the bar while you talk (D-972): the newest that fit, bringing the bar back even when the level bar is
    /// off, since the words have nowhere else to show.
    private func showBarWords(_ text: String) {
        guard !text.isEmpty else { return }
        barText = text
        if config.levelLook == "off" { hud.style = "pen"; hud.micName = recorder.inputName }
        hud.listeningCaption(text)
    }

    /// A draft or a check, words on the bar: shown, never typed.
    private func barDraft(_ i: Int, _ text: String, from s: Transcriber.Session) {
        guard session === s else { return }
        barWords.draft(i, clean(text)); showBarWords(barWords.text)
    }
    private func barCheck(_ range: Range<Int>, _ text: String, from s: Transcriber.Session) {
        guard session === s else { return }
        barWords.check(range, clean(text)); showBarWords(barWords.text)
    }

    private var talkKeyName: String { keys.ownerName ?? keys.keys.first?.name ?? "the key" }

    private func lockPieceFocus(_ live: LiveTyping) {
        guard live.stop != .leftBox else { return }
        live.focusLock.leave()
        live.stopped = true; live.stop = .leftBox
        if session != nil { hud.stoppedTyping(TalkingWords.stoppedLine(live.stop, words: TalkingWords.words(live.shown))) }
        Log.note("live: you moved away from the box, live typing stopped")
    }

    private func livePieceAtStart(_ live: LiveTyping, _ start: StartBox) -> Bool {
        guard !live.stopped else { return false }
        if live.focusLock.allowsTyping(sameFocus: isFocusedOnStartBox(start)) { return true }
        lockPieceFocus(live)
        return false
    }

    /// A stretch Whisper finished while you are still talking. Typed into the box now, holding the key or
    /// hands-free (in order, only into a text box, never in rewrite mode, which needs the whole dictation), or shown
    /// on the bar when the words go in at the end (D-972).
    private func piece(_ text: String, from s: Transcriber.Session) async {
        guard session === s else { return }
        let live = liveTyping
        live.pieces += 1
        live.shown += (live.shown.isEmpty ? "" : " ") + text
        guard !onBar else { showBarWords(clean(live.shown)); return }
        guard let b = startBox else {
            live.stopped = true; live.stop = .noBox
            hud.stoppedTyping(TalkingWords.stoppedLine(live.stop, words: TalkingWords.words(live.shown)))
            return
        }
        guard !startTargetUncertain else { showBarWords(clean(live.shown)); return }
        // Typed as you talk, holding the key or hands-free, but only into a text box (D-763). Holding the key needs a
        // box Accessibility names as text; hands-free also takes a box it can't name (Electron apps), as at release.
        let focus = config.mode == "rewrite" ? (kind: FocusKind.notText, role: "") : Insert.focus()
        // Moved away from the box you started in: live typing stops; the whole dictation goes where you are at the end.
        if livePieceAtStart(live, b), !isAt(b) { lockPieceFocus(live) }
        // A long talk (D-1023): nothing more is typed as you talk; the rest goes in with one paste at the end.
        if !live.stopped, LongTalk.isLong(seconds: Date().timeIntervalSince(startedAt)) {
            live.stopped = true; live.stop = .longTalk
            Log.note("long talk: \(Log.int(LongTalk.after))s in, live typing stopped, the rest goes in when you stop")
        }
        let canType = keys.handsFree ? focus.kind != .notText : focus.kind == .text
        if canType, !live.stopped, live.typed == live.pieces - 1, waitingText == nil {
            let out = config.mode == "noUms" ? Fillers.strip(names.apply(text)) : names.apply(text)
            // Only "um"s: nothing to type, the piece is done.
            if out.trimmingCharacters(in: .whitespaces).isEmpty { live.typed += 1; return }
            let typed = await Insert.text(out, joining: delivery, while: {
                !s.isCancelled && self.liveTyping === live && !b.sent && self.livePieceAtStart(live, b)
            })
            if self.liveTyping === live { _ = livePieceAtStart(live, b) }
            if let e = Insert.lastEdit, CFEqual(e.element, b.element) { live.text += e.replacement }
            rememberOwnTyping(in: b)
            if typed {
                live.typed += 1; Log.note("live: piece \(live.pieces) typed, \(keys.handsFree ? "hands-free" : "holding the key")")
                // The count moves as words go in, so a long dictation shows it is still going (D-972).
                if session === s, !live.stopped { hud.caption(TalkingWords.typingLine(words: TalkingWords.words(live.shown), handsFree: keys.handsFree, key: talkKeyName)) }
                return
            } else if Insert.typedSome {
                // Part of it went in before the box changed: keep exactly what didn't, for the end, never retype the rest.
                let typed = Insert.typedCount - (Insert.typedPadding)
                let ns = out as NSString
                live.leftover = typed < ns.length ? ns.substring(from: max(0, typed)) : ""
                live.typed += 1; live.stopped = true; Log.note("live: piece \(live.pieces) typed in part, live typing stopped")
            } else { live.stopped = true; Log.note("live: piece \(live.pieces) not typed, the rest goes in at the end") }
        }
        // Stopped: the bar says so, keeps counting and says the rest goes in at the end (D-972). Never typed (not in a
        // text box): the words show on the bar, as before.
        guard session === s else { return }
        if live.stopped { hud.stoppedTyping(TalkingWords.stoppedLine(live.stop, words: TalkingWords.words(live.shown))) }
        else { hud.caption(live.shown) }
    }

    /// Name-like words near the cursor: the box you're in and the window's title. Read once, kept nowhere.
    private func screenWords() -> [String] {
        guard let (el, pid) = Insert.focusedElement() else { return [] }
        var text = Insert.value(el) ?? ""
        var w: CFTypeRef?, t: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as CFString, &w) == .success, let w,
           AXUIElementCopyAttributeValue(w as! AXUIElement, kAXTitleAttribute as CFString, &t) == .success, let title = t as? String {
            text = title + "\n" + text
        }
        return Hints.fromScreen(text)
    }

    /// A name fixed the same way twice: it goes into the word list, where you can read it and delete the line.
    private func learn(_ f: Corrections.Fix) {
        var list = Config.loadNames()
        if !list.isEmpty, !list.hasSuffix("\n") { list += "\n" }
        list += "\(f.heard) = \(f.fixed)\n"
        try? list.write(to: Config.namesURL, atomically: true, encoding: .utf8)
        if session == nil { hud.flash("Learned: \(f.fixed)", ok: true, for: 2.5) }
        Log.note("learned a word from your fixes")
    }

    /// The second tap: the bar shows straight away and says hands-free, so you can see it's still listening with no
    /// key held. It stays until you tap again.
    private func handsFreeOn() {
        guard session != nil || pendingStart != nil else { return }
        deliveries.confirm()
        interruptedDrafting = nil
        // The first down already showed this bar. Preserve its meter, timer and first-tap capture.
        hud.caption("Hands-free · tap \(talkKeyName) to stop")
        wasHandsFree = true
        guard pendingStart == nil else { return }
        if let d = drafting, d.draftsStopped { hud.stoppedTyping(TalkingWords.stoppedLine(d.stopWhy, words: d.heard)) }
        else if liveTyping.stopped { hud.stoppedTyping(TalkingWords.stoppedLine(liveTyping.stop, words: TalkingWords.words(liveTyping.shown))) }
        else if onBar, !barText.isEmpty { hud.caption(barText) }
    }
    private var wasHandsFree = false

    // MARK: Fast draft, Whisper checks (D-764)

    /// One dictation's drafts: what they typed, in order, so a check replaces exactly that and nothing else. Kept per
    /// dictation, so a dictation still finishing never touches the drafts of a newer one.
    final class Drafting {
        struct Run { var drafts: Range<Int>; var text: String; var checked: Bool }
        let owner: Transcriber.Session
        let generation: Int
        let startedAt: Date
        let startedUptime: Double
        let input: DraftInput
        var hardwareSample: DraftSafety.HardwareSample?
        var quietUptime: Double
        var quietAt: Date
        var focusLock: LiveFocusLock
        var leftStartBox: Bool { focusLock == .leftBox }
        var clickPaused = false
        var clickRecovery = 0
        var pendingDrafts: [(index: Int, text: String)] = []
        var reportedFailures: Set<DraftSafety.Failure> = []
        var runs: [Run] = []
        var nextDraft = 0
        var box: (pid: pid_t, element: AXUIElement)?
        var draftsStopped = false, checksStopped = false
        var handsFree = false
        /// Words heard in drafts so far, typed or not, and why drafts stopped: for the bar (D-972).
        var heard = 0
        var stopWhy: TalkingWords.Stop?
        var deliveryUncertain = false
        /// One failed insertion stops drafts. Keep its own text and position apart from confirmed runs.
        var lateDraft: (drafts: Range<Int>, insertion: DictationEnding.LateDraft)?
        /// Drafts stopped for a long talk (D-1023), and how many of Whisper's pieces the box holds checked, from the
        /// start: the long ending pastes the pieces after them.
        var longStopped = false
        var piecesIn = 0
        var firstLag: Double?
        var checks = 0, changed = 0, words = 0
        let startBox: StartBox?
        @MainActor init(owner: Transcriber.Session, generation: Int, startBox: StartBox?, keys: HoldKey, since: Date = Date(),
                        uptime: Double? = nil, input: DraftInput? = nil) {
            self.owner = owner; self.generation = generation; self.startBox = startBox
            focusLock = LiveFocusLock(hasStartBox: startBox != nil)
            startedAt = since
            startedUptime = uptime ?? (ProcessInfo.processInfo.systemUptime - Date().timeIntervalSince(since))
            quietUptime = startedUptime; quietAt = since
            self.input = input ?? keys.trackDraft(since: startedUptime)
        }
        /// Anything actually typed (empty drafts leave nothing in the box).
        var typedAny: Bool { runs.contains { !$0.text.isEmpty } }
    }
    private let edits = SerialEdits()
    private var drafting: Drafting?

    private func clean(_ t: String) -> String {
        let n = names.apply(t)
        return config.mode == "noUms" ? Fillers.strip(n) : n
    }

    /// Stop or pause live typing. A click pause can resume after a fresh box and caret proof.
    private func stopDrafts(_ d: Drafting) {
        d.draftsStopped = true
        // Late callbacks from an older dictation must never replace a newer one's bar.
        guard session === d.owner else { return }
        hud.stoppedTyping(TalkingWords.stoppedLine(d.stopWhy, words: d.heard))
    }

    private func lockDraftFocus(_ d: Drafting) {
        d.focusLock.leave()
        if d.stopWhy != .leftBox { Log.note("draft: you moved away from the box, live typing stopped") }
        d.clickPaused = false; d.checksStopped = true; d.stopWhy = .leftBox
        d.pendingDrafts.removeAll()
        stopDrafts(d)
    }

    private func draftAtStart(_ d: Drafting) -> Bool {
        guard !d.leftStartBox, let start = d.startBox else { return false }
        if d.focusLock.allowsTyping(sameFocus: isFocusedOnStartBox(start)) { return true }
        lockDraftFocus(d)
        return false
    }

    @discardableResult
    private func draftBlocked(_ d: Drafting, _ reason: DraftSafety.Failure, during path: String) -> Bool {
        if !d.leftStartBox, reason == .hardwareClick {
            d.clickPaused = true; d.checksStopped = true; d.stopWhy = .clicked
        } else if !d.leftStartBox, reason == .hardwareKey {
            d.clickPaused = false; d.stopWhy = .typed
        }
        // The first reason is the one the bar gives.
        if d.stopWhy == nil { d.stopWhy = TalkingWords.Stop(reason) }
        if d.reportedFailures.insert(reason).inserted {
            // The kind of input that stopped live words, never which key (Nov 13 2026). The old line compared
            // the newest key press with the talk key, so a Shift tap earlier in the dictation read as the
            // talk key itself, 0.001 ms away.
            var detail = ""
            if reason == .hardwareKey {
                let input = d.input.snapshot()
                detail = "; category=\((input.kind ?? .otherKey).rawValue)"
                if let at = input.typingAt, let sample = d.hardwareSample { detail += ", \(Log.ms(sample.now - at))ms before this check" }
            } else if reason == .hardwareClick { detail = "; category=click" }
            Log.note("draft blocked: \(reason.rawValue) (\(path))\(detail)")
        }
        return false
    }

    /// Sample hardware throughout typing, when queued NSEvent callbacks may not have run yet.
    private func draftQuiet(_ d: Drafting, during path: String, completingDraft: Bool = false) async -> Bool {
        guard !d.owner.isCancelled, d.startBox?.sent != true, delivery == d.generation,
              session === d.owner || (session == nil && finishingDrafting?.owner === d.owner) else { return false }
        let sample = await DraftSafety.resolveHardwareAsync(since: d.quietUptime, sample: {
            // Read counters before taking the listener snapshot, giving that thread time to identify the key.
            let now = ProcessInfo.processInfo.systemUptime
            let keyAgo = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
            let leftAgo = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .leftMouseDown)
            let rightAgo = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .rightMouseDown)
            let input = d.input.snapshot()
            let clicks = OwnWindowClicks.shared.snapshot()
            return DraftSafety.HardwareSample(now: now, keyDownAgo: keyAgo, leftClickAgo: leftAgo,
                rightClickAgo: rightAgo, talkKeyDownTimes: input.talkTimes + EnterSendTap.shared.heldTimes(since: d.startedUptime),
                typingKeyDownAt: input.typingAt, ownLeftClickTimes: clicks.left, ownRightClickTimes: clicks.right, userClickAt: clicks.userClickAt)
        })
        // The listener wait yields, so cancellation, a send or a newer press must be checked again.
        guard !d.owner.isCancelled, d.startBox?.sent != true, delivery == d.generation,
              session === d.owner || (session == nil && finishingDrafting?.owner === d.owner) else { return false }
        d.hardwareSample = sample
        if sample.typingKeyDownAt.map({ $0 >= d.startedUptime }) == true {
            return draftBlocked(d, .hardwareKey, during: path)
        }
        let failure = sample.failure(since: d.quietUptime)
        // Finish an insertion already in flight after a click only while its original unsent box still has focus.
        // Future drafts still pause and require the ordinary exact-value/caret recovery. Keys never get this path.
        if completingDraft, Insert.typedSome || Insert.unconfirmed, failure == .hardwareClick || (failure == nil && d.clickPaused),
           let start = d.startBox, !start.userEdited, focusedStart(start) != nil,
           Insert.canCompleteDraftAfterClick(in: start.element) {
            _ = draftBlocked(d, .hardwareClick, during: path)
            return true
        }
        if let failure { return draftBlocked(d, failure, during: path) }
        if userActedAt >= d.quietAt { return draftBlocked(d, .userActed, during: path) }
        return true
    }

    /// Still Voice's own typing at the end of the same box: no key or click from you since this dictation began
    /// (read from the keyboard and mouse hardware, so it holds even while Voice is busy typing), same app, same box.
    private func liveDraftQuiet(_ d: Drafting, during path: String, completingDraft: Bool = false) async -> Bool {
        guard draftAtStart(d) else { return false }
        let quiet = await draftQuiet(d, during: path, completingDraft: completingDraft)
        return draftAtStart(d) && quiet
    }

    private func draftSafe(_ d: Drafting, during path: String) async -> Bool {
        guard let start = d.startBox, await liveDraftQuiet(d, during: path) else { return false }
        guard isAt(start) else { return draftBlocked(d, .boxCheck, during: path) }
        return true
    }

    /// No key or click from the hardware since `t` (Voice's own typing is posted, not hardware, so it doesn't count).
    /// `keys`: count hardware key presses too. Off when the talk key is an ordinary key (its own repeats would count).
    nonisolated static func userQuietSince(_ t: Date, keys: Bool = true) -> Bool {
        let since = Date().timeIntervalSince(t)
        let start = ProcessInfo.processInfo.systemUptime - since
        let clicks = OwnWindowClicks.shared.snapshot()
        if clicks.userClickAt.map({ $0 >= start }) == true { return false }
        let kinds: [CGEventType] = keys ? [.keyDown, .leftMouseDown, .rightMouseDown] : [.leftMouseDown, .rightMouseDown]
        for e in kinds {
            var ago = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: e)
            guard ago < since else { continue }
            if e != .keyDown {
                let times = e == .leftMouseDown ? clicks.left : clicks.right
                guard OwnWindowClicks.matches(ProcessInfo.processInfo.systemUptime - ago, times: times) else { return false }
                continue
            }
            // An Enter Voice held back (D-1008) is still the keyboard's newest key, but it never reached the app. The
            // counter can move before the Enter tap notes the press. This synchronous worker helper keeps its
            // older allowance; editing paths use the short asynchronous listener wait below.
            let deadline = Date().addingTimeInterval(DraftSafety.eventWait)
            while true {
                let keyAt = ProcessInfo.processInfo.systemUptime - ago
                if EnterSendTap.shared.held(at: keyAt, tolerance: DraftSafety.talkKeyTolerance) { break }
                guard !Thread.isMainThread, ago < DraftSafety.eventWait, Date() < deadline else { return false }
                Thread.sleep(forTimeInterval: 0.005)
                ago = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: e)
            }
        }
        return true
    }

    /// Main-actor version gives the Enter listener at most 10 ms, yielding rather than blocking it.
    private static func userQuietSinceAsync(_ t: Date, keys: Bool = true) async -> Bool {
        let start = ProcessInfo.processInfo.systemUptime - Date().timeIntervalSince(t)
        let sample = await DraftSafety.resolveHardwareAsync(since: start) {
            let now = ProcessInfo.processInfo.systemUptime
            let clicks = OwnWindowClicks.shared.snapshot()
            return .init(now: now,
                keyDownAgo: keys ? CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown) : .infinity,
                leftClickAgo: CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .leftMouseDown),
                rightClickAgo: CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .rightMouseDown),
                talkKeyDownTimes: EnterSendTap.shared.heldTimes(since: start), typingKeyDownAt: nil,
                ownLeftClickTimes: clicks.left, ownRightClickTimes: clicks.right, userClickAt: clicks.userClickAt)
        }
        return sample.failure(since: start) == nil
    }

    private func mouseAge() -> Double {
        min(CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .leftMouseDown),
            CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .rightMouseDown))
    }

    private func scheduleClickRecovery(_ d: Drafting) {
        d.clickRecovery += 1
        let revision = d.clickRecovery
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, d.clickRecovery == revision, self.session === d.owner else { return }
            await self.edits.enqueue {
                guard self.session === d.owner, d.clickRecovery == revision else { return }
                if self.mouseAge() < FinishInBox.mouseSettle { self.scheduleClickRecovery(d); return }
                self.reconcileLateDraft(d, afterClick: true)
                _ = self.resumeAfterClick(d)
            }
        }
    }

    @discardableResult
    private func resumeAfterClick(_ d: Drafting) -> Bool {
        guard d.clickPaused, !d.leftStartBox, !d.owner.isCancelled, delivery == d.generation, session === d.owner,
              mouseAge() >= FinishInBox.mouseSettle, let start = d.startBox, draftAtStart(d) else { return false }
        reconcileLateDraft(d, afterClick: true)
        let proofUptime = ProcessInfo.processInfo.systemUptime, proofDate = Date()
        let keyPressed = d.input.snapshot().typingAt != nil
        if keyPressed { d.clickPaused = false; d.stopWhy = .typed; return false }
        guard FinishInBox.mayResume(typed: d.runs.map(\.text).joined(), expected: start.print.text,
            actual: Insert.value(start.element), cursor: Insert.selectionRange(start.element),
            focused: isAt(start), sent: wasSent(start), userEdited: start.userEdited, keyPressed: keyPressed,
            uncertain: d.deliveryUncertain, longTalk: LongTalk.isLong(seconds: Date().timeIntervalSince(d.startedAt)),
            mouseAge: mouseAge()),
            d.input.snapshot().typingAt == nil,
            mouseAge() >= max(FinishInBox.mouseSettle, ProcessInfo.processInfo.systemUptime - proofUptime) else { return false }
        d.quietUptime = proofUptime; d.quietAt = proofDate
        d.clickPaused = false; d.draftsStopped = false; d.stopWhy = nil
        // Skipped checks must not advance the long-talk checked-prefix count. Final checking still runs.
        d.checksStopped = true
        hud.resumeTyping(TalkingWords.typingLine(words: d.heard, handsFree: keys.handsFree, key: talkKeyName))
        Log.note("draft: back in the unchanged box, typing resumed")
        return true
    }

    /// A draft from the fast engine: typed at once if the cursor is in a text box (D-763), in order, never after a
    /// unconfirmed draft, never over a selection. Click-paused drafts wait in order for a proved return.
    private func draft(_ i: Int, _ text: String, from s: Transcriber.Session) async {
        // The current dictation's drafts, or the last ones of the dictation you just let go of (so its record has no gap).
        guard let d = (drafting?.owner === s && session === s ? drafting : finishingDrafting?.owner === s ? finishingDrafting : nil),
              i == d.nextDraft else { return }
        d.nextDraft = i + 1
        let out = clean(text)
        d.heard += TalkingWords.words(out)
        // A long talk (D-1023): nothing more is typed into the box, so the ending never has thousands of letters to
        // swap. The bar counts the words instead.
        if !d.longStopped, LongTalk.isLong(seconds: Date().timeIntervalSince(d.startedAt)) {
            d.longStopped = true
            if !d.leftStartBox { d.stopWhy = .longTalk }
            Log.note("long talk: \(Log.int(LongTalk.after))s in, drafts stop typing, the rest goes in when you stop")
            stopDrafts(d)
        }
        if d.clickPaused { _ = resumeAfterClick(d) }
        // Stopped: only the count on the bar moves, so you can see it is still listening (D-972).
        if d.draftsStopped {
            if d.clickPaused, !d.longStopped { d.pendingDrafts.append((i, out)) }
            if session === d.owner { hud.stoppedTyping(TalkingWords.stoppedLine(d.stopWhy, words: d.heard)) }
            return
        }
        let pending = d.pendingDrafts + [(index: i, text: out)]
        d.pendingDrafts.removeAll()
        for (index, words) in pending {
            if d.draftsStopped {
                if d.clickPaused { d.pendingDrafts.append((index, words)) }
            } else { await typeDraft(index, words, into: d, from: s) }
        }
    }

    private func typeDraft(_ i: Int, _ out: String, into d: Drafting, from s: Transcriber.Session) async {
        guard let start = d.startBox, !d.leftStartBox else { return }
        if out.trimmingCharacters(in: .whitespaces).isEmpty { d.runs.append(.init(drafts: i..<i + 1, text: "", checked: false)); return }
        guard await draftSafe(d, during: "draft") else {
            if d.clickPaused { d.pendingDrafts.append((i, out)); scheduleClickRecovery(d) }
            stopDrafts(d); return
        }
        if d.box == nil, Insert.selectionLength(start.element) != 0 {
            d.stopWhy = .noBox
            draftBlocked(d, .boxCheck, during: "first draft")
            stopDrafts(d); return
        }
        d.box = (start.pid, start.element)
        let typed = await Insert.text(out, joining: delivery, confirmed: true,
                                      while: { await self.liveDraftQuiet(d, during: "typing draft", completingDraft: true) })
        _ = draftAtStart(d)
        rememberOwnTyping(in: start)
        if typed {
            d.runs.append(.init(drafts: i..<i + 1, text: String(repeating: " ", count: Insert.typedPadding) + out, checked: false))
            if d.firstLag == nil { d.firstLag = Date().timeIntervalSince(s.timeOf(s.speechOnset)) }
            if session === d.owner, !d.draftsStopped { hud.caption(TalkingWords.typingLine(words: d.heard, handsFree: keys.handsFree, key: talkKeyName)) }
        } else {
            d.deliveryUncertain = Insert.typedSome || Insert.unconfirmed
            if d.deliveryUncertain, let attempt = Insert.draftAttempt,
               CFEqual(attempt.element, start.element) {
                d.lateDraft = (i..<i + 1, attempt.draft)
            }
            if d.deliveryUncertain { d.checksStopped = true }  // the box no longer matches the record
            draftBlocked(d, .editUnconfirmed, during: "typing draft")
            stopDrafts(d)
            if d.clickPaused {
                if !d.deliveryUncertain { d.pendingDrafts.append((i, out)) }
                scheduleClickRecovery(d)
            }
            Log.note("draft: could not type, drafts stopped")
        }
    }

    /// Whisper's text for drafts `range`. If it isn't exactly what the drafts typed (words, capitals or punctuation),
    /// and the end of the box is still Voice's own typing, the drafts from there on are deleted and typed again with
    /// Whisper's text. Taking effect also after you let go, for the dictation still finishing.
    private func check(_ range: Range<Int>, _ whisper: String, from s: Transcriber.Session) async {
        guard let d = (drafting?.owner === s ? drafting : finishingDrafting?.owner === s ? finishingDrafting : nil), !d.checksStopped else { return }
        // A long talk (D-1023): checks past the typed drafts are for words still to go in at the end.
        if d.longStopped, let end = d.runs.last?.drafts.upperBound, range.lowerBound >= end { return }
        guard let first = d.runs.firstIndex(where: { $0.drafts.lowerBound == range.lowerBound }) else {
            if d.typedAny { d.checksStopped = true; stopDrafts(d) }
            return
        }
        // A long talk's last check can reach past the drafts typed before the stop: it takes their place with all of
        // its words, so the box ends on checked words and the ending only adds.
        let reach = d.longStopped && range.upperBound > (d.runs.last?.drafts.upperBound ?? 0) ? d.runs.count - 1 : nil
        guard let last = reach ?? d.runs.lastIndex(where: { $0.drafts.upperBound == range.upperBound }), last >= first else {
            if d.typedAny { d.checksStopped = true; stopDrafts(d) }
            return
        }
        // Every piece of Whisper's text that isn't empty is one of the session's written pieces.
        if await replace(d, runs: first...last, drafts: range, with: clean(whisper)), !whisper.isEmpty { d.piecesIn += 1 }
    }

    /// Replaces runs `idx` (and retypes any later runs) with Whisper's text, guarded at every step.
    @discardableResult
    private func replace(_ d: Drafting, runs idx: ClosedRange<Int>, drafts range: Range<Int>, with whisper: String,
                         during path: String = "replace") async -> Bool {
        let covered = d.runs[idx]
        let typed = covered.map(\.text).joined()
        let lead = typed.first == " " ? " " : ""
        let fixed = whisper.trimmingCharacters(in: .whitespaces).isEmpty ? "" : lead + whisper.trimmingCharacters(in: .whitespaces)
        d.checks += 1
        if typed.isEmpty, fixed.isEmpty {
            d.runs.replaceSubrange(idx, with: [.init(drafts: range, text: "", checked: true)])
            return true
        }
        guard let element = d.box?.element, await draftSafe(d, during: path) else {
            d.checksStopped = true; stopDrafts(d); return false
        }
        guard !d.deliveryUncertain else {
            d.checksStopped = true; stopDrafts(d)
            return draftBlocked(d, .deliveryUncertain, during: path)
        }
        let n = Corrections.wordsChanged(typed, fixed)
        if fixed != typed { d.changed += 1; d.words += n }
        let later = d.runs[(idx.upperBound + 1)...].map(\.text).joined()
        let quiet: () async -> Bool = { await self.liveDraftQuiet(d, during: path) }
        guard let expected = d.startBox?.print.text,
              await Insert.replaceDraft(typed + later, with: fixed + later, expectedBox: expected, in: element, while: quiet) else {
            d.checksStopped = true; d.deliveryUncertain = true
            draftBlocked(d, .editUnconfirmed, during: path)
            stopDrafts(d)
            Log.note("draft: edit not confirmed; history has the checked text")
            return false
        }
        rememberOwnTyping(in: d.startBox)
        d.runs.replaceSubrange(idx, with: [.init(drafts: range, text: fixed, checked: true)])
        Insert.forgetLast()  // Take back's record no longer matches the box
        return true
    }
    /// The dictation whose ending is being written, so its last checks still land after you let go.
    private var finishingDrafting: Drafting?
    /// A provisional press freezes the old draft checks. A discarded tap lets them finish as before.
    private var interruptedDrafting: (Drafting, Bool, Bool)?

    /// How a draft dictation's ending went. `landed`: the checked text is in the box. `deliver`: the whole checked
    /// text still goes where you are (after taking the drafts back out of the first box when `takeBack`). `kept`:
    /// settled without typing it here, and its own log line says which (D-1603): a send seen, a newer press or
    /// Escape, waiting for a click into a text box, or a box that couldn't be confirmed.
    enum DraftEnd { case landed, kept, uncertain, deliver(takeBack: Bool) }

    /// Recover only our complete AX insertion or exact posted-key prefix in the original box.
    /// Keep the ordinary swap's expected-value, cursor and quiet guards, and never retry a failed swap.
    private func reconcileLateDraft(_ d: Drafting, afterClick: Bool = false) {
        guard let late = d.lateDraft, let start = d.startBox else { return }
        if afterClick {
            guard mouseAge() >= FinishInBox.mouseSettle, d.input.snapshot().typingAt == nil,
                  !d.owner.isCancelled, delivery == d.generation else { return }
        }
        let focused = NSWorkspace.shared.frontmostApplication?.processIdentifier == start.pid
            && Insert.focusedElement().map({ CFEqual($0.0, start.element) }) == true
        guard focused || afterClick else { return }
        let element = start.element
        let sameWindow = start.window.flatMap { old in Self.boxWindow(element).map { CFEqual(old, $0) } } ?? false
        guard let match = DictationEnding.reconcileLateDraft(late.insertion, confirmedDrafts: d.runs.map(\.text).joined(),
            start: start.print, now: Self.boxPrint(element, withText: false), actual: Insert.value(start.element),
            cursor: Insert.selectionRange(element), sameElement: true, sameWindow: sameWindow,
            userEdited: start.userEdited, inStartBox: focused, observedSend: wasSent(start),
            allowUnfocused: afterClick) else { return }
        if afterClick, d.input.snapshot().typingAt != nil { return }
        start.print = match.box
        d.runs.append(.init(drafts: late.drafts, text: match.text, checked: false))
        d.lateDraft = nil; d.deliveryUncertain = false
        Log.note("draft: reconciled late own insertion, \(match.text.utf16.count) letters; ending still needs confirmation")
    }

    /// During an owned deletion the box can be temporarily empty. Check identity and observed sends there;
    /// the unchanged wasSent/looksSent rules apply before the edit, not to our own intermediate empty value.
    private func sameStartContext(_ start: StartBox) -> Bool {
        guard !start.sent, let old = start.window, let now = Self.boxWindow(start.element), CFEqual(old, now) else { return false }
        return BoxMatch.same(start: start.print, now: Self.boxPrint(start.element, withText: false),
                             nowText: start.print.text, sameElement: true, sameWindow: true)
    }

    /// Same actual text element, window and conversation, independent of edits elsewhere in its value.
    /// The wide `wasSent` test here only picks the route: Voice goes on editing in this box (drafts, an adopted late
    /// draft, the in-place swap), or the ending reads the cursor's box and lands the words there. Either way the
    /// words land; only a send Voice saw (`start.sent`) holds them (D-1603).
    private func focusedStart(_ start: StartBox, duringOwnEdit: Bool = false) -> AXUIElement? {
        guard Insert.canTypeAtFocus, NSWorkspace.shared.frontmostApplication?.processIdentifier == start.pid,
              let (element, _) = Insert.focusedElement(), CFEqual(element, start.element),
              sameStartContext(start), duringOwnEdit || !wasSent(start) else { return nil }
        return element
    }

    /// At the ending a moved caret can first be aligned to a fully proved late insertion. The ordinary
    /// reconciliation then still requires focus and the cursor readback; key-interrupted attempts stay strict.
    private func reconcileAtEnding(_ d: Drafting) async {
        reconcileLateDraft(d, afterClick: d.clickPaused || d.leftStartBox)
        guard let late = d.lateDraft, let start = d.startBox, let element = focusedStart(start),
              d.clickPaused, d.input.snapshot().typingAt == nil, mouseAge() >= FinishInBox.mouseSettle,
              let actual = Insert.value(element),
              let match = DictationEnding.reconcileLateDraft(late.insertion, confirmedDrafts: d.runs.map(\.text).joined(),
                start: start.print, now: Self.boxPrint(element, withText: false), actual: actual, cursor: nil,
                sameElement: true, sameWindow: true, userEdited: start.userEdited, inStartBox: false,
                observedSend: wasSent(start), allowUnfocused: true),
              let range = FinishInBox.span(of: d.runs.map(\.text).joined() + match.text, in: actual) else { return }
        let after = Date()
        guard await Insert.positionAfter(range, expected: actual, in: element, while: {
            let quiet = await AppDelegate.userQuietSinceAsync(after)
            return quiet && !d.owner.isCancelled && self.delivery == d.generation && !start.sent && !self.wasSent(start)
        }) else { return }
        reconcileLateDraft(d)
    }

    /// The final editor snapshot is local to this edit. Never adopt someone else's surrounding edits as ours.
    private func prepareEndingSpan(_ d: Drafting, _ start: StartBox) async -> (element: AXUIElement, value: String, range: NSRange)? {
        guard !d.deliveryUncertain, let element = focusedStart(start), let value = Insert.value(element),
              let range = FinishInBox.span(of: d.runs.map(\.text).joined(), in: value) else { return nil }
        let after = Date()
        guard await Insert.positionAfter(range, expected: value, in: element, while: {
            let quiet = await AppDelegate.userQuietSinceAsync(after)
            return quiet && !d.owner.isCancelled && !start.sent && self.delivery == d.generation && !self.wasSent(start)
        }) else { return nil }
        return (element, value, range)
    }

    private func finishInStartBox(_ d: Drafting, _ start: StartBox, text: String) async -> DraftEnd {
        guard let element = focusedStart(start), let actual = Insert.value(element) else {
            // The cursor left the box, or it stopped answering, since the check a moment ago. The general ending
            // puts the words where the cursor is, or waits for a click into a text box (D-1603).
            return .deliver(takeBack: false)
        }
        let typed = d.runs.map(\.text).joined()
        // A draft Voice couldn't confirm only matters if it changed the box. A box that reads exactly as the
        // confirmed record holds just the confirmed drafts, and the ending goes in there (D-1603).
        if d.deliveryUncertain, start.print.text.map({ FinishInBox.exact($0, actual) }) == true {
            d.deliveryUncertain = false; d.lateDraft = nil
            Log.note("draft: the box reads exactly as Voice's confirmed record, the unconfirmed draft never arrived")
        }
        let early = EarlyWords(typed: typed, late: d.lateDraft?.insertion.text ?? "", box: start)
        // Only a newer press or Escape ends this ending. A send seen in this box is the one thing that holds the
        // words here (D-1603). An edit of yours, an emptied box or a draft Voice couldn't confirm never does.
        let mine: () -> Bool = { !d.owner.isCancelled && self.delivery == d.generation }
        var outcome: EarlyWordsLanding
        switch FinishInBox.ending(typed: typed, checked: text, actual: actual, sent: start.sent, uncertain: d.deliveryUncertain) {
        case .replace:
            // Not confirmed: the box is read, and what isn't there lands (already, the swap once more, the rest, or whole).
            if await swapEnding(d, start, text: text) { outcome = .landed }
            else { outcome = await landOverEarlyWords(early, checked: text, still: mine) }
        case .append(let rest):
            // The exact checked prefix proves which words remain.
            outcome = .rest(rest)
        case .keep:
            // You edited the early words, or a draft may have arrived unseen. Read the box and land what isn't
            // there (D-1603): never the same words twice.
            outcome = await landOverEarlyWords(early, checked: text, still: mine)
        }
        var words: String?
        switch outcome {
        case .rest(let rest): words = rest
        case .whole: words = text
        default: break
        }
        if let words {
            // Selected words are never replaced: finishingText puts the cursor at the end of the selection first.
            let typedIn = await Insert.finishingText(words, joining: d.generation, while: { mine() && !start.sent })
            Insert.forgetLast()
            if Insert.finishUncertain {
                if mine() { keepForPaste(WordsLand.checkNote) }
                return .uncertain
            }
            if typedIn { outcome = .landed }
            else {
                settleNotLanded(checked: text, early: early, long: false, newer: delivery != d.generation, cancelled: d.owner.isCancelled)
                return .kept
            }
        }
        switch outcome {
        case .landed:
            if delivery == d.generation { hud.hide(handsFree: d.handsFree) }
            return .landed
        case .noBox:
            // The cursor left for a place that takes no typing: the general ending waits for a click.
            return .deliver(takeBack: false)
        case .sent:
            if delivery == d.generation { keptAfterSend(start, typed: typed, checked: text) }
        case .unconfirmed:
            if delivery == d.generation { keepForPaste(WordsLand.checkNote) }
            Log.note("insert: the box couldn't be confirmed after Voice's fix, kept for paste")
            return .uncertain
        case .superseded, .rest, .whole: break
        }
        return .kept
    }

    /// The ending in draft mode (D-965). Still in the box the drafts went into, and it reads as Voice left it: the
    /// drafts swap for the complete checked dictation there. Moved away from an untouched first box: the drafts come
    /// back out of it and the whole checked dictation goes where you are. Changed or unconfirmed (D-1297): deliver
    /// there too, leaving unsafe early words alone. A send Voice saw go into the first box (D-998, narrowed by
    /// D-1603): nothing is typed again. Anything else, another conversation or an emptied box included: the whole
    /// dictation goes where you are.
    private func finishDrafts(_ d: Drafting, _ s: Transcriber.Session, text: String, released: Date) async -> DraftEnd {
        // The final plan owns delivery now. A late draft or check must not type into the finishing box as well.
        d.draftsStopped = true; d.checksStopped = true
        let end: DraftEnd
        // An empty ending types nothing, so the bar goes instead of staying on Writing until the next press.
        if text.isEmpty { draftBlocked(d, .emptyText, during: "ending"); end = .kept; if delivery == d.generation { hud.hide() } }
        else {
            failedSwap = nil
            await reconcileAtEnding(d)
            if let start = d.startBox { followRebuiltStart(start) }
            if let start = d.startBox, focusedStart(start) != nil {
                let result = await finishInStartBox(d, start, text: text)
                logDraftEnd(d, result, released: released)
                return result
            }
            // An uncertain draft only matters if it changed the box: one that reads exactly as Voice's confirmed
            // record still holds just the drafts in d.runs.
            let start = d.startBox
            let asLeft = start.map { unchanged($0) } ?? false
            // An unconfirmed draft may have landed in the first box. Keep it in the ending's ownership and
            // same-box guard, but D-1297 still delivers the whole text once when you finish in another box.
            let typedThere = d.typedAny || (d.deliveryUncertain && !asLeft)
            switch DictationEnding.plan(typedInStartBox: typedThere, startBoxAsLeft: asLeft, inStartBox: start.map { isAt($0) } ?? false,
                                       sent: start.map { sendSeen($0) } == true) {
            case .inPlace:
                // Not confirmed: the general ending reads the box the cursor is in and lands what isn't there.
                if let start, await swapEnding(d, start, text: text) {
                    end = .landed
                    if delivery == d.generation { hud.hide(handsFree: d.handsFree) }
                } else { end = .deliver(takeBack: false) }
            case .takeBackThenDeliver: end = .deliver(takeBack: true)
            case .deliver: end = .deliver(takeBack: false)
            case .keep:
                // Enter or a send was seen going into the box the drafts were in.
                keptAfterSend(start, typed: d.runs.map(\.text).joined(), checked: text)
                end = .kept
            }
        }
        logDraftEnd(d, end, released: released)
        return end
    }

    private func logDraftEnd(_ d: Drafting, _ end: DraftEnd, released: Date) {
        let lag = d.firstLag.map { "\(Log.ms($0))ms" } ?? "none"
        let result: String
        switch end {
        case .uncertain: result = "delivery unconfirmed"
        case .landed: result = "checked text confirmed"
        case .kept: result = "checked text not put in by this ending (the insert line says why)"
        case .deliver: result = "checked text goes where you are"
        }
        Log.note("draft: first words \(lag) after you started talking, \(d.runs.count) runs, checks \(d.checks), changed \(d.changed) (\(d.words) words), \(result), ending finished \(Log.ms(Date().timeIntervalSince(released)))ms after release")
    }

    /// A long talk's ending (D-1023), in the box you started in while it still reads as Voice left it: the words
    /// Whisper checked there stay, only the rough words after them come out (a few seconds' worth at most), and the
    /// rest of the checked dictation goes in with one paste. Nothing long is erased or typed key by key, which is
    /// where long endings broke. Anywhere else the ordinary ending decides. When the rough words can't be taken out,
    /// or the cursor leaves the box, the general ending lands what isn't there where the cursor is (D-1603).
    private func finishLongDrafts(_ d: Drafting, _ s: Transcriber.Session, text: String, released: Date, gen: Int) async -> DraftEnd {
        guard !text.isEmpty, let start = d.startBox else { return await finishDrafts(d, s, text: text, released: released) }
        failedSwap = nil
        await reconcileAtEnding(d)
        // A composer the app rebuilt (same window, conversation and text) is still the box you started in.
        followRebuiltStart(start)
        guard let owned = await prepareEndingSpan(d, start) else {
            return await finishDrafts(d, s, text: text, released: released)
        }
        d.draftsStopped = true; d.checksStopped = true
        let (keep, erase) = LongTalk.split(d.runs.map { ($0.text, $0.checked) })
        let raw = names.apply(s.written.dropFirst(d.piecesIn).joined(separator: " "))
        let rest = config.mode == "noUms" ? Fillers.strip(raw) : raw
        var end = DraftEnd.kept
        var pasted = Insert.PasteResult(landed: false, copied: false)
        let needsPaste = !rest.trimmingCharacters(in: .whitespaces).isEmpty
        // Nothing comes out of the box until the paste can run: an earlier paste still settling would refuse it.
        let after = Date()
        let quiet: () async -> Bool = {
            let quiet = await AppDelegate.userQuietSinceAsync(after)
            return quiet && !d.owner.isCancelled && !start.sent && self.sameStartContext(start) && self.delivery == gen
        }
        // The bar is this dictation's only while no newer press has begun.
        let mine = { self.delivery == gen }
        // ⌃⌥V pastes every word, which would put the part already in the box in twice: the bar points at History.
        // An earlier paste still settling gets a little longer before the box is given up on.
        let pasteDeadline = Date().addingTimeInterval(2)
        while needsPaste, Insert.pasteBusy, mine(), Date() < pasteDeadline { try? await Task.sleep(for: .milliseconds(50)) }
        let eraseRange = NSRange(location: NSMaxRange(owned.range) - erase.utf16.count, length: erase.utf16.count)
        var erased = false
        if mine(), !(needsPaste && Insert.pasteBusy), focusedStart(start) != nil,
           Insert.value(owned.element).map({ FinishInBox.exact(owned.value, $0) }) == true {
            erased = erase.isEmpty ? true : await Insert.replaceDraft(erase, with: "", expectedBox: owned.value, in: owned.element,
                                                                     exactRange: eraseRange, while: quiet)
            // Not confirmed: one read decides (D-1603). The rough words are out. Or the box is untouched and the
            // erase runs once more. Or the erase stopped partway and exactly what is left of the rough words comes
            // out. Anything else: nothing is pasted on top here, and the general ending reads the box.
            var retried = false, finished = false
            var asLeft = owned.value, left = eraseRange
            while !erased, mine(), !start.sent, !d.owner.isCancelled {
                let wanted = (asLeft as NSString).replacingCharacters(in: left, with: "")
                let now = focusedStart(start, duringOwnEdit: true).flatMap { Insert.value($0) }
                let since = Date()
                let again: () async -> Bool = {
                    let quiet = await AppDelegate.userQuietSinceAsync(since)
                    return quiet && !d.owner.isCancelled && !start.sent && self.sameStartContext(start) && self.delivery == gen
                }
                let recovery = FinishInBox.afterFailedSwap(wanted: wanted, asLeft: asLeft, actual: now, range: left, fixed: "", retried: retried)
                if recovery == .landed {
                    erased = true
                    Log.note("long talk: exact box read shows the rough words out")
                } else if recovery == .retry, !finished {
                    retried = true
                    Log.note("long talk: box untouched after the erase stopped, trying once more")
                    guard let again2 = await prepareEndingSpan(d, start), again2.range == owned.range,
                          FinishInBox.exact(again2.value, owned.value) else { break }
                    erased = await Insert.replaceDraft(erase, with: "", expectedBox: owned.value, in: owned.element, exactRange: eraseRange, while: again)
                } else if case .finish(let remnant) = recovery, !finished, let now {
                    finished = true
                    Log.note("long talk: the erase stopped partway, \(remnant.length) letters of the rough words left, taking them out")
                    guard await Insert.positionAfter(remnant, expected: now, in: owned.element, while: again) else { break }
                    erased = await Insert.replaceDraft((now as NSString).substring(with: remnant), with: "", expectedBox: now,
                                                       in: owned.element, exactRange: remnant, proven: true, while: again)
                    asLeft = now; left = remnant
                } else { break }
            }
        }
        if erased {
            if !erase.isEmpty { rememberOwnTyping(in: start) }
            // The rough words are out of the box and out of the record, so a later landing never counts them as there.
            d.runs = Array(d.runs.prefix(keep))
            // An override may have sent Return when the deletion finished. Never append into its new composer.
            if needsPaste, mine(), !start.sent, !d.owner.isCancelled, focusedStart(start, duringOwnEdit: true) != nil {
                pasted = await Insert.paste(rest, shape: .append, while: { mine() && !start.sent && self.sameStartContext(start) && !d.owner.isCancelled })
            } else if !needsPaste { pasted = .init(landed: true, copied: false) }
            else if mine(), !start.sent, !d.owner.isCancelled {
                // The cursor left the box before the paste: the whole dictation goes where the cursor is.
                Log.note("long talk: the cursor left the box before the paste, the words go where you are")
                logDraftEnd(d, .deliver(takeBack: false), released: released)
                return .deliver(takeBack: false)
            }
            // Take back can't remove the whole long talk, so it removes nothing, as after any draft ending.
            Insert.forgetLast()
            if pasted.posted, !pasted.landed { end = .uncertain }
            if pasted.landed { end = .landed; if mine() { hud.hide(handsFree: d.handsFree) } }
            else if start.sent, mine() { keptAfterSend(start, typed: d.runs.map(\.text).joined(), checked: text) }
            else if needsPaste, !pasted.posted, mine(), !d.owner.isCancelled {
                // The paste never went out (another paste still settling, or the cursor moved): the general ending
                // reads the cursor's box and puts in the words that aren't there, or waits for a click.
                Log.note("long talk: the paste didn't go out, the words go where you are")
                logDraftEnd(d, .deliver(takeBack: false), released: released)
                return .deliver(takeBack: false)
            }
            else if mine() {
                // The one paste was tried and not confirmed. ⌃⌥V pastes every word, which would repeat the start.
                keepForPaste(WordsLand.recoveryNote(leftNothing: !pasted.posted, whole: false, copiedRemainder: pasted.copied))
            }
        } else if start.sent, mine() {
            keptAfterSend(start, typed: d.runs.map(\.text).joined(), checked: text)
        } else if mine(), !d.owner.isCancelled {
            // The rough words couldn't be taken out. The general ending reads the box the cursor is in and pastes
            // only the words that aren't there.
            draftBlocked(d, .editUnconfirmed, during: "long ending")
            Log.note("long talk: the rough words stay, the words after them go where you are")
            logDraftEnd(d, .deliver(takeBack: false), released: released)
            return .deliver(takeBack: false)
        }
        Log.note("long talk: kept \(keep) checked runs, took out \(erase.utf16.count) letters, pasted \(rest.utf16.count) letters of \(s.written.count - d.piecesIn) pieces, \(pasted.landed ? "confirmed" : "not confirmed")")
        logDraftEnd(d, end, released: released)
        return end
    }

    /// D-1603: only a send Voice saw holds the finished words. Asked once where the ending plans; the typing guards
    /// read `start.sent` directly. The box's text and place are passed so the same decision can be replayed from a
    /// log, and they never make a send: a switch, an emptied box or a box that is gone delivers where you are.
    private func sendSeen(_ start: StartBox) -> Bool {
        DictationEnding.sendSeen(start: start.print, now: Self.boxPrint(start.element, withText: false),
                                 value: Insert.value(start.element), observedSend: start.sent)
    }

    /// The focused box is the box you started in, rebuilt by the app: a different element in the same window and
    /// conversation, reading exactly as Voice left it, with nothing of yours typed. Follow it so the ending goes in there.
    private func followRebuiltStart(_ start: StartBox) {
        guard !start.sent, !start.userEdited, NSWorkspace.shared.frontmostApplication?.processIdentifier == start.pid,
              let (element, _) = Insert.focusedElement(), !CFEqual(element, start.element),
              let window = Self.boxWindow(element), start.window.map({ CFEqual($0, window) }) == true,
              matches(start, element) else { return }
        start.follow(element, window: window)
        Log.note("box check: the box you started in was rebuilt, following it")
    }

    private func wasSent(_ start: StartBox) -> Bool {
        var role: CFTypeRef?
        let gone = AXUIElementCopyAttributeValue(start.element, kAXRoleAttribute as CFString, &role) != .success
        return DictationEnding.wasSent(start: start.print, now: Self.boxPrint(start.element, withText: false),
                                       value: Insert.value(start.element), observedSend: start.sent, boxGone: gone)
    }

    /// Some of this dictation went into a box, and Voice saw Enter or a send go into it (D-998, Oct 31 2026, narrowed
    /// to a send it saw by D-1603). Typing the whole dictation where you are now would repeat a sent message. The bar
    /// says only what helps: nothing when the sent message had every word, or that ⌃⌥V has the rest.
    private func keptAfterSend(_ start: StartBox?, typed: String, checked: String) {
        if let note = DictationEnding.keptNote(sent: true, typed: typed, checked: checked) { keepForPaste(note) }
        else { hud.hide() }
        Log.note("insert: the box you started in was sent after Voice typed into it, nothing typed again, kept for paste")
    }

    /// Words of this dictation that may already sit in a box, so landing at the cursor never puts them in twice
    /// (D-1603). `typed`: early words Voice confirmed there. `late`: one more insertion it couldn't confirm. `box`:
    /// the box you started in, when Voice checked it at the start. `element`: otherwise the box the first draft went
    /// into (a start Voice never got to check).
    struct EarlyWords {
        var typed = ""
        var late = ""
        var box: StartBox?
        var element: AXUIElement?
        var pid: pid_t = 0
        var isEmpty: Bool { typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && late.isEmpty }
    }

    /// The cursor is in the box those early words went into, and still its conversation. A chat app's one box shown
    /// for another conversation is another place and takes the whole dictation.
    private func isIn(_ early: EarlyWords, _ element: AXUIElement, pid: pid_t) -> Bool {
        if let b = early.box { return b.pid == pid && sameBoxAndConversation(b, element) }
        return early.element.map { early.pid == pid && CFEqual($0, element) } ?? false
    }

    /// What the cursor's box needs so the finished words are in it once (D-1603). `landed`: they are in. `rest`,
    /// `whole`: the caller types those words at the cursor. `noBox`: the cursor is not in a text box, so the words
    /// wait for a click. `sent`: a send was seen in the box the early words went into. `superseded`: a newer press or
    /// Escape. `unconfirmed`: Voice's own swap stopped partway and couldn't be finished, so the bar says check the box.
    enum EarlyWordsLanding: Equatable { case landed, rest(String), whole, noBox, sent, superseded, unconfirmed }

    /// A swap Voice started and couldn't confirm, with enough to tell from one read what it left in the box.
    /// `partial`: it was already the finishing of a swap that stopped partway.
    struct FailedSwap {
        let generation: Int
        let element: AXUIElement
        let asLeft: String
        let range: NSRange
        let fixed: String
        var partial = false
        var wanted: String { (asLeft as NSString).replacingCharacters(in: range, with: fixed) }
    }
    /// This dictation's swap that wasn't confirmed, for the landing that reads its box next (in the same ending, or
    /// after a click).
    private var failedSwap: FailedSwap?

    /// The cursor may be in a box that already holds this dictation's early words: the box you started in after you
    /// edited it, a rebuilt copy of it, or a box Voice never got to check. Read it and act on what is there (D-1603).
    /// One span of the early words: the checked text replaces it in place. Edited, repeated, or the swap already had
    /// its two tries: only the words said after them go in. None there: the whole text goes in. A swap that wasn't
    /// confirmed is settled by a read, never typed over blindly. A long talk is never retyped. The caller types
    /// `rest` and `whole`. Nothing here holds the words except a send seen in the early words' box.
    private func landOverEarlyWords(_ early: EarlyWords, checked: String, long: Bool = false,
                                    still: @escaping () -> Bool) async -> EarlyWordsLanding {
        let sendSeen: () -> Bool = { early.box?.sent == true }
        // A swap of this dictation that wasn't confirmed keeps its record until its box is read again, here or
        // after a click, so a half-done edit is never guessed at.
        if let f = failedSwap, f.generation != delivery { failedSwap = nil }
        var swaps = failedSwap == nil ? 0 : 1
        for _ in 0..<6 {
            guard still() else { return .superseded }
            let focus = Insert.focus()
            let canType = FocusGate.canType(kind: focus.kind, hasFocusedElement: focus.role != "none" && focus.role != "Redpen Voice")
            let focused = canType ? Insert.focusedElement() : nil
            let actual = focused.flatMap { Insert.value($0.0) }
            if let f = failedSwap, let (element, _) = focused, CFEqual(element, f.element) {
                failedSwap = nil
                // One read of the box the swap ran in. Exactly the text it was making counts as landed, even when
                // Enter followed it (07:11:31, Nov 12 2026).
                switch FinishInBox.afterFailedSwap(wanted: f.wanted, asLeft: f.asLeft, actual: actual, range: f.range,
                                                   fixed: f.fixed, retried: swaps >= 2) {
                case .landed:
                    Insert.forgetLast()
                    Log.note("landing: exact box read shows the checked text in")
                    return .landed
                case .retry:
                    // A partial edit that then stopped again can't be told from here.
                    if f.partial { return sendSeen() ? .sent : .unconfirmed }
                    Log.note("landing: box untouched after the swap stopped, trying once more")
                case .finish(let left):
                    if sendSeen() { return .sent }
                    guard !f.partial, let actual else { return .unconfirmed }
                    Log.note("landing: the swap stopped partway, \(left.length) letters of it left, finishing it")
                    let since = Date()
                    let quiet: () async -> Bool = {
                        let quiet = await AppDelegate.userQuietSinceAsync(since)
                        return quiet && still() && !sendSeen()
                    }
                    if await Insert.positionAfter(left, expected: actual, in: element, while: quiet),
                       await Insert.replaceDraft((actual as NSString).substring(with: left), with: f.fixed, expectedBox: actual,
                                                 in: element, exactRange: left, proven: true, while: quiet) {
                        Insert.forgetLast()
                        return .landed
                    }
                    failedSwap = FailedSwap(generation: f.generation, element: element, asLeft: actual, range: left, fixed: f.fixed, partial: true)
                    continue
                case .reread: break
                }
            }
            let sameBox = focused.map { isIn(early, $0.0, pid: $0.1) } ?? false
            let outcome = WordsLand.decide(focus: canType ? focus.kind : .notText, ownWindow: Insert.ownWindowInFront,
                sendSeen: sendSeen(), typed: early.typed, late: early.late, sameBox: sameBox, boxText: actual,
                checked: checked, canSwap: !long && swaps < 2)
            let name: String
            switch outcome {
            case .hold: name = "a send was seen, nothing typed"
            case .waitForClick: name = "not in a text box"
            case .land(.already): name = "already there"
            case .land(.swap): name = "swap in place"
            case .land(.rest): name = "the words after the early ones"
            case .land(.whole): name = "the whole text"
            }
            Log.note("landing: early words \(early.typed.utf16.count) letters, same box \(sameBox), box \(actual.map { String($0.utf16.count) } ?? "unreadable") letters, \(name)")
            switch outcome {
            case .hold: return .sent
            case .waitForClick: return .noBox
            case .land(.already): Insert.forgetLast(); return .landed
            case .land(.rest(let rest)): return .rest(rest)
            case .land(.whole): return .whole
            case .land(.swap(let range)):
                guard let (element, _) = focused, let actual else { return .whole }
                swaps += 1
                let held = (actual as NSString).substring(with: range)
                let fixed = (held.first?.isWhitespace == true ? " " : "") + checked.trimmingCharacters(in: .whitespacesAndNewlines)
                let since = Date()
                let quiet: () async -> Bool = {
                    let quiet = await AppDelegate.userQuietSinceAsync(since)
                    return quiet && still() && !sendSeen()
                }
                if await Insert.positionAfter(range, expected: actual, in: element, while: quiet),
                   await Insert.replaceDraft(held, with: fixed, expectedBox: actual, in: element, exactRange: range, while: quiet) {
                    Insert.forgetLast()
                    return .landed
                }
                failedSwap = FailedSwap(generation: delivery, element: element, asLeft: actual, range: range, fixed: fixed)
            }
        }
        return .unconfirmed
    }

    /// A finishing attempt that didn't put the words in (D-1603). When nothing arrived the words wait for a fresh
    /// click. A send seen, a newer press and Escape keep them for Paste
    /// last. Otherwise typing, and the one paste where two reads allowed it, were tried and the box didn't confirm:
    /// the bar says to check the box. `waiting`: the words that wait, the whole checked text unless given.
    private func settleNotLanded(checked: String, waiting: String? = nil, early: EarlyWords?, long: Bool, newer: Bool, cancelled: Bool) {
        let focus = Insert.focus()
        switch WordsLand.notLanded(cancelled: cancelled, newer: newer, sendSeen: early?.box?.sent == true,
                                   leftNothing: Insert.finishLeftNothing, focus: focus.kind) {
        case .discarded: Log.note("insert: thrown away while the words were going in, kept for paste")
        case .newerPress: Log.note("insert: delivery superseded, kept for paste")
        case .sendSeen: keptAfterSend(early?.box, typed: early?.typed ?? "", checked: checked)
        case .waitForClick:
            Log.note("insert: finish left nothing in the box (\(focus.role)), waiting for a fresh click")
            holdForClick(early?.isEmpty == false ? checked : (waiting ?? checked), long: long, early: early,
                         requireFreshClick: true, preferPaste: true)
        case .checkTheBox:
            let whole = early?.isEmpty != false && (waiting == nil || waiting == checked)
            keepForPaste(WordsLand.recoveryNote(leftNothing: Insert.finishLeftNothing, whole: whole))
            Log.note("insert: typing wasn't confirmed in the box (\(focus.role)), kept for paste")
        }
    }

    /// Prove a unique literal span, align and confirm the caret, then swap only Voice's own words.
    /// Surrounding user edits stay. Any new input while swapping stops it. A swap that wasn't confirmed leaves its
    /// record in `failedSwap`, and `landOverEarlyWords` settles it with one read of the box.
    private func swapEnding(_ d: Drafting, _ start: StartBox, text: String) async -> Bool {
        guard let owned = await prepareEndingSpan(d, start) else {
            return draftBlocked(d, .elementChanged, during: "ending")
        }
        let typed = d.runs.map(\.text).joined()
        let lead = typed.first == " " ? " " : ""
        let fixed = lead + text.trimmingCharacters(in: .whitespaces)
        d.checks += 1
        if fixed != typed { d.changed += 1; d.words += Corrections.wordsChanged(typed, fixed) }
        let after = Date()
        let quiet: () async -> Bool = {
            let quiet = await AppDelegate.userQuietSinceAsync(after)
            return quiet && !d.owner.isCancelled && !start.sent && self.sameStartContext(start) && self.delivery == d.generation
        }
        guard await Insert.replaceDraft(typed, with: fixed, expectedBox: owned.value, in: owned.element,
                                        exactRange: owned.range, while: quiet) else {
            failedSwap = FailedSwap(generation: d.generation, element: owned.element, asLeft: owned.value, range: owned.range, fixed: fixed)
            return draftBlocked(d, .editUnconfirmed, during: "ending")
        }
        rememberOwnTyping(in: start)
        Insert.forgetLast()  // Take back's record no longer matches the box
        return true
    }

    /// Moved away (D-965): this dictation's typed words come back out of the box you started in, only while it still
    /// reads as Voice left it. Not confirmed: they stay there, the log says so, and nothing is tried again.
    private func takeBackTyped(_ typed: String, from element: AXUIElement, start: StartBox) async -> Bool {
        guard !typed.isEmpty else { return true }
        guard let expected = start.print.text else { return false }
        let ok = unchanged(start) ? await Insert.takeBack(typed, expectedBox: expected, from: element,
            while: { !start.sent && self.sameStartContext(start) && !self.wasSent(start) }) : false
        if ok { rememberOwnTyping(in: start) }
        Log.note(ok ? "insert: took this dictation's typed words back out of the box you started in"
                    : "insert: couldn't confirm taking the typed words back out of the box you started in, they stay there")
        return ok
    }

    /// The text box you were in when you started talking, and what Voice expects in it. Words typed there while you
    /// talk are checked against it. Since D-965 (Oct 30 2026) the finished words go where you are, not back here.
    final class StartBox {
        let pid: pid_t
        private(set) var element: AXUIElement
        let app: String
        private(set) var window: AXUIElement?
        var print: BoxPrint
        var lastDiagnostic: String?
        var userEdited = false
        /// Enter already went to this box. Keep the send evidence even if a new draft appears before the ending.
        var sent = false
        init(pid: pid_t, element: AXUIElement, app: String, window: AXUIElement?, print: BoxPrint) {
            self.pid = pid; self.element = element; self.app = app; self.window = window; self.print = print
        }
        /// The app rebuilt the box (web and Electron composers do): same window, conversation and text as Voice left it.
        func follow(_ rebuilt: AXUIElement, window: AXUIElement?) { element = rebuilt; self.window = window ?? self.window }
    }
    private var startBox: StartBox?

    private static func axElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func boxWindow(_ el: AXUIElement) -> AXUIElement? { axElement(el, kAXWindowAttribute) }

    /// Once you type in the captured box, an empty value can mean you sent it, even if it started empty.
    private func userTypedInStartBox(sent: Bool = false) {
        guard let (element, pid) = Insert.focusedElement() else { return }
        for box in [startBox, drafting?.startBox, finishingDrafting?.startBox, interruptedDrafting?.0.startBox].compactMap({ $0 }) {
            if box.pid == pid, CFEqual(element, box.element) {
                box.userEdited = true
                if sent { box.sent = true }
            } else if sent, box.pid == pid, sameBoxAndConversation(box, element) {
                // The app rebuilt the box (web and Electron composers do). Enter into the same box and conversation
                // is still a send Voice saw go into it, the one thing that holds the finished words (D-1603).
                box.sent = true
            }
        }
    }

    private func rememberOwnTyping(in box: StartBox?) {
        guard let box, let edit = Insert.lastEdit, CFEqual(edit.element, box.element) else { return }
        box.print.recordEdit(before: edit.before, range: edit.range, replacement: edit.replacement)
    }

    /// Role, id, frame, full expected text, title, and conversation URL, kept separately.
    private static func boxPrint(_ el: AXUIElement, withText: Bool) -> BoxPrint {
        func attr(_ k: String) -> CFTypeRef? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(el, k as CFString, &v) == .success ? v : nil }
        var p = CGPoint.zero, sz = CGSize.zero
        var frame: CGRect?
        if let pv = attr(kAXPositionAttribute), let sv = attr(kAXSizeAttribute), CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID(),
           AXValueGetValue(pv as! AXValue, .cgPoint, &p), AXValueGetValue(sv as! AXValue, .cgSize, &sz) { frame = CGRect(origin: p, size: sz) }
        let conversation = boxConversation(el, window: boxWindow(el))
        return BoxPrint(role: attr(kAXRoleAttribute) as? String, identifier: attr(kAXIdentifierAttribute) as? String,
                        frame: frame, text: withText ? Insert.value(el) : nil, title: conversation.title, url: conversation.url)
    }

    private static func boxConversation(_ el: AXUIElement, window: AXUIElement?) -> (title: String?, url: String?) {
        // Where the box is: its window's title and the web page's address when there is one, so a chat app's one
        // reused box in another conversation isn't taken for the same box.
        var title = ""
        if let window {
            var t: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &t) == .success { title = t as? String ?? "" }
        }
        var url = ""
        var node: AXUIElement? = el
        for _ in 0..<40 {
            guard let n = node else { break }
            var r: CFTypeRef?, u: CFTypeRef?, p: CFTypeRef?
            if AXUIElementCopyAttributeValue(n, kAXRoleAttribute as CFString, &r) == .success, (r as? String) == "AXWebArea",
               AXUIElementCopyAttributeValue(n, kAXURLAttribute as CFString, &u) == .success {
                url = (u as? URL)?.absoluteString ?? (u as? String) ?? ""; break
            }
            guard AXUIElementCopyAttributeValue(n, kAXParentAttribute as CFString, &p) == .success, let p, CFGetTypeID(p) == AXUIElementGetTypeID() else { break }
            node = (p as! AXUIElement)
        }
        return (title.isEmpty ? nil : title, url.isEmpty ? nil : url)
    }

    /// Check the actual window and conversation as well as the expected text. Log only which parts differ.
    private func matches(_ b: StartBox, _ element: AXUIElement) -> Bool {
        let now = Self.boxPrint(element, withText: false), text = Insert.value(element)
        let sameElement = CFEqual(element, b.element)
        let sameWindow = b.window.flatMap { old in Self.boxWindow(element).map { CFEqual(old, $0) } } ?? false
        let failure = BoxMatch.failure(start: b.print, now: now, nowText: text, sameElement: sameElement, sameWindow: sameWindow, userEdited: b.userEdited)
        let differences = BoxMatch.differences(start: b.print, now: now, nowText: text, sameElement: sameElement)
        let whitespaceOnly = b.print.text.flatMap { expected in text.map { expected != $0 && BoxText.same(expected, $0) } } ?? false
        let diagnostic = "\(failure.map { "failed " + $0.rawValue } ?? "matched"); differs \(differences.isEmpty ? "none" : differences.joined(separator: ",")); same element \(sameElement), window \(sameWindow), user edited \(b.userEdited); text expected \(b.print.text.map { String($0.utf16.count) } ?? "unreadable"), now \(text.map { String($0.utf16.count) } ?? "unreadable"), whitespace only \(whitespaceOnly)"
        if diagnostic != b.lastDiagnostic, failure != nil || !differences.isEmpty {
            Log.note("box check: " + diagnostic)
        }
        b.lastDiagnostic = diagnostic
        return failure == nil
    }

    /// The box you started in, even when the app has rebuilt it (web and Electron composers do after a key): the same
    /// window, place and kind, whatever its text now. An exact element match alone missed those (review of D-1297).
    private func sameBoxIgnoringText(_ b: StartBox, _ element: AXUIElement) -> Bool {
        if CFEqual(element, b.element) { return true }
        let now = Self.boxPrint(element, withText: false)
        let sameWindow = b.window.flatMap { old in Self.boxWindow(element).map { CFEqual(old, $0) } } ?? false
        return BoxMatch.failure(start: b.print, now: now, nowText: b.print.text, sameElement: false, sameWindow: sameWindow, userEdited: false) == nil
    }

    /// The box you started in and still its conversation. A chat app's one box shown for another conversation is
    /// another place: the whole dictation goes in there (D-1603).
    private func sameBoxAndConversation(_ b: StartBox, _ element: AXUIElement) -> Bool {
        sameBoxIgnoringText(b, element)
            && DictationEnding.sameConversation(start: b.print, now: Self.boxPrint(element, withText: false))
    }

    /// Live typing requires literal focus identity. Ending recovery can still recognize a rebuilt composer.
    private func isFocusedOnStartBox(_ start: StartBox) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == start.pid,
              let (element, pid) = Insert.focusedElement(), let originalWindow = start.window else { return false }
        return LiveFocusLock.matches(sameApp: pid == start.pid,
            sameWindow: Self.axElement(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute)
                .map { CFEqual($0, originalWindow) } == true,
            sameElement: CFEqual(element, start.element), sameConversation: {
                let now = Self.boxConversation(element, window: originalWindow)
                return DictationEnding.sameConversation(start: start.print, title: now.title, url: now.url)
            }())
    }

    private func isAt(_ b: StartBox) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == b.pid, let (now, _) = Insert.focusedElement() else {
            let diagnostic = "failed element; app or focus changed"
            if b.lastDiagnostic != diagnostic { Log.note("box check: " + diagnostic); b.lastDiagnostic = diagnostic }
            return false
        }
        return matches(b, now)
    }

    private func unchanged(_ b: StartBox) -> Bool { matches(b, b.element) }

    private struct WaitingWords {
        let text: String
        let long: Bool
        let early: EarlyWords?
        let requireFreshClick: Bool
        let preferPaste: Bool
        let exactPaste: Bool
        let armedAt: Double
        let expiresAt: Double
    }
    private var waitingWords: WaitingWords?
    private var waitingText: String? { waitingWords?.text }
    private var waitTimer: Timer?
    private var waitingCheckPending = false
    private var waitingRevision = 0
    private var waitingEscapePresses = EscapeTwice()
    private var waitingUnknown: (element: AXUIElement, pid: pid_t, click: Double, sampledAt: Double)?
    private let waitingFocusInterval = 0.05

    /// Words wait for a text box for up to ten minutes. The prompt is visible only briefly.
    private func holdForClick(_ text: String, long: Bool = false, early: EarlyWords? = nil, requireFreshClick: Bool = false,
                              preferPaste: Bool = false, exactPaste: Bool = false) {
        stopWaiting()
        let now = ProcessInfo.processInfo.systemUptime
        waitingWords = WaitingWords(text: text, long: long, early: early.flatMap { $0.isEmpty ? nil : $0 },
                                    requireFreshClick: requireFreshClick, preferPaste: preferPaste, exactPaste: exactPaste,
                                    armedAt: now, expiresAt: now + DictationEnding.waitSeconds)
        askWhereWordsGo()
        let revision = waitingRevision
        waitTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.waitingCheckPending else { return }
                self.queueWaitingCheck(revision: revision)
            }
        }
    }

    private func scheduleWaitingClickCheck(at click: Double, after delay: Double = FinishInBox.mouseSettle) {
        let revision = waitingRevision
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, OwnWindowClicks.shared.snapshot().userClickAt == click else { return }
            self.queueWaitingCheck(revision: revision)
        }
    }

    private func queueWaitingCheck(revision: Int) {
        guard !waitingCheckPending, waitingRevision == revision else { return }
        waitingCheckPending = true
        edits.enqueue {
            defer { self.waitingCheckPending = false }
            guard self.waitingRevision == revision else { return }
            await self.checkWaiting()
        }
    }

    private func checkWaiting() async {
        guard let waiting = waitingWords, session == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if now >= waiting.expiresAt {
            stopWaiting()
            Log.note("insert: nobody clicked a text box in 10 minutes, kept for paste")
            return
        }
        let text = waiting.text, long = waiting.long, early = waiting.early, preferPaste = waiting.preferPaste
        if early?.box?.sent == true {
            stopWaiting()
            keptAfterSend(early?.box, typed: early?.typed ?? "", checked: text)
            return
        }
        let lastClick = OwnWindowClicks.shared.snapshot().userClickAt
        let rawClick = lastClick.flatMap { $0 > waiting.armedAt ? $0 : nil }
        // Mouse-down is seen before the receiving app changes focus. Neither timer can deliver during that gap.
        if let rawClick, now - rawClick < FinishInBox.mouseSettle { return }
        let keyDownAgo = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
        let click = DictationEnding.freshClick(lastClick, armedAt: waiting.armedAt, now: now, keyDownAgo: keyDownAgo)
        guard !waiting.requireFreshClick || click != nil else { return }
        guard !Insert.ownWindowInFront, let front = NSWorkspace.shared.frontmostApplication else { waitingUnknown = nil; return }
        Insert.wakeElectron(pid: front.processIdentifier)
        guard let (element, pid) = Insert.focusedElement(), pid == front.processIdentifier else { waitingUnknown = nil; return }
        let browser = FocusGate.browsers.contains(front.bundleIdentifier ?? "")
        let focus = Insert.focus(of: element, inBrowser: browser)
        // An unclassified Electron box must survive two reads of the same element after the same click.
        var settled = false
        if focus.kind == .unknown, !browser, let click {
            if let prior = waitingUnknown, prior.pid == pid, CFEqual(prior.element, element), prior.click == click {
                settled = now - prior.sampledAt >= waitingFocusInterval
            } else {
                waitingUnknown = (element, pid, click, now)
                scheduleWaitingClickCheck(at: click, after: waitingFocusInterval)
            }
        } else { waitingUnknown = nil }
        guard DictationEnding.readyForWaitingWords(kind: focus.kind, inBrowser: browser, ownWindow: false,
            requireFreshClick: waiting.requireFreshClick, clickedSince: click != nil, settled: settled) else { return }
        let sameField = Insert.returnField()
        stopWaiting()
        let gen = delivery, enter = enterRevision, revision = waitingRevision
        let mine: () -> Bool = {
            self.session == nil && self.delivery == gen && self.enterRevision == enter && self.waitingRevision == revision
        }
        let aimed: () -> Bool = {
            mine() && OwnWindowClicks.shared.snapshot().userClickAt == lastClick
                && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
                && Insert.focusedElement().map { $0.1 == pid && CFEqual($0.0, element) } == true && sameField()
                && !DictationEnding.waitRefuses(kind: Insert.focus(of: element, inBrowser: browser).kind,
                                                inBrowser: browser, ownWindow: Insert.ownWindowInFront)
        }
        let typing: () -> Bool = { aimed() && early?.box?.sent != true }
        func waitAgain() {
            holdForClick(text, long: long, early: early, requireFreshClick: true, preferPaste: true,
                         exactPaste: waiting.exactPaste)
        }
        // Early words of this dictation may be in the box you clicked into (the box you started in, usually). They
        // are swapped or completed there, never typed a second time. Any other box takes the whole dictation.
        var words = text, appended = false
        if let early {
            switch await landOverEarlyWords(early, checked: text, long: long, still: aimed) {
            case .landed:
                guard mine() else { return }
                hud.flash("Pasted", ok: true)
                Log.note("insert: early words were in the box you clicked into, checked text swapped in there")
                Log.note("insert: pasted after a click into \(focus.role), true")
                return
            case .rest(let rest): words = rest; appended = true
            case .whole: break
            case .noBox:
                if mine() { waitAgain() }
                return
            case .sent:
                if mine() { keptAfterSend(early.box, typed: early.typed, checked: text) }
                return
            case .superseded:
                if mine() {
                    if early.box?.sent == true { keptAfterSend(early.box, typed: early.typed, checked: text) }
                    else if failedSwap == nil { waitAgain() }
                    else { keepForPaste(WordsLand.checkNote) }
                }
                return
            case .unconfirmed:
                if mine() { keepForPaste(WordsLand.checkNote) }
                Log.note("insert: pasted after a click into \(focus.role), false")
                return
            }
        }
        if long || preferPaste || !Self.canRetypeEnding(words) {
            if !waiting.exactPaste, let length = Insert.selectionLength(element), length > 0 {
                // Pasting must not replace a user selection. Give them another click to set the caret.
                if mine() { waitAgain() }
                return
            }
            let shape: Insert.PasteShape = waiting.exactPaste ? .exact : (appended ? .append : .whole)
            let r = await Insert.paste(words, shape: shape, while: {
                typing() && (waiting.exactPaste || (Insert.selectionLength(element) ?? 0) == 0)
            })
            guard mine() else { return }
            if r.landed { hud.flash("Pasted", ok: true) }
            else if early?.box?.sent == true { keptAfterSend(early?.box, typed: early?.typed ?? "", checked: text) }
            else if !r.posted { waitAgain() }
            else { keepForPaste(WordsLand.checkNote) }
            Log.note("insert: pasted after a click into \(focus.role), \(r.landed)")
            return
        }
        let ok = await Insert.finishingText(words, joining: appended ? gen : nil, while: typing)
        guard mine() else { return }
        if ok, Insert.unconfirmed { keepForPaste(WordsLand.checkNote) }
        else if ok { hud.flash("Pasted", ok: true) }
        else {
            switch WordsLand.notLanded(cancelled: false, newer: false, sendSeen: early?.box?.sent == true,
                                       leftNothing: Insert.finishLeftNothing, focus: Insert.focus().kind) {
            case .waitForClick:
                Log.note("insert: couldn't type after the click into \(focus.role), waiting for another click")
                waitAgain()
                return
            case .sendSeen: keptAfterSend(early?.box, typed: early?.typed ?? "", checked: text)
            // Typing, and the one paste where two reads allowed it, were tried and the box didn't confirm.
            default:
                keepForPaste(WordsLand.checkNote)
            }
        }
        Log.note("insert: pasted after a click into \(focus.role), \(ok)")
    }

    private func stopWaiting() {
        waitingRevision += 1
        waitTimer?.invalidate(); waitTimer = nil
        waitingWords = nil; waitingUnknown = nil; waitingEscapePresses = EscapeTwice()
        hud.stopAsking()
    }

    private func cancelWaiting() {
        guard waitingText != nil else { return }
        stopWaiting()
        Log.note("insert: Escape cancelled the wait, words kept for paste")
    }

    /// Copy and Throw away are available until the prompt times out or is dismissed.
    private func askWhereWordsGo() {
        hud.ask(DictationEnding.waitQuestion, yes: DictationEnding.copyButton, no: DictationEnding.throwAwayButton,
                for: DictationEnding.waitPromptSeconds) { [weak self] copy in
            self?.answerWaiting(copy: copy)
        }
    }

    /// Copy: the words go on the clipboard the way Paste last leaves them for Command-V (marked so clipboard managers
    /// can skip them). Throw away: typed nowhere. Either way the wait ends and Paste last and History keep them, as
    /// when the 10 minutes run out; nothing is removed.
    private func answerWaiting(copy: Bool) {
        guard let text = waitingText else { return }
        stopWaiting()
        if copy {
            let ok = PasteClipboardLoan(text) != nil
            if ok { hud.flash(DictationEnding.copiedNote, ok: true) }
            else { keepForPaste("Couldn't copy. Press ⌃⌥V to paste") }
            Log.note("insert: waiting words copied, \(ok)")
        } else {
            keepForPaste(DictationEnding.thrownAwayNote)
            Log.note("insert: waiting words thrown away, kept for paste")
        }
    }

    /// Puts back what this app paused, once. Not while a recording, or another dictation's writing, still holds the
    /// pause; the last one to finish puts it back. It listens first, and if a video or song is already playing (you
    /// pressed play yourself, or the Mac picked another tab), it presses nothing: the play/pause key is a switch, so
    /// a press then would pause that one or start a second video beside it. If it can't listen, it presses nothing
    /// either: a video left paused is better than a surprise.
    /// Puts the video back a second after you finish, not at once: press again within that second and it simply stays
    /// paused. Play at once then pause two seconds later didn't stick on Oct 25 (the video was still starting up).
    private func resumeMedia() {
        if !pausedMedia, !quitting { tidyMediaLooseEnds() }
        guard MediaGate.shouldResume(paused: pausedMedia, recordingAgain: session != nil || pendingStart != nil || writing > 0) else { return }
        if quitting { resumeNow(); return }
        resumeWork?.cancel()
        let pauseToken = mediaPause.generation
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.mediaPause.owns(pauseToken) else { return }
            self.resumeNow()
        }
        resumeWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: w)
    }
    private var resumeWork: DispatchWorkItem?
    /// How the held pause was made, so the video comes back the same way (the key, or the same Chrome tabs).
    private var pausedHow: Media.Paused = .key
    private var chromeHintShown = false
    private var chromeHint: String?

    /// Logs how Chrome answered a pause and, once a run, says how to let Voice pause the right tab when it couldn't.
    /// The hint waits for the video to come back, so it never covers the talking bar.
    private func chromeAnswer(_ outcome: BrowserMedia.Outcome?) {
        guard let outcome else { return }
        guard !chromeHintShown, outcome == .scriptsOff || outcome == .notAllowed else { return }
        chromeHintShown = true
        chromeHint = outcome == .scriptsOff
            ? "To pause the right video, turn on Chrome's View › Developer › Allow JavaScript from Apple Events"
            : "To pause the right video, allow Redpen Voice to control Chrome in Privacy & Security › Automation"
    }

    private func resumeNow() {
        resumeWork = nil
        if let hint = chromeHint, session == nil { chromeHint = nil; hud.flash(hint, for: 5) }
        guard MediaGate.shouldResume(paused: pausedMedia, recordingAgain: session != nil || pendingStart != nil || writing > 0) else { return }
        let pauseToken = mediaPause.generation
        // Quit seals the touched tabs before returning, even when an action is still in flight.
        if quitting { releaseMediaOnQuit(); return }
        // Do not search before a sent pause has answered. A later answer must not leave unreconciled marks.
        if let operation = browserPause, !operation.finished {
            operation.onSettled = { [weak self] in
                guard let self, self.mediaPause.owns(pauseToken) else { return }
                self.resumeMedia()
            }
            operation.stop()
            return
        }
        // An ask that paused nothing is not a hold: nothing to listen for, nothing to play.
        if case .chrome(_, let hold) = heldMedia, !hold.holds {
            dropEmptyChromeAsk(); tidyMediaLooseEnds(); return
        }
        // "Play again when I stop talking" off: pause only, so nothing ever starts by itself.
        guard config.resumeMedia ?? true else { releaseBrowserPause(play: false); Log.note("media: left paused, play again is off"); return }
        let players = Media.playingApps()
        guard !players.isEmpty else { releaseBrowserPause(play: true); return }
        let listened: @Sendable (Float?) -> Void = { peak in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.mediaPause.owns(pauseToken) else { return }
                let playing = MediaGate.isPlaying(peak: peak)
                if self.session != nil || self.pendingStart != nil || self.writing > 0 {
                    // A new press started while this listened: it takes the pause over and puts it back later.
                    if playing { self.pausedMedia = false }
                    Log.note("media: new press while resuming, \(playing ? "already playing" : "still paused")")
                } else if peak == nil {
                    self.releaseBrowserPause(play: false)
                    Log.note("media: not resumed, couldn't listen to [\(players.map(\.name).joined(separator: ", "))]")
                } else if MediaGate.shouldResume(paused: true, playingNow: playing) {
                    self.releaseBrowserPause(play: true)
                } else {
                    self.releaseBrowserPause(play: false)
                    Log.note("media: not resumed, already playing in [\(players.map(\.name).joined(separator: ", "))]")
                }
            }
        }
        // Chrome tabs paused by this app are played again by the page itself, which plays only the video it
        // marked and only if nothing in that tab is already playing. So when the sound check is busy, do not
        // wait in line behind it (2 to 5 s on Nov 11): play the marked tab now.
        if case .chrome = pausedHow {
            if !SoundTap.loudnessIfIdle(of: players.map(\.object), for: 0.2, done: listened) {
                releaseBrowserPause(play: true)
                Log.note("media: sound check busy, asked the marked Chrome tab directly")
            }
            return
        }
        SoundTap.loudness(of: players.map(\.object), for: 0.2, done: listened)
    }

    /// Quit seals an in-flight pause instead of waiting for its main-queue callback. The synchronous actions
    /// are bounded and touch only dispatched/inherited tabs, never every tab in Chrome.
    private func releaseMediaOnQuit() {
        browserPause?.onSettled = nil
        browserPause?.stop(cancelled: true)
        browserResume?.cancel()
        Media.resume(heldMedia, wait: true, play: config.resumeMedia ?? true, inheriting: browserInheritedTokens)
        pausedMedia = false
        Log.note("media: quit reconciliation finished")
    }

    /// One release pass ends a hold, whatever Chrome answers (Nov 13 2026). A tab that plays, answers empty
    /// (closed or replaced) or times out is finished with after its one try. While the pass runs, the hold
    /// shrinks to the tabs not reached yet, so a press that interrupts can take over only those. One log line
    /// per release, and "resumed" is logged only when something was played.
    private func releaseBrowserPause(play: Bool) {
        let how = heldMedia
        // The ask is let go here, so the hold it confirmed must be on record before it goes. A dictation that
        // ended before Chrome answered never stored it, and a press in the first moment of this pass would
        // otherwise find nothing held and leave the video paused.
        if case .chrome = how { pausedHow = how }
        browserPause = nil
        browserTakeover = nil
        let generation = mediaPause.generation
        let began = ProcessInfo.processInfo.systemUptime
        browserResume = Media.resume(how, play: play, inheriting: browserInheritedTokens, allowed: { [weak self] in
            guard let self, self.mediaPause.owns(generation), self.session == nil,
                  self.pendingStart == nil, self.writing == 0 else { return false }
            return true
        }, progress: { result in
            guard self.mediaPause.owns(generation), case .chrome(let token, let hold) = how else { return }
            self.pausedHow = .chrome(token: token, hold: hold.remaining(after: result))
        }, done: { result in
            if case .chrome(let token, let hold) = how {
                Log.note("media browser: release held=\(hold.held.count) played=\(result.resumed.count) cleared=\(result.cleared.count) dropped=\(result.unresolved.count) cancelled=\(result.cancelled) elapsed_ms=\(Log.ms(ProcessInfo.processInfo.systemUptime - began))")
                // A press cut the pass short: tabs that never answered the pause still get their one look later.
                if result.cancelled { self.mediaLooseEnds.add(token: token, tabs: hold.unanswered.filter(result.waiting.contains)) }
            } else if play, !result.cancelled { Log.note("media: resumed") }
            // A newer press owns its own pause. Otherwise the hold ends here.
            guard self.mediaPause.owns(generation) else { return }
            if case .chrome = how { self.pausedHow = .chrome(token: "", hold: .none) }
            self.pausedMedia = false; self.browserResume = nil
            self.tidyMediaLooseEnds()
        })
    }

    private func finishMicTail(owner: Int, seconds: TimeInterval) -> Recorder.Recording? {
        // A newer press can own the mic by the time this release tail finishes.
        guard micOwner == owner else {
            Log.note("audio: a new press started, its recording kept going")
            return nil
        }
        let audio = recorder.end()
        Log.note("audio: \(audio.frames) frames (\(String(format: "%.1f", Double(audio.frames) / 16000))s), peak \(String(format: "%.3f", audio.peak)), \(audio.liveFrames) live")
        if seconds >= 1, audio.liveFrames == 0, meeting == nil {
            recorder.recoverAfterEmptyRelease()
        } else {
            // A device move noticed during capture waits until its release tail is safely detached.
            remicIfDefaultMoved(reason: "input moved while talking")
        }
        return audio
    }

    private func showEmptyDictation(seconds: TimeInterval, audio: Recorder.Recording?) {
        if let audio, audio.liveFrames == 0, seconds >= 1 {
            hud.flash("Mic didn't hear you. Try again.", for: 2.5)
        } else if let audio, audio.frames == 0, seconds < TalkKeyState.tapLength {
            hud.hide()
        } else {
            let inputName = audio?.inputName ?? recorder.inputName
            hud.flash((audio?.peak ?? recorder.peak) < 0.005 ? "No sound from \(inputName)" : "Didn't catch that", for: 2.5)
        }
    }

    private func end(at releasedUptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        Log.note("ending stop handler: mono_ms=\(Log.ms(ProcessInfo.processInfo.systemUptime))")
        StartTrace.note(.stopHandler, gesture: keys.gestureID, capture: keys.captureID)
        if let capture = pendingStart {
            capture.confirmed = true
            capture.releasedUptime = capture.releasedUptime ?? releasedUptime
            deliveries.confirm()
            activateIfReady(capture)
            return
        }
        guard let s = session else { return }
        escapePresses = nil
        deliveries.confirm()
        interruptedDrafting = nil
        session = nil
        browserPause?.stop()
        let seconds = Date().timeIntervalSince(startedAt)
        let micSeconds = max(0, releasedUptime - pressedUptime)
        // A long talk (D-1023): its words go in with one paste and a held Enter waits for them.
        let long = LongTalk.isLong(seconds: seconds)
        // Writing, until the words are in (D-972): beside it, all your words go in now when typing had stopped, or
        // your newest words when they were on the bar.
        hud.writing(long ? LongTalk.writingNote(seconds: seconds)
                    : hud.isTypingStopped ? TalkingWords.writingAfterStop : onBar ? TalkingWords.tail(barText) : "")
        if config.sounds { NSSound(named: "Tink")?.play() }
        let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
        let owner = press
        let gen = delivery
        let live = liveTyping  // record survives any suspended edit and a newer recording
        let myDrafting = drafting
        finishingDrafting = myDrafting
        let box = startBox
        let targetUncertain = startTargetUncertain
        writing += 1
        lastEndingGen = gen
        lastEndingLong = (long, seconds)
        refreshEnterArm()
        let releasedAt = Date()
        let liveWordsLease = liveWordsDictation
        liveWordsDictation = nil
        let handsFree = wasHandsFree
        wasHandsFree = false
        myDrafting?.handsFree = handsFree
        // The engine this dictation started with, for its day's numbers, even if Settings changes it before it's written.
        let engineName = sessionEngine
        let endingEnterRevision = enterRevision
        Task { [weak self] in
            defer { liveWordsLease?.end() }
            guard let self else { return }
            let tailStarted = ProcessInfo.processInfo.systemUptime
            await s.waitForReleaseTail()
            let tailWait = Log.ms(ProcessInfo.processInfo.systemUptime - tailStarted)
            let audio = self.finishMicTail(owner: owner, seconds: micSeconds)
            Log.note("ending tail wait: ms=\(tailWait)")
            var raw = ""
            let f0 = Date()
            do { raw = try await s.finish() } catch { Log.note("finish failed: \(error.localizedDescription)") }
            let engineMs = Log.ms(Date().timeIntervalSince(f0))
            self.learnVoice(from: s)
            let t0 = Date()
            raw = self.names.apply(raw)
            var cleaned: String? = nil
            if self.config.mode == "rewrite", !raw.isEmpty { cleaned = await Cleanup.run(raw) }
            if self.config.mode == "noUms", !raw.isEmpty { let s = Fillers.strip(raw); if s != raw { cleaned = s } }
            let text = cleaned ?? raw
            // Neither a network reply, a pending tap nor an older paste's quiet window owns the edit queue.
            while true {
                while self.deliveries.waitForTap(after: gen) > 0 {
                    try? await Task.sleep(for: .seconds(self.deliveries.waitForTap(after: gen)))
                }
                let pasteDeadline = Date().addingTimeInterval(2)
                while long, Insert.pasteBusy, self.delivery == gen, Date() < pasteDeadline {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                var retryTap = false
                await self.edits.enqueue {
                    // A tap can begin while this ending waits behind a real edit. Re-enter outside the queue.
                    guard self.deliveries.waitForTap(after: gen) <= 0 else { retryTap = true; return }
                    let typedLive = live.typed
                    let leftover = live.leftover
                    let typedText = live.text
                    let draftHandled = myDrafting.map { $0.typedAny || $0.deliveryUncertain } ?? false
                    // A mode change during dictation can leave live words in the box before Tidy runs.
                    // Keep the full result for recovery before either draft ending can edit the box.
                    let holdFormattedEnding = (draftHandled || typedLive > 0) && !Self.canRetypeEnding(text)
                    var rest = text
                    if typedLive > 0, !holdFormattedEnding {
                        let r = self.names.apply(s.written.dropFirst(typedLive).joined(separator: " "))
                        let more = self.config.mode == "noUms" ? Fillers.strip(r) : r
                        rest = [leftover, more].filter { !$0.isEmpty }.joined(separator: leftover.hasSuffix(" ") ? "" : " ")
                    }
                    var newer = self.delivery != gen || self.enterRevision != endingEnterRevision
                    var inserted = false
                    var deliveryVerified = true
                    var deliveryUncertain = false
                    // Where the words go is decided now, at the end (D-965): the box the cursor is in, whichever app.
                    // `whole`: the whole checked dictation goes there; `takeBack` then takes this dictation's typed words
                    // back out of the box you started in, once the words are in or waiting.
                    var whole = false
                    var takeBack: (() async -> Bool)?
                    var earlyWordsStayed = false
                    // The box which may already have words from this dictation, including an uncertain draft.
                    var typedBox: StartBox? = typedText.isEmpty ? nil : box
                    // Fast draft, Whisper checks: the drafts are already in the box; Whisper's ending replaces them there, or
                    // the whole checked dictation goes where you are.
                    if let d = myDrafting, draftHandled, !holdFormattedEnding, !newer {
                        switch long ? await self.finishLongDrafts(d, s, text: text, released: releasedAt, gen: gen)
                                    : await self.finishDrafts(d, s, text: text, released: releasedAt) {
                        case .landed: inserted = true
                        case .uncertain: deliveryUncertain = true
                        case .kept: break
                        case .deliver(let back):
                            whole = true; rest = text
                            // Include uncertain delivery even without a confirmed run, so returning to A cannot duplicate it.
                            typedBox = d.startBox
                            earlyWordsStayed = !back
                            if back, let b = d.box, let start = d.startBox {
                                let typed = d.runs.map(\.text).joined()
                                takeBack = { await self.takeBackTyped(typed, from: b.element, start: start) }
                            }
                        }
                    }
                    newer = self.delivery != gen || self.enterRevision != endingEnterRevision
                    if self.finishingDrafting === myDrafting { self.finishingDrafting = nil }
                    // Live typing put pieces into the box you started in. Still there as Voice left it: the rest follows them.
                    // Moved away (D-1297): the whole dictation goes where you are; take pieces back only from an unchanged box.
                    // A send seen in the first box (D-998, D-1603): nothing is typed again. A newer dictation has begun: nowhere either.
                    // Paste last has the checked text in every case.
                    // Missing/stale protection must never turn into an unguarded send to a new composer.
                    // Keep the complete result in lastSaid/History below, without discarding the opening audio.
                    // An unchecked start box only matters if words went into it early. Nothing typed yet: the words go
                    // where you are when you finish, under the normal ending rules (D-1565).
                    // Words typed early into an unchecked box (D-1603): only Enter seen going out while you talked
                    // keeps the dictation out. A box that reads empty is not a send seen.
                    let typedEarly = draftHandled || typedLive > 0
                    let earlyTyped = myDrafting?.runs.map(\.text).joined() ?? ""
                    let heldAfterUncheckedSend = targetUncertain && !(self.firstRun?.isOpen == true && Insert.ownWindowInFront)
                        && DictationEnding.holdsUncheckedStart(typedEarly: typedEarly, enterSeen: self.uncheckedSendDelivery == gen)
                    var kept = holdFormattedEnding || heldAfterUncheckedSend
                    if targetUncertain, !kept, !text.isEmpty { Log.note("insert: start box unchecked, no send seen, the words go where you are") }
                    if kept, !newer, !text.isEmpty {
                        self.keepForPaste(holdFormattedEnding ? WordsLand.checkNote : DictationEnding.changedNote)
                        Log.note(holdFormattedEnding ? "insert: formatted ending with live words, kept for Paste last"
                            : "insert: unchecked start box and a send was seen, kept for Paste last")
                    }
                    if !draftHandled, !holdFormattedEnding, !text.isEmpty, typedLive > 0, let b = box, !self.isAt(b) {
                        if !newer {
                            let asLeft = self.unchanged(b)
                            switch DictationEnding.plan(typedInStartBox: !typedText.isEmpty, startBoxAsLeft: asLeft, inStartBox: false,
                                                       sent: !asLeft && self.sendSeen(b)) {
                            case .keep:
                                // Enter or a send was seen going into the box the pieces were typed in.
                                kept = true
                                self.keptAfterSend(b, typed: typedText, checked: text)
                            case .takeBackThenDeliver:
                                whole = true; rest = text; typedBox = b
                                takeBack = { await self.takeBackTyped(typedText, from: b.element, start: b) }
                                Log.note("insert: away from the box you started in, the whole dictation goes where you are")
                            case .deliver, .inPlace:
                                // Changed or unconfirmed: deliver once here, leave unsafe early words in the first box.
                                whole = true; rest = text
                                if !typedText.isEmpty { typedBox = b; earlyWordsStayed = true }
                                Log.note("insert: away from the box you started in, the whole dictation goes where you are")
                            }
                        }
                    }
                    newer = self.delivery != gen || self.enterRevision != endingEnterRevision
                    if (draftHandled && !whole) || kept {}
                    else if text.isEmpty, newer { Log.note("no words, a new press began") }
                    else if text.isEmpty { self.showEmptyDictation(seconds: micSeconds, audio: audio) }
                    else if self.firstRun?.isOpen == true, Insert.ownWindowInFront {
                        // Said into the first window: the practice sentence goes straight into it.
                        self.firstRun?.practiced(text); inserted = true; if !newer { self.hud.hide() }
                        Log.note("first run: practice sentence, \(text.split(separator: " ").count) words")
                    }
                    else {
                        // The words go where your cursor is now, whichever app that is (D-1603). If it isn't in a text
                        // box (a web page, a video, a list), nothing is typed there: the words wait for you to click
                        // into one. Early words of this dictation may be in the box the cursor is in: the box you
                        // started in (edited, emptied or rebuilt), or a box Voice never got to check. They are
                        // swapped or completed there, never typed a second time. Another conversation in the same
                        // box is another place, and takes the whole dictation. Only a send Voice saw holds the words.
                        var back: EarlyWordsLanding?
                        var joinRest = false
                        let earlyWords = typedText.isEmpty ? earlyTyped : typedText
                        // Where this dictation's early words may be, for now and for a click later.
                        let early: EarlyWords? = whole ? EarlyWords(typed: earlyWords, late: myDrafting?.lateDraft?.insertion.text ?? "",
                            box: typedBox, element: typedBox == nil ? myDrafting?.box?.element : nil, pid: myDrafting?.box?.pid ?? 0) : nil
                        let waitingEarly = early ?? typedBox.map { EarlyWords(typed: earlyWords, box: $0) }
                        let waitingWords = waitingEarly?.isEmpty == false ? text : (whole ? text : rest)
                        // Only a newer press or Escape ends this ending.
                        let mine: () -> Bool = { self.delivery == gen && self.enterRevision == endingEnterRevision && !s.isCancelled }
                        if let early, !early.isEmpty, !rest.isEmpty, !newer,
                           DictationEnding.typesNow(kind: Insert.focus().kind, ownWindow: Insert.ownWindowInFront),
                           let (now, nowPid) = Insert.focusedElement() {
                            let inFirst = self.isIn(early, now, pid: nowPid)
                            back = await self.landOverEarlyWords(early, checked: text, long: long, still: mine)
                            newer = self.delivery != gen || self.enterRevision != endingEnterRevision
                            if inFirst { earlyWordsStayed = false; takeBack = nil }
                            if case .rest(let after) = back { rest = after; joinRest = true }
                        }
                        let focus = Insert.focus()
                        var noBox = !DictationEnding.typesNow(kind: focus.kind, ownWindow: Insert.ownWindowInFront)
                        if case .noBox = back { noBox = true }
                        if rest.isEmpty {
                            // Everything already went in live. A page/control now in focus must not leave Writing up.
                            inserted = true
                            if !newer {
                                self.hud.hide(handsFree: handsFree)
                            }
                        } else if newer {
                            // A newer press began, or a held Enter went out before the words were in.
                            Log.note("insert: delivery superseded, kept for paste")
                        } else if case .landed = back {
                            // The checked text replaced the early words where they were.
                            inserted = true
                            self.fixWatch.watch(text)
                            // Found in a box Voice didn't know as the first one: the first box gives its copy back.
                            if let takeBack { _ = await takeBack() }
                            self.hud.hide(handsFree: handsFree)
                            Log.note("insert: early words were in the box you finished in, checked text swapped in there")
                        } else if typedBox?.sent == true || back == .sent {
                            // Enter or a send was seen going into the box the early words were in (D-998).
                            self.keptAfterSend(typedBox, typed: earlyWords, checked: text)
                        } else if s.isCancelled || back == .superseded {
                            Log.note("insert: thrown away while the words were going in, kept for paste")
                        } else if case .unconfirmed = back {
                            // Voice's own swap stopped partway and couldn't be finished or told from a read.
                            deliveryUncertain = true
                            self.keepForPaste(WordsLand.checkNote)
                            Log.note("insert: the box couldn't be confirmed after Voice's fix, kept for paste")
                        } else if noBox {
                            // Not in a text box: the words wait for a click into one. Early words left in the first
                            // box wait with them, so a click back into that box completes them there, never twice.
                            Log.note("insert: cursor not in a text box (\(focus.role)), waiting for a click")
                            self.holdForClick(waitingWords, long: long, early: waitingEarly, requireFreshClick: true)
                            if let takeBack { _ = await takeBack() }
                        } else {
                            let appended = (typedLive > 0 && !whole) || joinRest
                            let typing: () -> Bool = { mine() && typedBox?.sent != true }
                            // A long talk's words go in with one paste (D-1023), after the pieces typed live or as the whole.
                            var longPaste = Insert.PasteResult(landed: false, copied: false)
                            let originalElement = Insert.focusedElement()?.0
                            if long {
                                longPaste = await Insert.paste(rest, shape: appended ? .append : .whole, while: typing)
                                inserted = longPaste.landed
                                deliveryUncertain = longPaste.posted && !longPaste.landed
                                // Take back can't remove the pieces typed live together with this paste: nothing rather than half.
                                if appended { Insert.forgetLast() }
                            }
                            else {
                                inserted = await Insert.finishingText(rest, joining: appended ? gen : nil, while: typing)
                                deliveryVerified = Insert.finishVerified
                                deliveryUncertain = !deliveryVerified && Insert.finishUncertain
                            }
                            newer = self.delivery != gen || self.enterRevision != endingEnterRevision
                            // The words were seen where you are: only now do the typed words leave the first box.
                            if inserted, !Insert.unconfirmed, let takeBack { earlyWordsStayed = !(await takeBack()) }
                            if inserted, !newer, let target = (long ? nil : Insert.lastEdit?.element) ?? originalElement,
                               Insert.focusedElement().map({ CFEqual($0.0, target) }) == true { self.fixWatch.watch(text) }
                            if inserted, !newer, draftHandled == false, !s.hadMedia { self.pointOutWords(text, audio: s.recorded, gen: gen) }
                            if inserted {
                                if newer {}
                                else if Insert.unconfirmed { self.keepForPaste(WordsLand.checkNote) }
                                else if earlyWordsStayed { self.hud.flash(DictationEnding.earlyWordsNote, for: 3.5) }
                                else { self.hud.hide(handsFree: handsFree) }
                            } else if long {
                                if newer { Log.note("insert: delivery superseded, kept for paste") }
                                else if typedBox?.sent == true { self.keptAfterSend(typedBox, typed: earlyWords, checked: text) }
                                else if s.isCancelled { Log.note("insert: thrown away while the words were going in, kept for paste") }
                                else if !longPaste.posted {
                                    Log.note("insert: paste not posted (\(focus.role)), waiting for a fresh click")
                                    self.holdForClick(waitingWords, long: true, early: waitingEarly, requireFreshClick: true)
                                }
                                else {
                                    self.keepForPaste(WordsLand.recoveryNote(leftNothing: !longPaste.posted,
                                                                            whole: !appended, copiedRemainder: longPaste.copied))
                                }
                            } else {
                                self.settleNotLanded(checked: text, waiting: waitingWords, early: waitingEarly, long: false,
                                                     newer: newer, cancelled: s.isCancelled)
                            }
                            Log.note("insert: focus \(focus.role), \(focus.kind.rawValue)")
                        }
                    }
                    if typedLive > 0 { Log.note("live: \(typedLive) of \(s.written.count) pieces typed while talking") }
                    newer = self.delivery != gen || self.enterRevision != endingEnterRevision
                    if s.endingLost, !newer, !self.pasteNotice { self.hud.flash("The last few words didn't come through. Say them again.", for: 3.5) }
                    // A press that caught no words (a stray tap, a shortcut) leaves no history entry: 163 of 553 were empty.
                    let entry: Entry?
                    if text.isEmpty { entry = nil }
                    else {
                        entry = Entry(raw: raw, cleaned: cleaned, seconds: seconds, app: app, inserted: deliveryUncertain ? nil : inserted)
                        self.lastSaid = entry
                        self.pendingLastSaid = entry
                    }
                    self.settleEarlyEnterNotice(gen: gen, revision: endingEnterRevision, hasWords: entry != nil, cancelled: s.isCancelled)
                    // Pre-roll can still contain words even when this press got no live samples.
                    if inserted, !newer, !text.isEmpty, micSeconds >= 1, audio?.liveFrames == 0 {
                        self.showEmptyDictation(seconds: micSeconds, audio: audio)
                    }
                    // A long talk whose last words didn't come through hasn't every word in (D-1023).
                    let enter = self.finishEnter(gen: gen, wordsIn: inserted && deliveryVerified && !s.endingLost && !newer && !text.isEmpty, checked: text)
                    self.writing -= 1
                    self.refreshEnterArm()
                    let words = raw.split(separator: " ").count
                    let learningAudio = words > 0 && ["whisper", "parakeet", "live"].contains(self.config.engine) ? s.recorded : []
                    let shouldSuggest = !newer && entry != nil && !s.endingLost
                    let policy = (history: self.config.historyKeep == "none" ? nil : self.historyClearRevision,
                                  stats: self.statsResetRevision, suggestions: self.config.suggestWords != false)
                    self.endingBookkeeping.enqueue(after: enter) {
                        await self.saveEnding(entry, engine: engineName, audio: learningAudio, words: words, policy: policy)
                        if shouldSuggest, self.delivery == gen { self.scheduleWordSuggestion(gen: gen) }
                    } onFinished: { self.replyIfQuitDone() }
                    Log.note("dictation \(Log.int(seconds))s, \(words) words, write \(Log.ms(Date().timeIntervalSince(t0)))ms, engine \(engineMs)ms, key up to done \(Log.ms(Date().timeIntervalSince(releasedAt)))ms, into \(app), inserted \(deliveryUncertain ? "uncertain" : String(inserted))")
                    self.resumeMedia()
                }.value
                if !retryTap { break }
            }
        }
    }

    private func saveEnding(_ entry: Entry?, engine: String, audio: [Float], words: Int,
                            policy: (history: Int?, stats: Int, suggestions: Bool)) async {
        let started = ProcessInfo.processInfo.systemUptime
        if !audio.isEmpty {
            let profile = talk
            let url = Self.talkURL
            talk = await Task.detached(priority: .utility) {
                var updated = profile
                updated.add(audio, words: words)
                updated.save(url)
                return updated
            }.value
        }
        if let entry {
            // An older save cannot restore history or counts the user cleared while it was queued.
            let keep = policy.history == historyClearRevision ? config.historyKeep ?? "all" : "none"
            Dictations.record(entry, keep: keep, history: history, stats: stats, engine: engine,
                              countStats: policy.stats == statsResetRevision)
            if keep != "none", policy.suggestions, config.suggestWords != false {
                wordSuggestions.observe(entry.text, names: Names(text: Config.loadNames()), keep: keep, date: entry.date)
            }
            if pendingLastSaid == entry { pendingLastSaid = nil }
        }
        Log.note("ending bookkeeping: ms=\(Log.ms(ProcessInfo.processInfo.systemUptime - started))")
        refreshMenu()
    }

    // MARK: Menu

    private func scheduleWordSuggestion(gen: Int) {
        suggestionWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.session == nil, self.writing == 0, self.testFile == nil, !self.quitting,
                  self.delivery == gen, self.config.suggestWords ?? true, self.config.historyKeep != "none",
                  let word = self.wordSuggestions.next(names: Names(text: Config.loadNames())) else { return }
            if self.hud.suggest(word, action: { [weak self] add in
                guard let self, self.session == nil, self.writing == 0, self.config.suggestWords ?? true,
                      self.config.historyKeep != "none" else { return }
                if add {
                    guard Config.addName(word) else { self.hud.flash("Couldn't save the word. Try Edit list in Settings.", for: 3); return }
                    self.names = Names(text: Config.loadNames()); Insert.keepNames = Set(self.names.spellings)
                    self.settings?.model.objectWillChange.send()
                    Log.note("words: added a suggested word")
                }
                self.wordSuggestions.dismiss(word)
            }) { self.wordSuggestions.offered() }
        }
        suggestionWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5, execute: work)
    }

    /// The saved appearance is shared by native windows, the menu and the talking bar.
    static func applyAppearance(_ c: Config) {
        VoiceAppearance.apply(c.appearance)
    }

    private func setUpPanel() {
        hud.onStart = { [weak self] in self?.keys.startFromBar() }
        hud.onFinish = { [weak self] in self?.keys.stopFromEnter(); self?.end() }
        hud.onCancel = { [weak self] in self?.discard() }
        hud.onPaste = { [weak self] in self?.pasteLastNow() }
        hud.onWaitingEscape = { [weak self] in self?.cancelWaiting() }
        hud.onNotes = { [weak self] in self?.openMeetingNotes() }
        hud.onSettings = { [weak self] in self?.openSettings() }
        hud.onDismissPopup = { [weak self] in
            guard let self, self.panel.isShown else { return false }
            self.panel.close(); return true
        }
        hud.menuAvailability = { [weak self] in
            guard let self else { return (false, false, false) }
            let recording = self.session != nil || self.pendingStart != nil
            return (recording, recording, self.history.lastSpoken() != nil || self.lastSaid != nil)
        }
        hud.onKeepBarOnScreen = { [weak self] on in
            guard let self else { return }
            var saved = Config.load(); saved.keepBarOnScreen = on; saved.save()
            self.config.keepBarOnScreen = on; self.syncSettings()
        }
        hud.onSmallTalkingBar = { [weak self] small in
            guard let self else { return }
            var saved = Config.load(); saved.smallTalkingBar = small; saved.save()
            self.config.smallTalkingBar = small
        }
        hud.smallTalkingBar = config.smallTalkingBar ?? false
        hud.keepBarOnScreen = config.keepBarOnScreen ?? false
        hud.talkKey = talkKeyName
        hud.style = config.levelLook == "off" ? "pen" : config.levelLook
        hud.rest()
        Ink.registerFonts()
        panel.behavior = .transient
        panel.animates = false
        let host = NSHostingController(rootView: MenuPanel(model: menu))
        host.sizingOptions = [.preferredContentSize]
        panel.contentViewController = host
        menu.setMode = { [weak self] m in self?.setMode(m) }
        menu.paste = { [weak self] in self?.fromPanel { $0.pasteLastNow() } }
        menu.history = { [weak self] in self?.panel.close(); self?.openHistory() }
        menu.stats = { [weak self] in self?.panel.close(); self?.openStats() }
        menu.takeBack = { [weak self] in self?.fromPanel { $0.takeBack() } }
        menu.show = { [weak self] in self?.panel.close(); self?.showLast() }
        menu.file = { [weak self] in self?.panel.close(); self?.transcribeAFile() }
        menu.test = { [weak self] in self?.panel.close(); self?.toggleTestRecording() }
        menu.words = { [weak self] in self?.panel.close(); self?.editNames() }
        menu.settings = { [weak self] in self?.panel.close(); self?.openSettings() }
        menu.updates = { [weak self] in self?.panel.close(); Updates.shared.checkNow() }
        menu.meeting = { [weak self] in self?.panel.close(); self?.toggleMeeting() }
        menu.pauseMeeting = { [weak self] in self?.panel.close(); self?.togglePause() }
        menu.copyNotice = { [weak self] in self?.panel.close(); self?.copyNotice() }
        menu.unfinished = { [weak self] in self?.panel.close(); self?.offerUnfinishedMeetings(asked: true) }
        menu.nameVoices = { [weak self] in self?.panel.close(); self?.nameVoices() }
        menu.openNotes = { [weak self] in self?.panel.close(); self?.openMeetingNotes() }
        menu.writeNotesAgain = { [weak self] in
            guard let self, let file = self.lastNotes else { return }
            self.panel.close()
            if self.afterCall.show(file) { self.writeNotesAgain(file) }
            else { self.hud.flash(MeetingNotesRetry.Outcome.fileUnavailable.message, for: 3.5) }
        }
        menu.report = { [weak self] in self?.panel.close(); self?.openReport() }
        refreshMenu()
    }

    @objc private func togglePanel() {
        if panel.isShown { panel.close(); return }
        guard let button = status.button else { return }
        let front = NSWorkspace.shared.frontmostApplication
        panelOrigin = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? panelOrigin : front
        refreshMenu()
        // Sized to its content before it opens, so the top is never cut off.
        if let v = panel.contentViewController?.view { v.layoutSubtreeIfNeeded(); panel.contentSize = v.fittingSize }
        panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        panel.contentViewController?.view.window?.makeKey()
    }

    /// Closes the panel, hands focus back to the app you were in, then acts there.
    private func fromPanel(_ act: @escaping (AppDelegate) -> Void) {
        panel.close()
        panelOrigin?.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in if let self { act(self) } }
    }

    private func refreshMenu() {
        menu.state = menuState()
        if let m = statsWindow?.model { m.typing = config.typingSpeed; m.reload() }
        // Settings' "saved so far" line reads the counts when it draws.
        settings?.model.objectWillChange.send()
    }

    private func menuState() -> MenuState {
        var m = MenuState()
        switch engine.state {
        case .ready: m.ready = true; m.status = "Ready"
        case .checking: m.status = "Getting ready"
        case .downloading(let p): m.status = "Downloading \(p)%"
        case .unsupported: m.status = "Not available"
        case .failed: m.status = "Engine failed"
        }
        m.engine = ["whisper": "Most accurate (Whisper)", "parakeet": "Fast", "live": "Instant"][config.engine] ?? "Mac built-in"
        m.mic = recorder.inputName
        m.update = Updates.shared.waiting
        let fnTalks = config.talkKeyChoice == "fn" || config.talkKeyChoice == "fnOrOption"
        m.warning = fnTalks ? FnKey.problem.map { "\($0). Set “Press 🌐 key to” to Do Nothing in Keyboard settings." } : nil
        m.talk = talk.summary ?? (talk.dictations > 0 ? "Learning how you talk: \(min(talk.dictations, TalkProfile.learnAfter)) of \(TalkProfile.learnAfter) dictations" : "")
        m.keyLine = "Hold \(keyNames) to talk." + ((config.doubleTap ?? true) ? " Tap twice to keep talking." : "")
        let all = history.all()
        let today = Stats.today(stats.days, typing: config.typingSpeed), total = Stats.score(stats.days, typing: config.typingSpeed)
        m.todayWords = today.words; m.todayWPM = today.wordsPerMinute; m.todaySaved = today.minutesSaved
        m.totalWords = total.words; m.totalSaved = total.minutesSaved
        m.mode = config.mode
        m.last = (pendingLastSaid ?? all.last ?? lastSaid).map(\.text)
        m.canTakeBack = Insert.last != nil
        m.testing = testFile != nil
        m.meetingStarted = meeting?.started
        m.meetingPaused = meeting?.isPaused ?? false
        m.notesStatus = notesStatus
        m.needsNotes = lastNotes.flatMap { try? String(contentsOf: $0, encoding: .utf8) }.map { Meeting.needsNotes(inFile: $0) } ?? false
        m.nameVoices = config.roomVoices == true
        m.unfinished = notesWorking == nil ? MeetingNotes.unfinished(except: meeting?.folder).filter { !notesQueue.contains($0) }.count : 0
        return m
    }

    private var keyNames: String {
        HoldKey.keys(for: config.talkKeyChoice).map(\.name).joined(separator: " or ")
    }

    private func setMode(_ mode: String) {
        config.mode = mode
        config.save(); settings?.model.config = config; refreshMenu()
    }

    /// Control-Option-V: the last dictation again, at the cursor.
    private func pasteLastNow(triggerKey: CGKeyCode? = nil) {
        dismissPasteNotice()
        guard session == nil, let e = pendingLastSaid ?? history.lastSpoken() ?? lastSaid else { hud.flash("Nothing to paste yet"); return }
        stopWaiting()
        deliveries.supersede()  // a dictation still being written won't start its own wait after this
        let gen = delivery
        edits.enqueue { [weak self] in
            guard let self, self.session == nil, self.delivery == gen else { return }
            let focus = Insert.focus()
            let browser = FocusGate.browsers.contains(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "")
            guard !DictationEnding.waitRefuses(kind: focus.kind, inBrowser: browser, ownWindow: Insert.ownWindowInFront) else {
                self.holdForClick(e.text, requireFreshClick: true, preferPaste: true, exactPaste: true)
                Log.note("paste last: cursor not in a text box (\(focus.role)), waiting for a click")
                return
            }
            if Insert.pasteBusy { self.hud.flash("Still pasting. Press ⌃⌥V again in a second", for: 2); return }
            let result = await Insert.paste(e.text, triggerKey: triggerKey,
                                            while: { self.session == nil && self.delivery == gen })
            guard self.session == nil, self.delivery == gen else { return }
            if result.landed { self.hud.flash("Pasted", ok: true) }
            else { self.keepForPaste(result.copied ? "Paste not confirmed. Text copied. Press ⌘V"
                                                    : "Paste not confirmed. Try ⌃⌥V again") }
            Log.note("paste last: \(result.landed)")
        }
    }

    nonisolated static func canRetypeEnding(_ text: String) -> Bool {
        !text.contains(where: \.isNewline)
    }

    /// Point out words to check (D-817 test): a second engine hears the same audio after the words went in, so nothing
    /// waits. Only a "not", a number, a name or the first or last three words, heard differently, is shown.
    private func pointOutWords(_ text: String, audio: [Float], gen: Int) {
        riskSwap = nil
        // RiskyWords builds a replacement by joining words with spaces, losing any line breaks.
        guard Self.canRetypeEnding(text), config.engine == "whisper", config.riskMarks == true,
              let (element, _) = Insert.focusedElement(), let typed = Insert.last?.text, Self.canRetypeEnding(typed) else { return }
        Task { [weak self] in
            guard let self, let other = await self.engine.otherHearing(audio) else { return }
            // A newer dictation since: this one's check is dropped, so it can't mark or count the new one.
            guard self.delivery == gen, self.session == nil else { return }
            let marks = RiskyWords.find(final: text, other: self.names.apply(other), names: Set(self.names.spellings))
            self.fixWatch.marked = Set(marks.flatMap { $0.heard.lowercased().split(separator: " ").map(String.init) })
            guard let m = marks.first else { Log.note("risk: nothing to check"); return }
            self.riskSwap = (m.swapped, gen, element, typed)
            self.hud.flash("Check “\(m.heard)”, also heard “\(m.other)”. ⌃⌥S swaps", for: 4)
            Log.note("risk: \(marks.count) to check (\(marks.map(\.kind).joined(separator: ", ")))")
        }
    }

    /// ⌃⌥S: the last dictation out, the other hearing in, only while it is still the last thing typed.
    private func swapRisky() async {
        guard session == nil, let r = riskSwap, r.gen == delivery,
              Self.canRetypeEnding(r.typed), Self.canRetypeEnding(r.swapped) else { hud.flash("Nothing to swap"); return }
        // Only in the very box, and only when it can be read and still ends with what went in: never a blind delete.
        let typed = r.typed.trimmingCharacters(in: .whitespaces)
        guard let (now, _) = Insert.focusedElement(), CFEqual(now, r.element), let v = Insert.value(now),
              v.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(typed) else {
            hud.flash("Can't swap here. Press ⌃⌥Z, then ⌃⌥V", for: 2.5); Log.note("risk swap: box changed, not swapped"); return
        }
        riskSwap = nil
        if let why = await Insert.undoLast() { hud.flash(why, for: 2.5); Log.note("risk swap: \(why)"); return }
        guard session == nil, delivery == r.gen else { return }
        let ok = await Insert.text(r.swapped, while: { self.session == nil && self.delivery == r.gen })
        hud.flash(ok ? "Swapped" : "Couldn't type it. Press ⌃⌥V to paste", ok: ok, for: ok ? 1.0 : 2.5)
        Log.note("risk swap: \(ok)")
    }

    private func updateSwapKey() {
        if config.riskMarks == true, config.engine == "whisper" {
            if swapKey == nil { swapKey = Shortcut(id: 3, keyCode: kVK_ANSI_S, name: "Control-Option-S") { [weak self] in if let self { self.edits.enqueue { await self.swapRisky() } } } }
        } else { swapKey = nil }
    }

    /// Control-Option-Z: takes the last dictation back out, only when it is provably still the last thing typed.
    @objc private func takeBack() {
        guard session == nil else { return }
        edits.enqueue {
            guard self.session == nil else { return }
            let why = await Insert.undoLast()
            self.hud.flash(why ?? "Taken back", ok: why == nil, for: why == nil ? 1.0 : 2.5)
            Log.note("take back: \(why ?? "done")")
        }
    }

    /// Any audio or video file to text, saved beside the file and opened. Same engine, same raw words.
    @objc private func transcribeAFile() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .movie, .audiovisualContent]
        panel.message = "Pick a recording to turn into text"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        hud.show("Transcribing…", level: false)
        Task { [weak self] in
            guard let self else { return }
            do {
                let audio = try await FileAudio.readable(url)
                defer { if audio != url { try? FileManager.default.removeItem(at: audio) } }
                let text = self.names.apply(try await self.engine.transcribeFile(audio, config: self.config))
                let name = url.deletingPathExtension().lastPathComponent + " transcript.txt"
                var out = url.deletingLastPathComponent().appendingPathComponent(name)
                if !FileManager.default.isWritableFile(atPath: out.deletingLastPathComponent().path) {
                    out = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop").appendingPathComponent(name)
                }
                out = try MeetingFiles.saveNewTranscript(text, preferred: out)
                self.hud.flash("Saved \(text.split(separator: " ").count) words", ok: true, for: 2)
                NSWorkspace.shared.open(out)
                Log.note("file transcribed: \(text.split(separator: " ").count) words")
            } catch {
                self.hud.flash((error as? Transcriber.FileTranscriptionError)?.localizedDescription ?? "Could not read that file", for: 3)
                Log.note("file transcribe failed: \(error.localizedDescription)")
            }
        }
    }

    @objc private func showLast() {
        guard let e = pendingLastSaid ?? history.lastSpoken() ?? lastSaid else { return }
        let a = NSAlert()
        a.messageText = "Last dictation"
        a.informativeText = (e.cleaned.map { "Rewrite:\n\($0)\n\nRaw:\n" } ?? "") + e.raw
        a.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    // MARK: Meeting notes (D-951)

    private func setIcon() { status?.button?.image = VoiceMenuBarIcon.image(recording: meeting != nil) }

    private func setUpMeetingBar() {
        guard !meetingBarReady else { return }
        meetingBarReady = true
        meetingBar.source = { [weak self] in
            guard let m = self?.meeting else { return nil }
            let l = m.levels
            // A refused permission doesn't fail the tap, it hears silence: said on the bar after 20 s, not after the meeting.
            return MeetingBar.Now(recorded: m.recorded, paused: m.isPaused, me: l.me, others: l.others,
                                  noSound: m.seconds >= 20 && m.macSilent && !m.isPaused, savingFailed: m.savingStopped != nil)
        }
        meetingBar.dictating = { [weak self] in guard let self else { return false }; return self.session != nil || self.writing > 0 }
        meetingBar.onStop = { [weak self] in if self?.meeting != nil { self?.toggleMeeting() } }
        meetingBar.onPause = { [weak self] in self?.togglePause() }
        meetingBar.liveWordsOn = { [weak self] in self?.config.meetingLiveWords == true }
        meetingBar.onLiveWords = { [weak self] in self?.toggleLiveWords() }
        liveWords.onClose = { [weak self] in self?.setLiveWords(false) }
        meetingBar.onAllow = { SystemSettingsLink.systemAudio.open { NSWorkspace.shared.open($0) } }
        meetingBar.onBetter = { [weak self] h, file in self?.betterSummary(with: h, file: file) }
    }

    /// Better summary (D-956), from the bar after the notes are saved. The first time for each company, it says
    /// plainly where the transcript goes and waits for a yes. Nothing is sent before that click.
    /// `h` is the helper the button named, whatever Settings says by the time it's clicked.
    private func betterSummary(with h: String, file: URL) {
        let who = BetterSummary.name(h), company = BetterSummary.company(h)
        let command = h == "command" ? config.betterSummaryCommand : nil
        let key = BetterSummary.agreement(h, command: command)
        if h == "command", (command ?? "").trimmingCharacters(in: .whitespaces).isEmpty { meetingBar.finish(BetterSummary.missing(h), ok: false); return }
        // On this Mac (D-1010) nothing is sent, so there is nothing to agree to.
        if h != BetterSummary.onMac, !(config.betterSummaryAgreed ?? []).contains(key) {
            let a = NSAlert()
            if h == "command" {
                a.messageText = "Give this meeting's transcript to your command?"
                a.informativeText = "Better summary gives the whole transcript to the command set in Settings:\n\n\(command ?? "")\n\nWherever that command sends it, that service's terms apply. Everything else stays on this Mac.\n\nIf you told the others that nothing leaves your Mac, this may change that. You're asked again if the command changes."
            } else {
                a.messageText = "Send this meeting's transcript to \(company)?"
                // Cursor passes it on to whichever model the account uses.
                let onward = h == "cursor" ? " Cursor passes it on to the model your account uses." : ""
                a.informativeText = "Better summary sends the whole transcript to \(company) through \(BetterSummary.tool(h)), under your own \(who) account, and \(company)'s terms for that account apply.\(onward) Everything else stays on this Mac.\n\nIf you told the others that nothing leaves your Mac, this changes that. You're asked once for \(who)."
            }
            a.addButton(withTitle: h == "command" ? "Run it" : "Send it")
            a.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            guard a.runModal() == .alertFirstButtonReturn else { return }
            var c = Config.load(); c.betterSummaryAgreed = (c.betterSummaryAgreed ?? []) + [key]; c.save()
            config.betterSummaryAgreed = c.betterSummaryAgreed; syncSettings()
        }
        meetingBar.showBusy(h == BetterSummary.onMac ? "Writing a better summary on this Mac…"
                            : h == "command" ? "Running your command for a better summary…" : "Asking \(who) for a better summary…")
        Task.detached { [weak self] in
            let r = BetterSummary.write(file: file, helper: h, command: command)
            await MainActor.run {
                guard let self else { return }
                if r.ok { self.afterCall.reload(file) }
                let text = r.ok ? "\(BetterSummary.cap(who))'s summary is on top of the notes" : r.message
                // Only over its own "Asking…": a newer meeting's offer or progress keeps the bar.
                if self.meeting == nil, case .busy = self.meetingBar.mode { self.meetingBar.finish(text, ok: r.ok) } else { self.hud.flash(text, for: 3.5) }
            }
        }
    }

    /// Who writes this meeting's notes (D-1272). With Claude Code on this Mac and signed in, the first meeting after
    /// asks once, and the answer stands until it's changed in Settings. Never a question over a meeting being
    /// recorded or a dictation: that meeting gets Apple's notes, and the question waits for the next one.
    private func notesWriter() async -> MeetingNotes.Writer {
        if config.claudeNotes == false { return .apple }
        guard BetterSummary.path("claude") != nil else { return .apple }
        if config.claudeNotes == true { return .claude }
        guard meeting == nil else { return .apple }
        let signedIn = await Task.detached { BetterSummary.ready("claude") }.value
        guard signedIn else { return .apple }
        await whenNotDictating()
        guard meeting == nil, config.claudeNotes == nil else { return config.claudeNotes == true ? .claude : .apple }
        return askClaudeNotes(timeout: true) == true ? .claude : .apple
    }

    /// The existing one-time question. A clicked retry waits for an answer, without the automatic path's timeout.
    private func askClaudeNotes(timeout: Bool) -> Bool? {
        let a = NSAlert()
        a.messageText = "Use your Claude account for better notes?"
        a.informativeText = "Your meeting text goes to Claude. Audio stays on your Mac.\n\nFrom now on Claude writes the notes after every meeting. You can turn this off in Settings, under Meeting notes."
        a.addButton(withTitle: "Use Claude")
        a.addButton(withTitle: "No thanks")
        NSApp.activate(ignoringOtherApps: true)
        // Unanswered for two minutes (they went straight into another call): this meeting gets Apple's notes and the
        // question waits for the next one, so it never holds the notes up for long.
        let timer = timeout ? Timer(timeInterval: 120, repeats: false) { _ in NSApp.abortModal() } : nil
        if let timer { RunLoop.main.add(timer, forMode: .modalPanel) }
        let answer = a.runModal()
        timer?.invalidate()
        guard answer != .abort else { Log.note("meeting: notes by Claude not answered"); return nil }
        let yes = answer == .alertFirstButtonReturn
        var c = Config.load()
        c.setClaudeNotes(yes)
        c.save()
        config.claudeNotes = c.claudeNotes; config.betterSummaryAgreed = c.betterSummaryAgreed; config.claudeAgreedByNotes = c.claudeAgreedByNotes
        syncSettings()
        Log.note("meeting: asked about notes by Claude, \(yes ? "yes" : "no")")
        return yes
    }

    /// Recover only the summary of a saved meeting, after a deliberate click (D-1334). Never transcribes again.
    private func writeNotesAgain(_ file: URL, offerClaude: Bool = false) {
        guard notesRetryFile == nil else { return }
        guard meeting == nil, notesWorking == nil, notesQueue.isEmpty else {
            afterCall.retryStatus(.init(message: "Finish the current meeting's notes, then press Write notes again."), for: file)
            return
        }
        notesRetryFile = file
        afterCall.retryStatus(.init(message: "Getting ready to write notes…", progress: 0), for: file)
        Task { [weak self] in
            guard let self else { return }
            let installed = BetterSummary.path("claude") != nil
            let choice: Bool? = installed ? (offerClaude ? nil : self.config.claudeNotes) : false
            let outcome = await MeetingNotesRetry.run(file, claudeNotes: choice, ask: {
                await self.whenNotDictating()
                guard self.meeting == nil, self.afterCall.isShowing(file) else { return nil }
                // A setting changed while waiting is respected unless the user explicitly chose the Claude link.
                guard BetterSummary.path("claude") != nil else { return false }
                if !offerClaude, let choice = self.config.claudeNotes { return choice }
                return self.askClaudeNotes(timeout: false)
            }, summarize: { file, writer in
                guard self.meeting == nil, writer != .claude || self.config.claudeNotes == true else {
                    return ("cancelled", nil, false, false)
                }
                return await MeetingNotes.summarize(file, writer: writer, preserveOnFailure: true) { pct, words in
                    Task { @MainActor in
                        guard self.notesRetryFile == file else { return }
                        self.notesProgress(pct, words, showBar: self.afterCall.isShowing(file))
                        self.afterCall.retryStatus(.init(message: "\(words) \(pct)%", progress: pct), for: file)
                    }
                }
            })
            self.notesRetryFile = nil
            self.notesStatus = nil
            self.afterCall.retryStatus(.init(message: outcome.message,
                                           offerClaude: outcome == .appleUnavailable && self.config.claudeNotes != true && BetterSummary.path("claude") != nil),
                                       for: file, refresh: outcome == .written || outcome == .alreadyWritten)
            // Keep another meeting's recording bar. A closed page stays closed, including after a failure.
            if self.meeting == nil, case .writing = self.meetingBar.mode { self.meetingBar.hide() }
            self.refreshMenu()
            Log.note("meeting: notes retry \(outcome)")
            self.writeNextNotes()
        }
    }

    /// Get better notes (D-1272), from the link on Apple's notes. Without Claude Code it says how to get it; with it,
    /// one yes turns on notes by Claude, and Claude rewrites these notes now, with Apple's kept below.
    private func getBetterNotes(_ file: URL) {
        let a = NSAlert()
        guard BetterSummary.path("claude") != nil else {
            a.messageText = "Better notes come from your own Claude account"
            a.informativeText = "On three real calls, notes written by Claude scored 8 out of 10, and these basic notes made on this Mac scored about 1.\n\nInstall Claude Code, Anthropic's app for Terminal, then sign in: \(BetterSummary.signIn("claude"))\n\nAfter that, Redpen asks after your next meeting. Only the meeting's text goes to Claude; the audio stays on this Mac."
            a.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            a.runModal()
            return
        }
        a.messageText = "Use your Claude account for better notes?"
        a.informativeText = "Your meeting text goes to Claude. Audio stays on your Mac.\n\nClaude rewrites these notes now and writes them after every meeting from now on. You can turn this off in Settings, under Meeting notes."
        a.addButton(withTitle: "Use Claude")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        var c = Config.load()
        c.setClaudeNotes(true)
        c.save()
        config.claudeNotes = true; config.betterSummaryAgreed = c.betterSummaryAgreed; config.claudeAgreedByNotes = c.claudeAgreedByNotes
        syncSettings()
        hud.flash("Claude is writing the notes…", for: 2.5)
        Task.detached { [weak self] in
            let r = BetterSummary.write(file: file, helper: "claude")
            await MainActor.run {
                guard let self else { return }
                self.hud.flash(r.ok ? "Notes written by Claude" : "Claude didn't write the notes. \(r.message)", ok: r.ok, for: 3.5)
                if r.ok { self.afterCall.reload() }
            }
        }
    }

    /// After the call (D-1126): a meeting's notes, actions first, opened when they are ready and from the menu.
    private lazy var afterCall: AfterCall = {
        let a = AfterCall()
        a.nameVoices = { [weak self] f in _ = self?.namer.show(f) }
        a.betterNotes = { [weak self] f in self?.getBetterNotes(f) }
        a.writeNotesAgain = { [weak self] f, claude in self?.writeNotesAgain(f, offerClaude: claude) }
        a.onClose = { [weak self] in
            guard let self, self.notesRetryFile != nil, self.meeting == nil else { return }
            self.meetingBar.hide()
        }
        namer.saved = { [weak a] _ in a?.reload() }
        return a
    }()

    /// The newest notes, or the ones the user picks when there are none yet or they want another.
    private func openMeetingNotes() {
        let p = NSOpenPanel()
        p.directoryURL = config.meetingsDir
        p.allowedContentTypes = [.init(filenameExtension: "md")!]
        p.message = "Choose a meeting's notes."
        if let f = lastNotes { p.directoryURL = f.deletingLastPathComponent(); p.nameFieldStringValue = f.lastPathComponent }
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK, let f = p.url else { return }
        if afterCall.show(f) { lastNotes = f; refreshMenu() }
        else { hud.flash("These notes can't be opened", for: 3) }
    }

    /// Name the voices (D-1034): the newest notes when they have voices to name, otherwise the notes the user picks.
    private let namer = NameVoices()
    private func nameVoices() {
        if let f = lastNotes, namer.show(f) { return }
        let p = NSOpenPanel()
        p.directoryURL = config.meetingsDir
        p.allowedContentTypes = [.init(filenameExtension: "md")!]
        p.message = "Choose the meeting notes whose voices you want to name."
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK, let f = p.url else { return }
        if !namer.show(f) { hud.flash("These notes have no voices to name", for: 3) }
    }

    /// Know my voice (D-1034): a dictation of three seconds or more, while it's on and the voice isn't learned yet,
    /// adds to the user's voiceprint. Away from the dictation, one at a time, never during a meeting; the audio is
    /// only read in memory.
    private var learningVoice = false
    private func learnVoice(from s: Transcriber.Session) {
        guard config.knowMyVoice == true, config.roomVoices == true, meeting == nil, !learningVoice, RoomSpeakers.modelsReady,
              (Voiceprint.load()?.count ?? 0) < Voiceprint.enough else { return }
        let audio = s.heard()
        guard audio.count >= 16_000 * 3 else { return }
        learningVoice = true
        Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            await Voiceprint.learn(from: audio) { [weak self] in self?.config.knowMyVoice == true && self?.config.roomVoices == true }
            await MainActor.run { self?.learningVoice = false; self?.settings?.model.voiceLearned = Voiceprint.load()?.count ?? 0 }
        }
    }

    /// Pause and Resume (D-957): while paused, nothing is recorded and the notes mark the gap.
    private func togglePause() {
        guard let m = meeting else { return }
        if m.isPaused { m.resume() } else { m.pause() }
        liveWords.pause(m.isPaused)
        refreshMenu()
    }

    private func toggleLiveWords() { setLiveWords(config.meetingLiveWords != true) }
    private func setLiveWords(_ on: Bool) {
        var c = Config.load(); c.meetingLiveWords = on; c.save()
        config.meetingLiveWords = on; syncSettings()
        if on, let meeting { liveWords.start(meeting) } else { liveWords.stop() }
    }

    private func toggleMeeting() {
        setUpMeetingBar()
        if let m = meeting {
            liveWords.stop()
            let work = m.stop()
            meeting = nil
            stopMeetingKey = nil; pauseMeetingKey = nil
            setIcon()
            meetingBar.showWriting(0, "Writing notes…")
            // The mic again as dictation wants it: any change made during the meeting (the mic, the Mac's input, the
            // engine's format) waited for it to end.
            warmMic()
            notesQueue.append(work)
            writeNextNotes()
            return
        }
        guard session == nil, pendingStart == nil, writing == 0, testFile == nil else { hud.flash("Finish the dictation first"); return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { hud.flash("Allow the microphone"); return }
        if !(config.meetingTipShown ?? false) { guard firstMeetingTip() else { return } }
        let silent = recorder.silentMilliseconds()
        if !recorder.isRunning || silent != nil {
            if let silent, recorder.isRunning { Log.note("mic: running but silent for \(silent)ms, reopening") }
            let fmt = engine.audioFormat ?? AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
            do { try recorder.start(format: fmt) } catch { Log.note("meeting: mic failed, \(MeetingNotes.code(error))") }
        }
        guard recorder.isRunning else { hud.flash("Mic not ready"); return }
        do {
            let m = try MeetingRecording(recorder: recorder)
            let heardMac = m.start()
            meeting = m
            setIcon()
            meetingBar.showRecording()
            if config.meetingLiveWords == true { liveWords.start(m) }
            // Held only while a meeting records, so the rest of the time these keys belong to other apps.
            stopMeetingKey = Shortcut(id: 10, keyCode: kVK_ANSI_M, name: "Control-Option-M") { [weak self] in if self?.meeting != nil { self?.toggleMeeting() } }
            pauseMeetingKey = Shortcut(id: 11, keyCode: kVK_ANSI_P, name: "Control-Option-P") { [weak self] in self?.togglePause() }
            if !heardMac { hud.flash("Meeting notes on, your mic only. Allow system audio in Privacy settings.", for: 4) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self, weak m] in
                guard let self, let m, self.meeting === m, m.macSilent, !m.isPaused else { return }
                Log.note("meeting: no sound from the Mac after 20 s")
            }
        } catch {
            Log.note("meeting: could not start, \(MeetingNotes.code(error))")
            hud.flash("Couldn't start meeting notes", for: 2.5)
        }
        refreshMenu()
    }

    /// The first meeting: tell people, with the notice ready to paste. Returns false when you'd rather not start.
    private func firstMeetingTip() -> Bool {
        let a = NSAlert()
        a.messageText = "Tell people you're taking notes"
        a.informativeText = "Say so at the start, or paste a notice in the meeting chat. Your microphone is Me, what the Mac plays is Others, and both stay on this Mac.\n\nOn laptop speakers the microphone also hears the others. Headphones keep each voice to its own track."
        a.addButton(withTitle: "Start")
        a.addButton(withTitle: "Copy notice and start")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        let r = a.runModal()
        if r == .alertThirdButtonReturn { return false }
        var c = Config.load(); c.meetingTipShown = true; c.save(); config.meetingTipShown = true; syncSettings()
        if r == .alertSecondButtonReturn { copyNotice() }
        return true
    }

    private func copyNotice() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Meeting.notice(claudeNotes: config.claudeNotes, claudeInstalled: BetterSummary.path("claude") != nil), forType: .string)
        hud.flash("Notice copied. Paste it in the meeting chat.", ok: true, for: 2.5)
    }

    /// Writes the notes for each recording in turn. The bar shows how far along, unless you are dictating.
    private func writeNextNotes() {
        guard notesRetryFile == nil, notesWorking == nil, !notesQueue.isEmpty else { refreshMenu(); return }
        let work = notesQueue.removeFirst()
        notesWorking = work
        let names = Names(text: Config.loadNames())
        Task { [weak self] in
            guard let self else { return }
            self.notesProgress(0, "Writing notes…")
            // The engine may still be loading (a launch that offered an unfinished meeting).
            var waited = 0
            while self.engine.state != .ready, waited < 600 {
                if case .failed = self.engine.state { break }
                if self.engine.state == .unsupported { break }
                try? await Task.sleep(for: .seconds(1)); waited += 1
            }
            do {
                guard self.engine.state == .ready else { throw NSError(domain: "RedpenVoice", code: 23, userInfo: [NSLocalizedDescriptionKey: "engine not ready"]) }
                // Claude or Apple (D-1272): asked once, after the transcript is saved and before the notes.
                let r = try await MeetingNotes.write(work, engine: self.engine, config: self.config, names: names,
                                                     writer: { [weak self] in await self?.notesWriter() ?? .apple }) { [weak self] pct, words in
                    self?.notesProgress(pct, words)
                }
                if r.saveFailed { Log.note("meeting: notes save failed; recording kept for retry") }
                else { Log.note("meeting: notes saved, \(Log.int(r.seconds))s meeting, summary \(r.summary)") }
                await self.whenNotDictating()
                if self.meeting == nil {
                    self.lastNotes = r.file
                    if r.saveFailed {
                        self.meetingBar.finish("The notes couldn't be saved. The recording is kept for retry.", ok: false)
                    } else if let why = r.claudeFailed {
                        // Said on the bar, and in the notes' own label: these are Apple's, and why. When Apple wrote
                        // nothing either, the bar says so, never "basic notes" that aren't there.
                        self.meetingBar.finish(r.wrote ? "Claude didn't write the notes, so they're basic ones. \(why)"
                                               : "Claude didn't write the notes, and Apple's model couldn't either. The transcript is saved. \(why)", ok: false)
                    } else if r.byClaude {
                        self.meetingBar.finish("Notes written by Claude", ok: true)
                    // A better summary is offered only when chosen in Settings and something was heard.
                    } else if let h = self.config.betterSummaryWith, BetterSummary.canOffer(h, command: self.config.betterSummaryCommand),
                       r.meLines + r.othersLines > 0, r.summary != "skipped" { self.meetingBar.offer(h, file: r.file) }
                    else { self.meetingBar.finish("Notes saved", ok: true) }
                }
                // Never over a meeting being recorded: the file waits in the folder.
                // Actions first (D-1126); the file itself if the window can't read it.
                if self.meeting == nil, !self.afterCall.show(r.file) { NSWorkspace.shared.open(r.file) }
            } catch {
                Log.note("meeting: notes failed, \(MeetingNotes.code(error))")
                await self.whenNotDictating()
                // Notes moved away before their summary was saved (code 24): said as that, not as a failure to write.
                let why = (error as NSError).code == 24 ? "The notes were moved before their summary was saved, so they're left as they are."
                    : "Couldn't write the notes. The recording is kept."
                if self.meeting == nil { self.meetingBar.finish(why, ok: false) }
                else { self.hud.flash(why, for: 3.5) }
            }
            self.notesWorking = nil
            self.notesStatus = nil
            self.writeNextNotes()
        }
    }

    private func notesProgress(_ pct: Int, _ words: String, showBar: Bool = true) {
        notesStatus = pct >= 100 ? nil : "\(words.replacingOccurrences(of: "…", with: "")) \(pct)%"
        // The bar shows how far along, unless a newer meeting is recording; it steps aside by itself during a dictation.
        if showBar, meeting == nil, pct < 100 { setUpMeetingBar(); meetingBar.showWriting(pct, words) }
        if panel.isShown { refreshMenu() }
    }

    /// Waits for a dictation to finish, so a message or a window never lands on top of it.
    private func whenNotDictating() async {
        while session != nil || writing > 0 { try? await Task.sleep(for: .milliseconds(500)) }
    }

    /// Meetings recorded but never written up (a quit or crash): offered at launch, and from the menu.
    private func offerUnfinishedMeetings(asked: Bool) {
        let left = MeetingNotes.unfinished(except: meeting?.folder).filter { !notesQueue.contains($0) && $0 != notesWorking }
        guard !left.isEmpty, firstRun?.isOpen != true else { if asked { hud.flash("No unfinished meetings") }; return }
        let minutes = left.map { max(MeetingNotes.seconds($0.appendingPathComponent(MeetingManifest.othersFile)),
                                     MeetingNotes.seconds($0.appendingPathComponent(MeetingManifest.meFile))) }
        let a = NSAlert()
        a.messageText = left.count == 1 ? "A meeting's notes weren't written" : "\(left.count) meetings' notes weren't written"
        a.informativeText = "Their audio was saved as it recorded (\(minutes.map { Meeting.length($0) }.joined(separator: ", "))). Write the notes now?"
        a.addButton(withTitle: "Write the notes")
        a.addButton(withTitle: "Not now")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { Log.note("meeting: \(left.count) unfinished, not now"); refreshMenu(); return }
        notesQueue += left
        writeNextNotes()
    }

    // MARK: Test recording

    private var testFile: AVAudioFile?
    private var testStop: DispatchWorkItem?

    /// Records up to ten minutes from the same mic, same channel choice, to a file on the Desktop, for scoring the
    /// engines against each other on real talking. Stops itself at ten minutes or from the menu.
    @objc private func toggleTestRecording() {
        if testFile != nil { endTestRecording(); return }
        guard pendingStart == nil, session == nil, writing == 0 else {
            hud.flash("Finish the dictation before recording a test.")
            return
        }
        if meeting != nil { hud.flash("Meeting notes are on"); return }
        guard let format = engine.audioFormat, (try? recorder.ensureWarm(format: format)) == true else {
            hud.flash("Mic not ready"); return
        }
        let stamp = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd-HHmm"; return f.string(from: Date()) }()
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/redpen-voice-test-\(stamp).wav")
        do { testFile = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: format.commonFormat, interleaved: format.isInterleaved) }
        catch { Log.note("test: cannot create file \(error.localizedDescription)"); hud.flash("Could not create the file"); return }
        guard let file = testFile else { return }
        recorder.begin(onBuffer: { [weak self] buf in
            try? file.write(from: buf)
            let secs = Int(Double(file.framePosition) / format.sampleRate)
            if secs % 5 == 0 {
                DispatchQueue.main.async {
                    guard let self, self.testFile === file else { return }
                    self.hud.show("Test \(secs / 60):\(String(format: "%02d", secs % 60))", level: true)
                }
            }
        }, onLevel: { [weak self] v in DispatchQueue.main.async { self?.hud.level(v) } })
        hud.show("Test 0:00", level: true)
        let w = DispatchWorkItem { [weak self] in self?.endTestRecording() }
        testStop = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 600, execute: w)
        Log.note("test: recording to \(url.lastPathComponent) from \(recorder.inputName)")
        refreshMenu()
    }

    private func endTestRecording() {
        testStop?.cancel()
        let audio = recorder.end()
        guard let file = testFile else { return }
        testFile = nil
        let frames = file.framePosition
        if audio.liveFrames == 0 || frames == 0 {
            hud.flash("Test recording got no audio. Check the microphone and try again.", for: 3)
            Log.note("test: no saved live audio, \(audio.liveFrames) live frames, \(frames) written")
        } else {
            let secs = Int(Double(frames) / file.processingFormat.sampleRate)
            hud.flash("Saved \(secs / 60):\(String(format: "%02d", secs % 60)) to the Desktop", ok: true, for: 3)
            Log.note("test: saved \(file.url.lastPathComponent), \(secs)s")
        }
        refreshMenu()
    }

    @objc private func editNames() { Config.ensureNamesFile(); NSWorkspace.shared.open(Config.namesURL) }

    /// The history window (D-825), made once and kept.
    private func openHistory() {
        if historyWindow == nil {
            let m = HistoryModel(history: history, keep: config.historyKeep ?? "all")
            m.onKeep = { [weak self] k in
                guard let self else { return }
                var c = Config.load(); c.historyKeep = k; c.save(); self.config.historyKeep = k; self.syncSettings()
                self.history.apply(keep: k)
                if k == "none" {
                    self.historyClearRevision += 1
                    self.wordSuggestions.clear(); self.suggestionWork?.cancel(); self.hud.hideSuggestion()
                }
                Log.note("history: keep \(k)")
                self.refreshMenu()
            }
            historyWindow = HistoryWindow(model: m)
        }
        historyWindow?.show()
    }

    /// The Stats window (D-837), made once and kept.
    private func openStats() {
        if statsWindow == nil {
            let m = StatsModel(typing: config.typingSpeed) { [weak self] in self?.stats.days ?? [] }
            m.onReset = { [weak self] in
                let ok = self?.stats.reset() ?? false
                if ok { self?.statsResetRevision += 1 }
                Log.note(ok ? "stats: reset" : "stats: reset failed, stats.json couldn't be written")
                self?.refreshMenu()
            }
            m.openSettings = { [weak self] in self?.openSettings() }
            m.loadLanded = { WordsLanded.read(Self.readLog()) }
            statsWindow = StatsWindow(model: m)
        }
        statsWindow?.model.typing = config.typingSpeed
        statsWindow?.show()
    }

    /// The log as text, for the words-landed count and the report (D-1034). It never holds your words.
    static func readLog() -> String {
        String(decoding: (try? Data(contentsOf: Log.url)) ?? Data(), as: UTF8.self)
    }

    /// Send a report (D-1034): built fresh each time it opens, from the log and the saved settings.
    private func openReport() {
        if reportWindow == nil {
            reportWindow = SendReportWindow(model: SendReportModel {
                VoiceReport.text(.init(version: AppInfo.version, build: AppInfo.build, macOS: AppInfo.macOS, model: AppInfo.model,
                                       memoryGB: AppInfo.memoryGB, settings: AppInfo.settings(Config.load()),
                                       log: Self.readLog(), now: Date()))
            })
        }
        reportWindow?.show()
    }

    /// Settings keeps its own copy and saves all of it on any change: give it the saved file as it is now, so a change
    /// made in the first window or the history window is never written back over.
    private func syncSettings() {
        let saved = Config.load()
        settings?.model.config = saved
        hud.smallTalkingBar = saved.smallTalkingBar ?? false
        hud.keepBarOnScreen = saved.keepBarOnScreen ?? false
    }

    func makeSettingsModel() -> SettingsModel {
        return SettingsModel(config: config, engine: engine) { [weak self] c in
            guard let self else { return }
            let engineChanged = c.engine != self.config.engine || c.locale != self.config.locale || c.draftMode != self.config.draftMode || c.fasterFinish != self.config.fasterFinish || c.riskMarks != self.config.riskMarks
            let micChanged = c.inputDevice != self.config.inputDevice
            if c.historyKeep == "none", self.config.historyKeep != "none" { self.historyClearRevision += 1 }
            self.config = c
            self.hud.keepBarOnScreen = c.keepBarOnScreen ?? false
            if c.historyKeep == "none" { self.wordSuggestions.clear() }
            if c.suggestWords == false || c.historyKeep == "none" { self.suggestionWork?.cancel(); self.hud.hideSuggestion() }
            Self.applyAppearance(c)
            if micChanged { self.recorder.deviceUID = c.inputDevice; self.warmMic() }
            self.keys.keys = HoldKey.keys(for: c.talkKeyChoice); self.enterTap.setTalkKeys(self.keys.keys.map(\.code)); self.keys.doubleTap = c.doubleTap ?? true
            if engineChanged { self.engine.startPreparation(c) }
            self.updateSwapKey()
            self.refreshMenu()
        }
    }

    @objc private func openSettings() {
        syncSettings()
        if settings == nil {
            config = Config.load()  // the saved file as it is now, with any change made in the first window
            let model = makeSettingsModel()
            model.recordTest = { [weak self] in self?.toggleTestRecording() }
            model.back = { [weak self] in DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self?.togglePanel() } }
            model.showHistory = { [weak self] in self?.openHistory() }
            model.statsTotal = { [weak self] in let s = Stats.score(self?.stats.days ?? []); return (s.words, s.seconds) }
            settings = SettingsWindow(model: model)
        }
        settings?.show()
    }
}

// `--words-landed [log]` prints the last 7 days of words landed in full, kept and lost (D-1034), from the log or the
// file given, then quits. Counts only. Runs before any window, menu or microphone exists.
if let i = CommandLine.arguments.firstIndex(of: "--words-landed") {
    let file = i + 1 < CommandLine.arguments.count && !CommandLine.arguments[i + 1].hasPrefix("--")
        ? URL(fileURLWithPath: CommandLine.arguments[i + 1]) : Log.url
    guard let data = try? Data(contentsOf: file) else { print("No log at \(file.path)"); exit(1) }
    for line in WordsLanded.summary(WordsLanded.read(String(decoding: data, as: UTF8.self)), now: Date()) { print(line) }
    exit(0)
}

// Watchdog mode: a small copy that reopens the app if it crashes. Runs before any window or menu exists.
if let i = CommandLine.arguments.firstIndex(of: "--watchdog"), i + 1 < CommandLine.arguments.count, let pid = pid_t(CommandLine.arguments[i + 1]) {
    Watchdog.run(parent: pid)
}

if let i = CommandLine.arguments.firstIndex(of: "--desktop-trial-shots") {
    guard i + 1 < CommandLine.arguments.count, !CommandLine.arguments[i + 1].hasPrefix("--") else {
        print("--desktop-trial-shots requires an output directory."); exit(1)
    }
    MainActor.assumeIsolated {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        exit(DesktopTrialShots.run(to: URL(fileURLWithPath: CommandLine.arguments[i + 1], isDirectory: true)))
    }
}

if let i = CommandLine.arguments.firstIndex(of: "--talking-bar-shots") {
    guard i + 1 < CommandLine.arguments.count, !CommandLine.arguments[i + 1].hasPrefix("--") else {
        print("--talking-bar-shots requires an output directory."); exit(1)
    }
    MainActor.assumeIsolated {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        exit(HUD.captureStates(to: URL(fileURLWithPath: CommandLine.arguments[i + 1])))
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate(hud: HUD())
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
