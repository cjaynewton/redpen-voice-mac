import AppKit
import Carbon.HIToolbox
import SwiftUI
import ServiceManagement
import VoiceCore

@MainActor
final class SettingsModel: ObservableObject {
    @Published var config: Config { didSet { config.save(); onChange(config) } }
    @Published var openAtLogin: Bool {
        didSet { if openAtLogin { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() } }
    }
    @Published var engineState: Transcriber.State
    /// Whisper's background download: nil when idle, 0 to 1 while downloading, 1 while it loads.
    @Published var fetch: Double?
    @Published var fetchError: String?
    /// Claude, ChatGPT and Gemini as installed on this Mac, for Better summary (D-956); nil before looking.
    @Published var summaryInstalled: [String]?
    /// Whether the chosen helper is signed in, once checked. Checked only after it is chosen: the check may ask
    /// that company's servers.
    @Published var summarySignedIn: [String: Bool] = [:]
    let onChange: (Config) -> Void
    /// Starts or stops a test recording to the Desktop, for comparing engines on real talking.
    var recordTest: () -> Void = {}
    var close: () -> Void = {}
    /// Back to the menu bar panel.
    var back: () -> Void = {}
    /// Opens the history window (D-825).
    var showHistory: () -> Void = { NSWorkspace.shared.activateFileViewerSelecting([Config.historyURL]) }
    /// All-time words and talking seconds from the stats, for the time-saved line (D-837).
    var statsTotal: () -> (words: Int, seconds: Double) = { (0, 0) }
    private let engine: Transcriber
    private var fetchTask: Task<Void, Never>?

    init(config: Config, engine: Transcriber, onChange: @escaping (Config) -> Void) {
        self.config = config; self.engine = engine; self.onChange = onChange
        engineState = engine.state
        openAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// Voices in the room (D-1034): how many dictations the user's voice has been learned from, and the speaker
    /// models' download: nil when idle, "downloading", or "failed".
    @Published var voiceLearned = Voiceprint.load()?.count ?? 0
    @Published var roomDownload: String?

    /// Fetches the speaker models (about 21 MB) from Hugging Face, once, when Tell people apart in person is turned on.
    func downloadRoomModels() {
        guard !RoomSpeakers.modelsReady, roomDownload != "downloading" else { return }
        roomDownload = "downloading"
        Task.detached { [weak self] in
            let ok: Bool
            do { try await RoomSpeakers.download(); ok = RoomSpeakers.modelsReady } catch { ok = false }
            Log.note("meeting: voice models \(ok ? "downloaded" : "download failed")")
            await MainActor.run { self?.roomDownload = ok ? nil : "failed" }
        }
    }

    /// Looks for the helpers' files only: nothing is started or sent while Better summary is off.
    func findSummaryHelpers() {
        if summaryInstalled == nil { summaryInstalled = BetterSummary.installed() }
        if let h = config.betterSummaryWith { checkSignIn(h) }
    }

    /// Whether the chosen helper is signed in. Starts that tool, off the main thread.
    func checkSignIn(_ h: String) {
        // On this Mac (D-1010) has no sign-in.
        guard summarySignedIn[h] == nil, h != BetterSummary.onMac else { return }
        Task.detached { [weak self] in
            let ok = BetterSummary.ready(h)
            await MainActor.run { self?.summarySignedIn[h] = ok }
        }
    }

    // MARK: Other key

    @Published var listeningForKey = false
    @Published var keyMessage: String?
    private var keyMonitor: Any?

    static let fKeys: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8",
        kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15",
        kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]

    /// Waits for the next key pressed in this window. Keys that type or move the cursor are turned down, since
    /// holding one would type into the page as well. Escape gives up.
    func listenForKey() {
        stopListening()
        listeningForKey = true; keyMessage = nil
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] e in
            guard let self else { return e }
            let code = Int(e.keyCode)
            if e.type == .flagsChanged {
                guard let flag = HoldKey.modifiers[code], e.modifierFlags.contains(flag), let name = HoldKey.modifierNames[code] else { return e }
                self.pick(code, name); return nil
            }
            if code == kVK_Escape { self.stopListening(); return nil }
            if let name = Self.fKeys[code] { self.pick(code, name); return nil }
            self.keyMessage = "That key types or moves the cursor. Pick an F-key, or a key like right Command."
            return nil
        }
    }

    private func pick(_ code: Int, _ name: String) {
        stopListening()
        config.talkKey = "key:\(code):\(name)"
    }

    func stopListening() {
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil; listeningForKey = false
    }

    var usesWhisper: Bool { config.engine == "whisper" }
    var usesInstant: Bool { config.engine == "live" || config.engine == "parakeet" }
    var whisperOnDisk: Bool { Transcriber.whisperOnDisk }

    /// Downloads and loads Whisper while the built-in engine keeps working, then switches to it.
    func getWhisper() {
        guard fetchTask == nil else { return }
        fetch = 0; fetchError = nil
        fetchTask = Task { [weak self, engine] in
            do {
                try await engine.fetchWhisper { p in Task { @MainActor in self?.fetch = p } }
                guard let self, !Task.isCancelled else { return }
                self.fetch = nil; self.fetchTask = nil
                self.config.engine = "whisper"
            } catch {
                guard let self else { return }
                if !Task.isCancelled { self.fetchError = error.localizedDescription; Log.note("settings: whisper download failed \(error.localizedDescription)") }
                self.fetch = nil; self.fetchTask = nil
            }
        }
    }

    func cancelWhisper() { fetchTask?.cancel(); fetchTask = nil; fetch = nil }

    func chooseWhisper() { if whisperOnDisk { config.engine = "whisper" } else { getWhisper() } }

    /// "heard = meant" lines from names.txt, comments and blank lines skipped.
    var names: [String] {
        Config.loadNames().split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    var dictationCount: Int {
        ((try? String(contentsOf: Config.historyURL, encoding: .utf8)) ?? "").split(separator: "\n").count
    }
}

@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    static var requestedSection: String?
    private var window: NSWindow?
    let model: SettingsModel
    init(model: SettingsModel) { self.model = model }

    func windowWillClose(_ notification: Notification) { model.stopListening() }

    func show() {
        let requested = Self.requestedSection
        Self.requestedSection = nil
        if window == nil {
            Ink.registerFonts()
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 720), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            w.title = "Redpen Voice"
            let view = SettingsView(model: model, initialSection: requested ?? "General",
                                    invokingScreen: { [weak w] in w?.screen })
            w.contentView = NSHostingView(rootView: view.buttonBorderShape(.roundedRectangle(radius: 4)))
            w.contentMinSize = NSSize(width: 820, height: 500)
            w.center(); w.isReleasedWhenClosed = false; w.delegate = self
            window = w
            model.close = { [weak w] in w?.close() }
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        if let requested { NotificationCenter.default.post(name: Notification.Name("VoiceSettingsSection"), object: requested) }
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    private let invokingScreen: () -> NSScreen?
    /// The on-this-Mac writer's download (D-1010), which carries on when the window closes.
    @ObservedObject private var writers = WriterDownloads.shared
    @State private var showTest = false

    private enum Section: String, CaseIterable {
        case general = "General", talking = "Talking", bar = "Floating bar"
        case names = "Names & words", meetings = "Meetings", advanced = "Advanced"
        var detail: String {
            switch self {
            case .general: return "How Voice fits into your day."
            case .talking: return "Start, speak and finish."
            case .bar: return "A small Voice mark, wherever it suits you."
            case .names: return "Help Voice recognize the words you use."
            case .meetings: return "Capture the discussion and keep useful notes."
            case .advanced: return "Speech engine and experimental options."
            }
        }
    }
    @State private var section = Section.general
    @State private var appearanceRevision = 0
    @AppStorage("VoiceTrial.showTimer") private var showTimer = false
    @AppStorage("VoiceTrial.tuckAtEdge") private var tuckAtEdge = true
    @AppStorage("VoiceIndicator.shape") private var indicatorShape = "ribbon"
    @AppStorage("VoiceIndicator.colour") private var indicatorColour = VoiceIndicator.defaultColour

    init(model: SettingsModel, initialSection: String = "General", invokingScreen: @escaping () -> NSScreen? = { nil }) {
        self.model = model
        self.invokingScreen = invokingScreen
        _section = State(initialValue: Section(rawValue: initialSection) ?? .general)
    }

    var body: some View {
        let _ = appearanceRevision
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 9) {
                    VoiceMark().frame(width: 22, height: 22)
                    Text("Voice").font(.system(size: 16, weight: .semibold))
                }.foregroundStyle(Ink.text).padding(.bottom, 24)
                ForEach(Section.allCases, id: \.self) { item in
                    Button { section = item } label: {
                        Text(item.rawValue).font(.system(size: 13, weight: section == item ? .medium : .regular))
                            .foregroundStyle(section == item ? Ink.text : Ink.mid)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10).padding(.vertical, 9)
                            .background(section == item ? Ink.raised : .clear, in: RoundedRectangle(cornerRadius: 4))
                    }.buttonStyle(.plain)
                }
                Spacer()
                Button { model.close(); model.back() } label: { Label("Back to menu", systemImage: "chevron.left") }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Ink.mid)
                    .keyboardShortcut(.cancelAction)
            }.padding(18).frame(width: 176).frame(maxHeight: .infinity).background(Ink.subtle)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(section.rawValue).font(.system(size: 25, weight: .semibold)).foregroundStyle(Ink.text)
                        Spacer()
                        status
                    }
                    Text(section.detail).font(.system(size: 13)).foregroundStyle(Ink.mid).padding(.top, 6).padding(.bottom, 22)
                    sectionContent
                }.padding(.horizontal, 28).padding(.top, 28).padding(.bottom, 30)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Ink.paper)
        .frame(minWidth: 820, minHeight: 500)
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("VoiceAppearanceChanged"))) { _ in appearanceRevision += 1 }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("VoiceSettingsSection"))) { note in
            if let name = note.object as? String, let requested = Section(rawValue: name) { section = requested }
        }
        .onChange(of: showTimer) { _, _ in barPreferencesChanged() }
        .onChange(of: tuckAtEdge) { _, _ in barPreferencesChanged() }
        .onChange(of: indicatorShape) { _, _ in barPreferencesChanged() }
        .onChange(of: indicatorColour) { _, _ in barPreferencesChanged() }
        .onChange(of: section) { previous, current in
            if previous == .talking, current != .talking { model.stopListening() }
        }
        .onDisappear { model.stopListening() }
    }

    @ViewBuilder private var sectionContent: some View {
        switch section {
        case .general:
            appearanceRow
            row("Open at login") { Toggle("", isOn: $model.openAtLogin).labelsHidden().toggleStyle(.switch).tint(Ink.red) }
            row("Click at start and stop") { Toggle("", isOn: $model.config.sounds).labelsHidden().toggleStyle(.switch).tint(Ink.red) }
            heading("Your history")
            row("Keep dictations", model.config.historyKeep == "none" ? "Nothing is kept." : model.config.historyKeep == "week" ? "The last week, up to 2,000 dictations." : "The last 2,000 here. Older ones are saved in an archive on this Mac.") {
                Button("History settings…") { model.showHistory() }
            }
            typingRow
            footer
        case .talking:
            talking
        case .bar:
            Text("Starts small at the bottom of the screen, above the Dock. The mark responds to your voice.")
                .font(.system(size: 13)).foregroundStyle(Ink.mid).padding(.bottom, 14)
            IndicatorShapeChoices(selection: $indicatorShape, colour: indicatorColour)
                .padding(.bottom, 18)
            row("Colour", "Any colour works with every shape.") {
                ColorPicker("Custom colour", selection: Binding(
                    get: { Color(nsColor: VoiceIndicator.colour(indicatorColour)) },
                    set: { indicatorColour = VoiceIndicator.hex(NSColor($0)) }), supportsOpacity: false)
                    .fixedSize()
            }
            HStack(spacing: 16) {
                Button("Redpen red") { indicatorColour = "FF574B" }
                Button("Coral") { indicatorColour = "EE816C" }
                Button("Green") { indicatorColour = "B4E66B" }
                Spacer()
                Button("Reset to red ribbon") { indicatorShape = "ribbon"; indicatorColour = VoiceIndicator.defaultColour }
            }.font(.system(size: 12)).padding(.vertical, 12)
            row("Show timer", "Adds elapsed time beside the mark.") {
                Toggle("", isOn: $showTimer).labelsHidden().toggleStyle(.switch).tint(Ink.red)
            }
            row("Keep visible when idle", "Leave the small mark on screen between dictations.") {
                Toggle("", isOn: Binding(get: { model.config.keepBarOnScreen ?? false }, set: { model.config.keepBarOnScreen = $0 }))
                    .labelsHidden().toggleStyle(.switch).tint(Ink.red)
            }
            row("Tuck at the screen edge", "Drag to the left or right edge. It tucks while idle and returns when you speak.") {
                Toggle("", isOn: $tuckAtEdge).labelsHidden().toggleStyle(.switch).tint(Ink.red)
            }
            Text("Drag to place it. Each screen remembers its position until Voice quits. Click the mark for Finish, Cancel and Settings.")
                .font(.system(size: 13)).foregroundStyle(Ink.mid).fixedSize(horizontal: false, vertical: true).padding(.vertical, 16)
            Button("Move to bottom centre") {
                let id = invokingScreen()?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
                NotificationCenter.default.post(name: Notification.Name("VoiceTrialBarCentreAgain"), object: id)
            }
        case .names:
            wordsRow
            row("Suggest words to add", "A recurring name, at most once a day after you finish talking.") {
                Toggle("", isOn: Binding(get: { model.config.suggestWords ?? true }, set: { model.config.suggestWords = $0 }))
                    .labelsHidden().toggleStyle(.switch).tint(Ink.red)
            }
            heading("Your wording")
            outputChoice
        case .meetings:
            meetingRows
        case .advanced:
            engineSection
        }
    }

    private func barPreferencesChanged() {
        NotificationCenter.default.post(name: Notification.Name("VoiceTrialBarPreferencesChanged"), object: nil)
    }

    private var appearanceRow: some View {
        row("Appearance") {
            Picker("", selection: Binding(get: { model.config.appearance ?? "system" }, set: { model.config.appearance = $0 == "system" ? nil : $0 })) {
                Text("Dark").tag("dark")
                Text("Light").tag("light")
                Text("Colour · blue + red").tag("colour")
                Text("Match the Mac").tag("system")
            }.labelsHidden().frame(width: 220, alignment: .trailing)
        }
    }

    private func heading(_ s: String) -> some View {
        Text(s).font(.system(size: 16, weight: .semibold)).foregroundStyle(Ink.text)
            .padding(.top, 24).padding(.bottom, 8)
    }

    private var status: some View {
        let (word, live): (String, Bool) = {
            switch model.engineState {
            case .ready: return ("Ready on " + (model.usesWhisper ? "Most accurate" : model.usesInstant ? "Instant" : "Mac built-in"), true)
            case .checking: return ("Getting ready", false)
            case .downloading(let p): return ("Downloading \(p)%", false)
            case .unsupported: return ("Language not supported", false)
            case .failed: return ("Engine failed", false)
            }
        }()
        return HStack(spacing: 7) {
            Circle().fill(live ? Ink.ok : Ink.dim).frame(width: 8, height: 8)
            Text(word).font(.system(size: 13)).foregroundStyle(Ink.mid)
        }
    }

    // MARK: Engine

    private var engineSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            engineRow(on: model.usesWhisper, dashed: !model.whisperOnDisk, action: model.chooseWhisper) {
                title("Most accurate", "Whisper")
                if let p = model.fetch {
                    note(p < 1 ? "Downloading. Keep talking, the built-in engine handles your words until Whisper is ready."
                               : "Getting Whisper ready. This takes a minute or two, once.")
                    ProgressView(value: p < 1 ? p : nil).tint(Ink.red).padding(.top, 8)
                    HStack {
                        Text(p < 1 ? "\(Int(p * 626)) of 626 MB" : "Loading").font(.system(size: 12.5)).foregroundStyle(Ink.dim)
                        Spacer()
                        Button("Cancel") { model.cancelWhisper() }.buttonStyle(.plain).foregroundStyle(Ink.red)
                    }.padding(.top, 4)
                } else if model.whisperOnDisk {
                    note("Fewest mistakes, best with noise and other voices. Your words go in about 2 seconds after you stop.")
                } else {
                    note("Fewest mistakes, best with noise and other voices. Your words go in about 2 seconds after you stop. A one-time 626 MB download.")
                    heard("Whisper heard", whisperLine)
                    if let e = model.fetchError { Text("Download stopped: \(e)").font(.system(size: 12.5)).foregroundStyle(Ink.red).padding(.top, 6) }
                    Button("Download Whisper") { model.getWhisper() }.controlSize(.large).padding(.top, 10)
                }
            }
            if model.usesWhisper {
                row("Point out words to check (test)", "When a second engine hears a “not”, a number, a name or your first or last words differently, the bar shows that word for a few seconds and ⌃⌥S swaps in the other version. Off while we test whether it helps.") {
                    Toggle("", isOn: Binding(get: { model.config.riskMarks ?? false }, set: { model.config.riskMarks = $0 }))
                        .labelsHidden().toggleStyle(.switch).tint(Ink.red)
                }
                row("Faster finish for short talks", "Talks up to 20 seconds finish with the fast engine on your Mac. A little less accurate, but less waiting after you stop.") {
                    Toggle("", isOn: Binding(get: { model.config.fasterFinish ?? true }, set: { model.config.fasterFinish = $0 }))
                        .labelsHidden().toggleStyle(.switch).tint(Ink.red)
                }
                // The draft goes where your words go while you talk (D-972).
                row("Quick draft while Whisper works", model.config.whileTalking == .bar
                    ? "A rough draft shows on the bar as you talk; a moment later Whisper fixes any words it heard differently, and the checked text goes in when you finish."
                    : "A rough draft types into the box as you talk; a moment later Whisper fixes any words it heard differently. It stops fixing the moment you click or type.") {
                    Toggle("", isOn: Binding(get: { model.config.draftMode ?? false }, set: { model.config.draftMode = $0 }))
                        .labelsHidden().toggleStyle(.switch).tint(Ink.red)
                }.padding(.bottom, 10)
            }
            Divider().overlay(Ink.line)
            engineRow(on: model.usesInstant, dashed: !Transcriber.liveOnDisk, action: { model.config.engine = "live" }) {
                title("Instant", "Parakeet")
                note(Transcriber.liveOnDisk
                     ? "Your words show in the bar as you talk and go in right after you let go, with no wait for writing. About 1 more word in 100 wrong than Whisper, and weaker when other people talk over you. English only."
                     : "Your words show in the bar as you talk and go in right after you let go, with no wait for writing. About 1 more word in 100 wrong than Whisper, and weaker when other people talk over you. English only. A one-time 600 MB download the first time you pick it.")
            }
            Divider().overlay(Ink.line)
            engineRow(on: !model.usesWhisper && !model.usesInstant, dashed: false, action: { model.config.engine = "dictation" }) {
                title("Mac built-in", "Apple")
                note("Built into macOS. If the Mac's speech files for your language aren't there yet, they download from Apple once. Gets the most words wrong of the three.")
                if !model.whisperOnDisk && model.fetch == nil { heard("Mac built-in heard", builtInLine) }
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(model.whisperOnDisk || model.fetch != nil
                     ? "Words wrong in 1,100 test recordings: Most accurate 7.8%, Instant 9.2%, Mac built-in 12.0%."
                     : "That sentence was recorded with people talking nearby. Words wrong in 1,100 test recordings: Most accurate 7.8%, Instant 9.2%, Mac built-in 12.0%.")
                    .font(.system(size: 12.5)).foregroundStyle(Ink.dim).fixedSize(horizontal: false, vertical: true)
            }.padding(.top, 12)
            Button("How we tested") { showTest.toggle() }.buttonStyle(.plain).foregroundStyle(Ink.red).font(.system(size: 12.5))
                .popover(isPresented: $showTest, arrowEdge: .bottom) {
                    Text("All three ran on WildSpeech-Bench, 1,100 public recordings of people asking questions: some in quiet rooms, some on the street, some with others talking. Whisper got 7.8% of words wrong, Instant 9.2%, the Mac's built-in engine 12.0%. On 44 clips of one person's own talking, Whisper got 13.8% wrong and Instant 14.8%. Instant's text was ready about 0.03 s after the audio ended; Whisper's last piece took about 1.2 s.")
                        .font(.system(size: 13)).frame(width: 300).fixedSize(horizontal: false, vertical: true).padding(14)
                }
        }
    }

    private func engineRow<C: View>(on: Bool, dashed: Bool, action: @escaping () -> Void, @ViewBuilder content: () -> C) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().strokeBorder(on ? Ink.red : Ink.dim, style: StrokeStyle(lineWidth: 1.5, dash: dashed && !on ? [2.5, 2.5] : []))
                if on { Circle().fill(Ink.red).padding(4) }
            }.frame(width: 18, height: 18).padding(.top, 1)
            VStack(alignment: .leading, spacing: 0) { content() }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 14)
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
    }

    /// An engine's plain name, and the model behind it in grey.
    private func title(_ name: String, _ model: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(name).font(.system(size: 15, weight: .semibold))
            Text(model).font(.system(size: 12.5)).foregroundStyle(Ink.dim)
        }
    }

    private func note(_ s: String) -> some View {
        Text(s).font(.system(size: 13)).foregroundStyle(Ink.mid).padding(.top, 3).fixedSize(horizontal: false, vertical: true)
    }

    private func heard(_ who: String, _ line: Text) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(who.uppercased()).font(.system(size: 11, weight: .semibold)).kerning(0.6).foregroundStyle(Ink.dim)
            line.font(Ink.body(16.5)).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
        }.padding(.top, 10)
    }

    /// A real WildSpeech-Bench clip (0443), recorded with people talking nearby. Whisper got every word.
    private var whisperLine: Text {
        Text("Based on the sentiment around gold, how should I trade gold futures in the session tomorrow?").foregroundStyle(Ink.text)
            + Text("  ✓ no mistakes").font(.system(size: 13)).foregroundStyle(Ink.ok)
    }

    /// The same clip from the built-in engine: it dropped "gold" and wrote "features". Marked the way Redpen marks text.
    private var builtInLine: Text {
        let fix = { (s: String) in Text(s).font(Ink.serif(15, italic: true)).foregroundStyle(Ink.red) }
        return Text("Based on the sentiment around").foregroundStyle(Ink.text)
            + fix(" ‸gold") + Text(", how should I trade gold ").foregroundStyle(Ink.text)
            + Text("features").strikethrough(color: Ink.red).foregroundStyle(Ink.text)
            + fix(" futures") + Text(" in the session tomorrow?").foregroundStyle(Ink.text)
    }

    // MARK: Output, talking, words

    /// Two switches over the three modes: neither is your words as said, the first takes out only sounds,
    /// the second is the on-device rewrite (which takes the sounds out too, so the first shows on with it).
    private var outputChoice: some View {
        let ums = Binding(get: { model.config.mode != "raw" },
                          set: { model.config.mode = $0 ? "noUms" : "raw" })
        let tidy = Binding(get: { model.config.mode == "rewrite" },
                           set: { model.config.mode = $0 ? "rewrite" : "noUms" })
        return VStack(spacing: 0) {
            row("Take out ums and uhs", "“So, um, I think we, we should…” becomes “So, I think we, we should…”. Every word stays.") {
                Toggle("", isOn: ums).labelsHidden().toggleStyle(.switch).tint(Ink.red).disabled(model.config.mode == "rewrite")
            }
            Divider().overlay(Ink.line)
            row("Tidy it up", "Also takes out repeats and false starts and fixes punctuation, using the Mac's on-device AI. It can change a word now and then.") {
                Toggle("", isOn: tidy).labelsHidden().toggleStyle(.switch).tint(Ink.red)
            }
        }
    }

    private var talking: some View {
        VStack(spacing: 0) {
            row("Hold to talk", model.listeningForKey ? (model.keyMessage ?? "Press the key you want to hold. Escape to stop.") : nil) {
                if model.listeningForKey {
                    Button("Cancel") { model.stopListening() }
                } else {
                    Picker("", selection: Binding(get: { model.config.talkKeyChoice },
                                                  set: { v in if v == "other" { model.listenForKey() } else { model.config.talkKey = v } })) {
                        Text("Fn or right Option").tag("fnOrOption")
                        Text("Fn (globe)").tag("fn")
                        Text("Right Option").tag("rightOption")
                        Text("Right Command").tag("rightCommand")
                        Text("Right Control").tag("rightControl")
                        if model.config.talkKeyChoice.hasPrefix("key:") {
                            Text(HoldKey.keys(for: model.config.talkKeyChoice).first.map { $0.name.prefix(1).uppercased() + $0.name.dropFirst() } ?? "")
                                .tag(model.config.talkKeyChoice)
                        }
                        Divider()
                        Text("Other key…").tag("other")
                    }.labelsHidden().frame(width: 220, alignment: .trailing)
                }
            }
            Divider().overlay(Ink.line)
            row("Double-tap to keep talking", "Tap twice and talk with your hands free. Tap once more to finish.") {
                Toggle("", isOn: Binding(get: { model.config.doubleTap ?? true }, set: { model.config.doubleTap = $0 }))
                    .labelsHidden().toggleStyle(.switch).tint(Ink.red)
            }
            Divider().overlay(Ink.line)
            row("Enter sends when your words are in", "Press Enter to stop and send. It waits until every word is in, 5 seconds at most. Your talk key stops without sending.") {
                Toggle("", isOn: Binding(get: { model.config.enterSends ?? true }, set: { model.config.enterSends = $0 }))
                    .labelsHidden().toggleStyle(.switch).tint(Ink.red)
            }
            Divider().overlay(Ink.line)
            row("Microphone", "Pick the one you talk into. An interface with nothing plugged in records silence.") {
                Picker("", selection: $model.config.inputDevice) {
                    Text("Same as the Mac" + (Mics.defaultInput().map { " (\($0.name))" } ?? "")).tag("")
                    ForEach(Mics.all(), id: \.uid) { d in Text(d.name).tag(d.uid) }
                }.labelsHidden().frame(width: 220, alignment: .trailing)
            }
            Divider().overlay(Ink.line)
            row("Record a test", "Up to ten minutes from this mic, saved to the Desktop. Click again to stop.") {
                Button("Record") { model.recordTest() }
            }
            Divider().overlay(Ink.line)
            row("Language") {
                Picker("", selection: $model.config.locale) {
                    Text("English (Canada)").tag("en-CA"); Text("English (US)").tag("en-US"); Text("English (UK)").tag("en-GB")
                }.labelsHidden().frame(width: 220, alignment: .trailing)
            }
            Divider().overlay(Ink.line)
            row("Pause music and video while I talk") { Toggle("", isOn: $model.config.pauseMedia).labelsHidden().toggleStyle(.switch).tint(Ink.red) }
            Divider().overlay(Ink.line)
            whileTalking
            Divider().overlay(Ink.line)
            row("Play again when I stop talking", "Off: your video stays paused until you press play, so nothing starts by itself.") {
                Toggle("", isOn: Binding(get: { model.config.resumeMedia ?? true }, set: { model.config.resumeMedia = $0 }))
                    .labelsHidden().toggleStyle(.switch).tint(Ink.red).disabled(!model.config.pauseMedia)
            }
        }
    }

    /// While you talk (D-972): one choice in place of the old "Words appear as I talk" switch. The quick draft under
    /// Whisper follows it. Instant shows its words on the bar either way; it can't type as you talk.
    private var whileTalking: some View {
        let choice = model.config.whileTalking
        return VStack(alignment: .leading, spacing: 0) {
            Text("While I talk").font(.system(size: 14)).foregroundStyle(Ink.text).padding(.top, 11)
            engineRow(on: choice == .box, dashed: false, action: { model.config.wordsWhileTalking = TalkingWords.box.rawValue }) {
                Text("Type into the box as I talk").font(.system(size: 14)).foregroundStyle(Ink.text)
                note("Words go into the text box as you say them. If you type, click or leave the box, typing stops, the bar says so, and the rest goes in when you finish.")
            }
            engineRow(on: choice == .bar, dashed: false, action: { model.config.wordsWhileTalking = TalkingWords.bar.rawValue }) {
                Text("Show words on the bar, put them in once at the end").font(.system(size: 14)).foregroundStyle(Ink.text)
                note("Nothing is typed while you talk. When you finish, the whole checked text goes into the box you're in, or into the next box you click.")
            }
            // Only Whisper types as you talk; the other engines do the same thing either way.
            if !model.usesWhisper {
                note(model.usesInstant ? "Instant shows your words on the bar either way." : "Mac built-in puts your words in when you finish either way.")
                    .padding(.bottom, 10)
            }
        }
    }

    /// Where the notes go and whether the audio stays beside them (D-951).
    private var meetingRows: some View {
        let dir = model.config.meetingsDir.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let shown = dir.hasPrefix(home + "/") ? "~" + dir.dropFirst(home.count) : dir
        let syncs = Meeting.mightSync(dir, home: home)
        return VStack(alignment: .leading, spacing: 0) {
            row("Folder", syncs ? "\(shown). This folder may sync to iCloud, so meetings could leave this Mac." : shown) {
                Button("Change…") { chooseMeetingsFolder() }
            }
            row("Keep the audio", "One file for you and one for the others, beside the notes, so any line can be checked.") {
                Toggle("", isOn: Binding(get: { model.config.keepMeetingAudio ?? true }, set: { model.config.keepMeetingAudio = $0 }))
                    .labelsHidden().toggleStyle(.switch).tint(Ink.red)
            }
            roomRows
            Divider().overlay(Ink.line)
            claudeNotesRow
            betterSummaryRow
            Text("Start meeting notes from the menu. Your microphone is Me and what the Mac plays is Others. The audio always stays on this Mac. The meeting's text stays here too, unless notes by your Claude account are on, or you ask Claude, ChatGPT, Gemini, Cursor or your own command for a better summary. The notes are plain Markdown files.")
                .font(.system(size: 12.5)).foregroundStyle(Ink.dim).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
        }
    }

    /// Notes by the user's own Claude account after every meeting (D-1272), one click to turn off. Asked once after a
    /// meeting when Claude Code is on this Mac; switched on here, it counts as the yes.
    private var claudeNotesRow: some View {
        let has = (model.summaryInstalled ?? []).contains("claude")
        let on = model.config.claudeNotes == true
        let note = !has && model.summaryInstalled != nil
            ? "Needs Claude Code, signed in with your Claude account. Until then, basic notes are made on this Mac by Apple's model."
            : on ? "Claude writes the notes after every meeting, through your own account. The meeting's text goes to Claude; the audio stays on this Mac."
            : "Off: basic notes, made on this Mac by Apple's model. On: Claude writes them through your own account. Only the meeting's text goes to Claude."
        return row("Notes by your Claude account", note) {
            Toggle("", isOn: Binding(get: { model.config.claudeNotes == true }, set: { v in model.config.setClaudeNotes(v) })).labelsHidden().toggleStyle(.switch).tint(Ink.red).disabled(!has && !on)
        }
    }

    /// Off, Claude, ChatGPT, Gemini or Cursor through the user's own plan, from the ones installed on this Mac, the
    /// user's own command for anything else (D-956, D-1012), or On this Mac, a writer downloaded and run inside the app,
    /// offered when this Mac has the memory for one (D-1010). Nothing is started until one is chosen; then Settings
    /// checks it is signed in and says how if it isn't. The user's own command is never run to check.
    private var betterSummaryRow: some View {
        let installed = (model.summaryInstalled ?? []) + (LocalNotes.writer == nil ? [] : [BetterSummary.onMac])
        let chosen = model.config.betterSummaryWith
        let choices = installed + (chosen.map { installed.contains($0) || $0 == "command" ? [] : [$0] } ?? []) + ["command"]
        let note: String
        if chosen == "command" {
            note = "For OpenRouter or any other tool you run in Terminal. Nothing runs until you click the bar's button."
        } else if chosen == BetterSummary.onMac {
            note = LocalNotes.writer.map { "After the notes are saved, the bar offers a second summary written on this Mac by \($0.name). Nothing leaves the Mac." }
                ?? "This Mac has less than 16 GB of memory, too little for a writer of its own. Apple's summary stays."
        } else if let h = chosen, !installed.contains(h) {
            note = BetterSummary.missing(h) + " It isn't on this Mac."
        } else if let h = chosen, model.summarySignedIn[h] == false {
            note = "\(BetterSummary.cap(BetterSummary.tool(h))) isn't signed in. " + BetterSummary.signIn(h)
        } else if model.summaryInstalled != nil, installed.isEmpty {
            note = "Claude Code, Codex, Google's Antigravity CLI or Cursor's command-line tool, signed in with your own plan, would show here. None is on this Mac. Your own command works with anything."
        } else {
            note = "After the notes are saved, the bar offers a second summary from your own plan. Nothing is sent until you click it. Then the transcript goes to that company."
        }
        return VStack(alignment: .leading, spacing: 0) {
            row("Better summary with", note) {
                Picker("", selection: Binding(get: { model.config.betterSummaryWith ?? "off" },
                                              set: { model.config.betterSummaryWith = $0 == "off" ? nil : $0
                                                     if $0 != "off", $0 != "command" { model.checkSignIn($0) } })) {
                    Text("Off").tag("off")
                    ForEach(choices, id: \.self) { h in Text(h == "command" ? "Your own command" : h == BetterSummary.onMac ? "On this Mac" : BetterSummary.name(h)).tag(h) }
                }.labelsHidden().frame(width: 220, alignment: .trailing)
            }
            if chosen == BetterSummary.onMac, let w = LocalNotes.writer { writerRow(w) }
            if chosen == "command" {
                // The field is as wide as the page: a command line doesn't fit beside a label.
                VStack(alignment: .leading, spacing: 6) {
                    Text("Command").font(.system(size: 14)).foregroundStyle(Ink.text)
                    CommandField(text: model.config.betterSummaryCommand ?? "") { t in
                        let v = t.trimmingCharacters(in: .whitespaces)
                        if (model.config.betterSummaryCommand ?? "") != v { model.config.betterSummaryCommand = v.isEmpty ? nil : v }
                    }
                    Text("It gets the instructions and the transcript on its input and prints the summary. It runs in a fresh shell that reads ~/.zprofile but not ~/.zshrc, so put any key it needs there or in the tool's own settings. For example: ollama run llama3.2")
                        .font(.system(size: 12.5)).foregroundStyle(Ink.dim).fixedSize(horizontal: false, vertical: true)
                }.padding(.vertical, 11)
            }
        }.onAppear { model.findSummaryHelpers() }
    }

    /// The writer for On this Mac (D-1010): its name and size before anything starts, then one click to download it
    /// with a progress bar and Cancel, and Remove for Redpen's own copy.
    @ViewBuilder private func writerRow(_ w: LocalWriter) -> some View {
        let _ = writers.changed
        if let done = writers.done {
            VStack(alignment: .leading, spacing: 0) {
                Text("Downloading \(w.name)").font(.system(size: 14)).foregroundStyle(Ink.text)
                ProgressView(value: Double(done), total: Double(max(w.bytes, 1))).tint(Ink.red).padding(.top, 8)
                HStack {
                    Text(w.progressText(done: done)).font(.system(size: 12.5)).foregroundStyle(Ink.dim)
                    Spacer()
                    Button("Cancel") { writers.cancel() }.buttonStyle(.plain).foregroundStyle(Ink.red)
                }.padding(.top, 4)
            }.padding(.vertical, 11)
        } else if LocalNotes.folder(w) != nil {
            if LocalNotes.inHubCache(w) {
                row(w.name, "Already on this Mac in Hugging Face's folder, so there is nothing to download. Redpen reads it there and never changes it.") { EmptyView() }
            } else {
                row("\(w.name), \(w.sizeText)", "Downloaded and checked. It runs only when you click the bar's button.") {
                    Button("Remove") { writers.remove(w) }
                }
            }
        } else {
            row("\(w.name), a \(w.sizeText) download", "From Hugging Face, once, picked for this Mac's memory. After that it runs on this Mac and nothing leaves it." + (writers.error.map { "\n\($0)" } ?? "")) {
                Button("Download") { writers.start(w) }
            }
        }
    }

    /// Tell people apart in person and Know my voice (D-1034). Turning the first on downloads the speaker models once;
    /// turning Know my voice off forgets the voice.
    @ViewBuilder private var roomRows: some View {
        let on = model.config.roomVoices == true
        let ready = RoomSpeakers.modelsReady
        let note: String = switch (on, ready, model.roomDownload) {
        case (_, _, "downloading"?): "Downloading the voice models, 21 MB, from Hugging Face…"
        case (true, false, "failed"?): "The voice models didn't download. Turn this off and on to try again."
        case (true, true, _): "In a meeting where the Mac plays nothing, lines from your microphone say Me, Person 2, Person 3, told apart on this Mac afterwards. Give them names from the menu."
        case (true, false, _): "Waiting for the voice models."
        default: "For meetings in person, where everyone talks into your microphone and the Mac plays nothing. Tells their voices apart on this Mac. Needs a 21 MB download from Hugging Face, once."
        }
        row("Tell people apart in person", note) {
            Toggle("", isOn: Binding(get: { on }, set: { v in
                model.config.roomVoices = v
                if v { model.downloadRoomModels() }
                // Off forgets the voice too, so a voiceprint never stays behind a hidden switch.
                else if model.config.knowMyVoice == true { model.config.knowMyVoice = false; Voiceprint.forget(); model.voiceLearned = 0 }
            })).labelsHidden().toggleStyle(.switch).tint(Ink.red)
        }
        if on {
            let knows = model.config.knowMyVoice == true, n = model.voiceLearned
            let sub = !knows ? "Learns your voice from your next dictations, so your lines say Me. Kept as numbers on this Mac, never audio."
                : n >= Voiceprint.enough ? "Learned from \(n) dictations. Kept as numbers on this Mac, never audio. Turning it off forgets it."
                : n >= Voiceprint.least ? "Learned from \(n) dictations, and still learning. Kept as numbers on this Mac, never audio. Turning it off forgets it."
                : "Talk to Voice a few more times (three seconds or more): \(n) of \(Voiceprint.least) dictations so far. Kept as numbers on this Mac, never audio."
            row("Know my voice", sub) {
                Toggle("", isOn: Binding(get: { knows }, set: { v in
                    model.config.knowMyVoice = v
                    if !v { Voiceprint.forget(); model.voiceLearned = 0 }
                })).labelsHidden().toggleStyle(.switch).tint(Ink.red)
            }
        }
    }

    private func chooseMeetingsFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true; p.allowsMultipleSelection = false
        p.directoryURL = model.config.meetingsDir
        p.message = "Pick the folder for meeting notes"
        p.prompt = "Use this folder"
        guard p.runModal() == .OK, let url = p.url else { return }
        model.config.meetingsFolder = url.path
    }

    /// Your typing speed, next to the line it changes (D-837).
    private var typingRow: some View {
        let t = model.statsTotal()
        let speed = Int(model.config.typingSpeed)
        let saved = Score(words: t.words, seconds: t.seconds, typing: model.config.typingSpeed).minutesSaved
        let steps = Array(stride(from: 20, through: 120, by: 10))
        let choices = steps + (steps.contains(speed) ? [] : [speed])
        return row("Your typing speed", "\(Score.savedText(saved)) saved so far, compared with typing at \(speed) words a minute.") {
            Picker("", selection: Binding(get: { speed }, set: { model.config.typingWPM = $0 })) {
                ForEach(choices.sorted(), id: \.self) { Text("\($0) words a minute").tag($0) }
            }.labelsHidden().frame(width: 220, alignment: .trailing)
        }
    }

    private var wordsRow: some View {
        let names = model.names
        let sample = names.prefix(3).map { $0.replacingOccurrences(of: " = ", with: " → ") }.joined(separator: " · ")
        return row("\(names.count) \(names.count == 1 ? "fix" : "fixes"), applied after every dictation", sample.isEmpty ? "Add a name, or “heard = meant”, one per line." : sample) {
            Button("Edit list") { Config.ensureNamesFile(); NSWorkspace.shared.open(Config.namesURL) }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("\(model.dictationCount) dictations: their text is kept on this Mac (the last 2,000), never the sound.").foregroundStyle(Ink.dim)
                Button("Show") { model.showHistory() }.buttonStyle(.plain).foregroundStyle(Ink.red)
                Spacer()
            }
            Text("The microphone stays on while Voice is open (the orange dot) so your first word isn't cut. It holds only the last 0.6 s in memory, and keeps nothing until you press the key.")
                .foregroundStyle(Ink.dim).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12.5))
        .padding(.top, 14)
        .overlay(alignment: .top) { Divider().overlay(Ink.line) }
        .padding(.top, 24)
    }

    private func row<C: View>(_ label: String, _ sub: String? = nil, @ViewBuilder control: () -> C) -> some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(label).font(.system(size: 14)).foregroundStyle(Ink.text)
                if let sub { Text(sub).font(.system(size: 12.5)).foregroundStyle(Ink.dim).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 8)
            control()
        }.padding(.vertical, 11)
    }
}

/// The command for Better summary, saved a moment after typing stops, and at once on Return or when the field is
/// left, rather than on every key.
private struct CommandField: View {
    @State var text: String
    let save: (String) -> Void
    @FocusState private var focused: Bool
    @State private var pending: Task<Void, Never>?

    var body: some View {
        TextField("", text: $text, prompt: Text("your command"))
            .textFieldStyle(.roundedBorder).font(.system(size: 12.5, design: .monospaced))
            .autocorrectionDisabled()
            .focused($focused)
            .onSubmit { save(text) }
            .onChange(of: text) { _, t in
                pending?.cancel()
                pending = Task { try? await Task.sleep(for: .seconds(0.8)); if !Task.isCancelled { save(t) } }
            }
            .onChange(of: focused) { _, now in if !now { save(text) } }
            .onDisappear { save(text) }
    }
}
