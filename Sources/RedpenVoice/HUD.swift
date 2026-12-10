import AppKit
import ApplicationServices
import VoiceCore
import QuartzCore

/// One nonactivating piece for recording, writing, messages and the user's options.
@MainActor
final class HUD {
    var style = "pen" { didSet { box.style = style; if panel.isVisible { layout() } } }
    var onSmallTalkingBar: (Bool) -> Void = { _ in }
    var smallTalkingBar = false { didSet { box.small = smallTalkingBar; layout(animated: false) } }
    var micName = ""
    var traceID = 0
    var onStart: () -> Void = {}
    var onFinish: () -> Void = {}
    var onCancel: () -> Void = {}
    var onPaste: () -> Void = {}
    var onWaitingEscape: () -> Void = {}
    var onNotes: () -> Void = {}
    var onSettings: () -> Void = {}
    var onKeepBarOnScreen: (Bool) -> Void = { _ in }
    var keepBarOnScreen = false {
        didSet {
            box.keepBarOnScreen = keepBarOnScreen
            if oldValue != keepBarOnScreen && box.state == .resting { rest() }
        }
    }
    /// Also tracked by offscreen checks, where ordering a real desktop window is deliberately disabled.
    private var wantsVisible = false
    var onDismissPopup: () -> Bool = { false }
    /// Told whenever the bar goes back to idle, however it got there (Esc, a click, a timeout, a finish).
    var onRested: () -> Void = {}
    private var stuckSince: Date?
    var menuAvailability: () -> (finish: Bool, cancel: Bool, paste: Bool) = { (true, true, true) }
    var talkKey = "Fn" { didSet { box.talkKey = talkKey } }
    private let panel: TalkingBarPanel
    private let box = TalkingBarView(frame: .zero)
    private var hideAt: DispatchWorkItem?
    private var tick: Timer?
    private var started = 0.0, changed = 0.0, lastTick = 0.0
    private var captionText = ""
    private var typingStopped = false
    var isTypingStopped: Bool { typingStopped }
    private var dictationScreen: NSScreen?
    private var startBox: CGRect?
    private var wordAction: ((Bool) -> Void)?
    private var waitAction: ((Bool) -> Void)?
    var isAsking: Bool { waitAction != nil }
    private var dismissedQuestion = false
    private var latest: CGFloat = 0, silentFor = 0.0
    private var silenceWarningDismissed = false
    private var listeningActive = false
    private var monitors: [Any] = []
    private var screenWatch: NSObjectProtocol?
    private var placements = TrialBarPlacement()
    private var dragging = false
    private var edgeRevealed = false
    private var preferenceWatches: [NSObjectProtocol] = []
    private let defaults: UserDefaults
    private let observesEvents: Bool
    private var frozen = false
    private var resizeAnimatable = false
    private static let restBreathKey = "quietInkRestBreath"
    private var showTimer: Bool { defaults.bool(forKey: "VoiceTrial.showTimer") }
    private var tuckAtEdge: Bool { (defaults.object(forKey: "VoiceTrial.tuckAtEdge") as? Bool) ?? true }
    private func displayID(_ screen: NSScreen) -> UInt32 {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
    private var currentScreen: NSScreen? {
        let screens = NSScreen.screens
        return dictationScreen.flatMap { old in screens.first { displayID($0) == displayID(old) } }
            ?? screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? screens.first
    }
    private var docked: Bool {
        currentScreen.map { placements.position(on: displayID($0))?.edge != nil } ?? false
    }

    /// Key-down must not wait for Accessibility. The initial screen stays fixed until the next dictation.
    func flushInitialDisplay() {
        panel.displayIfNeeded()
        CATransaction.flush()
    }

    func captureImmediately() {
        let screens = NSScreen.screens
        startBox = nil
        dictationScreen = screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? screens.first
    }

    func refineCapture(textBox: CGRect?, window: CGRect?) {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return }
        startBox = textBox.map { BarScreen.fromAccessibility($0, primaryTop: primary.frame.maxY) }
        let choice = BarScreen.choose(screens: screens.map(\.frame), textBox: startBox,
                                     window: window.map { BarScreen.fromAccessibility($0, primaryTop: primary.frame.maxY) },
                                     pointer: NSEvent.mouseLocation)
        // A late AX result cannot move a visible dictation, writing progress or recovery notice.
        if !wantsVisible || box.state == .resting {
            dictationScreen = choice.map { screens[$0.index] }
            if panel.isVisible { place() }
        }

    }

    func captureScreen(textBox: CGRect?) {
        let screens = NSScreen.screens
        startBox = nil
        guard let primary = screens.first else { dictationScreen = nil; return }
        startBox = textBox.map { BarScreen.fromAccessibility($0, primaryTop: primary.frame.maxY) }
        var windowFrame: CGRect?
        if let app = NSWorkspace.shared.frontmostApplication {
            var window: CFTypeRef?
            if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute as CFString, &window) == .success,
               let window, CFGetTypeID(window) == AXUIElementGetTypeID() {
                let element = window as! AXUIElement
                var position: CFTypeRef?, size: CFTypeRef?
                var p = CGPoint.zero, s = CGSize.zero
                if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
                   AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
                   let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID(),
                   AXValueGetValue(position as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s) {
                    windowFrame = CGRect(origin: p, size: s)
                }
            }
        }
        let choice = BarScreen.choose(screens: screens.map(\.frame),
                                     textBox: textBox.map { BarScreen.fromAccessibility($0, primaryTop: primary.frame.maxY) },
                                     window: windowFrame.map { BarScreen.fromAccessibility($0, primaryTop: primary.frame.maxY) },
                                     pointer: NSEvent.mouseLocation)
        dictationScreen = choice.map { screens[$0.index] }
        if let choice { Log.note("bar: on screen \(choice.index + 1) (\(choice.reason))") }
    }

    init(defaults: UserDefaults = .standard, observesEvents: Bool = true) {
        self.defaults = defaults; self.observesEvents = observesEvents
        panel = TalkingBarPanel(contentRect: NSRect(x: 0, y: 0, width: 182, height: 40),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        TalkingBarView.registerFonts()
        panel.level = .statusBar; panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hasShadow = false; panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        box.frame = panel.contentView!.bounds; box.autoresizingMask = [.width, .height]
        box.wantsLayer = observesEvents
        panel.contentView = box
        box.onAction = { [weak self] in self?.perform($0) }
        box.onReveal = { [weak self] reveal in
            guard let self else { return }
            self.edgeRevealed = reveal; self.layout(animated: false)
            if reveal { self.breatheAtRest() }
            else { self.box.layer?.removeAnimation(forKey: Self.restBreathKey) }
        }
        box.onDrag = { [weak self] point, ended in
            guard let self else { return }
            self.box.menuOpen = false
            let center = CGPoint(x: point.x + self.panel.frame.width / 2, y: point.y + self.panel.frame.height / 2)
            let screens = NSScreen.screens
            guard let screen = screens.first(where: { $0.frame.contains(center) }) ?? self.currentScreen else { return }
            self.dictationScreen = screen
            self.dragging = !ended; self.edgeRevealed = true
            self.placements.save(center: center, on: self.displayID(screen), visible: screen.visibleFrame,
                                 dock: ended)
            if ended { self.edgeRevealed = false }
            self.layout(animated: false)
        }
        for name in ["VoiceTrialBarPreferencesChanged", "VoiceAppearanceChanged", "VoiceTrialBarCentreAgain"] {
            preferenceWatches.append(NotificationCenter.default.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if note.name.rawValue == "VoiceTrialBarCentreAgain", let screen = self.currentScreen {
                        self.placements.reset(self.displayID(screen)); self.edgeRevealed = false
                    }
                    if self.box.state == .resting { self.updateIdleVisibility() }
                    self.layout(animated: false)
                }
            })
        }
        if observesEvents {
            let mask: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in
                MainActor.assumeIsolated { self?.outside(e) }
            }) { monitors.append(m) }
            if let m = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] e in
                var swallowed = false
                MainActor.assumeIsolated {
                    // Mouse input delivered locally belongs to Voice, including its other windows and menus.
                    guard let self else { return }
                    if e.type == .keyDown, e.window !== self.panel { self.outside(e) }
                    else if e.type == .keyDown, e.keyCode == 53 {
                        if self.isAsking { self.onWaitingEscape() }
                        else { self.dismissExtras() }
                        swallowed = true
                    }
                    else if e.type != .keyDown, e.window !== self.panel, self.box.menuOpen { self.dismissExtras() }
                }
                return swallowed ? nil : e
            }) { monitors.append(m) }
            screenWatch = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        let screens = NSScreen.screens
                        self.placements.retain(displays: Set(screens.map { self.displayID($0) }))
                        if let screen = self.dictationScreen, !screens.contains(where: { self.displayID($0) == self.displayID(screen) }) {
                            self.dictationScreen = screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? screens.first
                            self.edgeRevealed = false
                        }
                        self.layout(animated: false)
                        if self.box.state == .resting { self.updateIdleVisibility() }
                    }
                }
        }
    }

    /// Idle is hidden by default. The optional resting tab never counts as a pending warning/question.
    func rest() {
        hideAt?.cancel(); hideAt = nil; tick?.invalidate(); tick = nil
        listeningActive = false
        typingStopped = false; captionText = ""; wordAction = nil; waitAction = nil; dismissedQuestion = false
        box.message = ""; box.choices = []; box.menuOpen = false; box.success = false; box.handsFreeDone = false
        edgeRevealed = false
        if keepBarOnScreen || (docked && tuckAtEdge) {
            transition(.resting)
            breatheAtRest()
        }
        else {
            box.layer?.removeAnimation(forKey: Self.restBreathKey)
            box.state = .resting; box.stateAge = 0
            wantsVisible = false; panel.orderOut(nil)
        }
        stuckSince = nil
        onRested()
    }

    private func breatheAtRest() {
        guard box.state == .resting, wantsVisible, !box.tucked, !box.reducedMotion,
              let layer = box.layer else { return }
        // The compositor runs one quiet breath. A resting HUD has no repeating frame timer.
        let breath = CABasicAnimation(keyPath: "opacity")
        breath.fromValue = 1
        breath.toValue = 0.91
        breath.duration = 0.9
        breath.autoreverses = true
        breath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(breath, forKey: Self.restBreathKey)
    }

    private func updateIdleVisibility() {
        guard box.state == .resting else { return }
        wantsVisible = keepBarOnScreen || (docked && tuckAtEdge)
        if wantsVisible { layout(animated: false); if observesEvents { panel.orderFrontRegardless() } }
        else { panel.orderOut(nil) }
    }

    /// A notice (kept for paste, didn't land) clears by itself, so it never hangs around. Paste last keeps the words.
    /// Questions and word suggestions keep their own rules.
    func expireNotice(after seconds: Double) {
        schedule(after: seconds) { hud in
            guard hud.box.state == .message, hud.waitAction == nil, hud.wordAction == nil else { return }
            Log.note("bar: notice cleared by itself after \(Int(seconds)) s")
            hud.rest()
        }
    }

    /// Safety net: a listening or writing bar with nothing running behind it goes away after a few seconds.
    /// Returns true when it hid the bar.
    @discardableResult
    func restIfStuck(idle: Bool, now: Date = Date(), after limit: TimeInterval = 3) -> Bool {
        let live = box.state == .listening || box.state == .writing || (box.state == .needs && listeningActive)
        guard idle, wantsVisible, live else { stuckSince = nil; return false }
        guard let since = stuckSince else { stuckSince = now; return false }
        guard now.timeIntervalSince(since) >= limit else { return false }
        Log.note("bar: \(box.state.rawValue) left up with nothing running, hid it")
        rest()
        return true
    }

    func show(_ text: String, level: Bool, ok: Bool = false) {
        if observesEvents { StartTrace.note(.barRequested, gesture: traceID) }
        hideAt?.cancel(); hideAt = nil
        typingStopped = false; wordAction = nil; waitAction = nil; dismissedQuestion = false
        box.choices = []; box.menuOpen = false; box.success = ok; box.message = text
        listeningActive = level
        if level {
            started = ProcessInfo.processInfo.systemUptime; captionText = text; box.words = 0; box.seconds = 0
            latest = 0; box.smooth = 0; silentFor = 0; silenceWarningDismissed = false
        }
        transition(level ? .listening : text.hasPrefix("No sound from ") ? .needs : .message)
        if observesEvents { StartTrace.note(.barOrdered, gesture: traceID, value: panel.isVisible ? 1 : 0) }
    }

    func writing(_ note: String = "", showNotice: Bool = false) {
        box.showsWritingNotice = showNotice
        listeningActive = false
        wordAction = nil; waitAction = nil; dismissedQuestion = false; box.choices = []
        hideAt?.cancel(); hideAt = nil; box.menuOpen = false
        box.message = note; box.success = false
        if box.state == .writing { layout() }
        else { transition(.writing) }
    }
    func blockedHoldNotice() {
        let message = "That hold didn’t record. Release the key and try again."
        guard box.state == .writing else { flash(message, for: 3); return }
        guard box.message != message else { return }
        let previous = box.message, wasVisible = box.showsWritingNotice
        writing(message, showNotice: true)
        schedule(after: 3) { hud in
            if hud.box.state == .writing, hud.box.message == message { hud.writing(previous, showNotice: wasVisible) }
        }
    }

    func level(_ v: Float) { latest = v.isFinite ? min(1, max(0, CGFloat(v))) : 0 }

    func caption(_ text: String) {
        guard !typingStopped else { return }
        captionText = TalkingWords.tail(text)
        // Existing count messages carry their actual count; raw captions are counted before their tail is cut.
        if let range = text.range(of: #"\b[0-9]+ words?\b"#, options: .regularExpression),
           let count = Int(text[range].split(separator: " ").first ?? "") { box.words = count }
        else if !text.hasPrefix("Hands-free") { box.words = TalkingWords.words(text) }
        guard box.state == .listening else { return }
        box.message = captionText; layout()
    }
    func listeningCaption(_ text: String) {
        guard !typingStopped else { return }
        listen(); caption(text)
    }
    func stoppedTyping(_ line: String) {
        if !typingStopped { listen() }
        typingStopped = true; captionText = line
        if let range = line.range(of: #"\b[0-9]+ words?\b"#, options: .regularExpression),
           let count = Int(line[range].split(separator: " ").first ?? "") { box.words = count }
        guard box.state == .listening else { return }
        box.message = line; layout()
    }

    /// Resume the existing listening bar without resetting its timer or drawing.
    func resumeTyping(_ line: String) {
        typingStopped = false
        listeningCaption(line)
    }
    private func listen() {
        if box.state != .listening && box.state != .needs { show("", level: true) }
    }

    func flash(_ text: String, ok: Bool = false, for seconds: Double = 1.2) {
        show(text, level: false, ok: ok)
        schedule(after: seconds) { $0.rest() }
    }
    /// Existing completion callers keep their delivery decisions. Hands-free adds a second ripple.
    func hide(handsFree: Bool = false) {
        guard handsFree || box.state == .writing else { rest(); return }
        listeningActive = false
        box.message = ""; box.choices = []; box.menuOpen = false
        box.handsFreeDone = handsFree
        transition(.done)
        schedule(after: QuietInkMotion.completionDuration(handsFree: handsFree)) { $0.rest() }
    }
    @discardableResult
    func suggest(_ word: String, action: @escaping (Bool) -> Void) -> Bool {
        guard box.state == .resting, !box.menuOpen else { return false }
        show("Keep hearing “\(word)”. Add it to your words?", level: false)
        wordAction = action; box.choices = ["Add", "Not now"]; layout()
        schedule(after: 12) { $0.rest() }
        return true
    }
    func hideSuggestion() { if wordAction != nil { rest() } }
    func ask(_ text: String, yes: String, no: String, for seconds: TimeInterval? = nil,
             action: @escaping (Bool) -> Void) {
        show(text, level: false); waitAction = action; box.choices = [yes, no]; layout()
        if let seconds {
            schedule(after: seconds) { hud in
                guard hud.isAsking else { return }
                hud.stopAsking()
                Log.note("bar: waiting prompt hidden, words stay armed for click")
            }
        }
    }
    func stopAsking() { if isAsking || dismissedQuestion { rest() } }

    /// This panel never takes keyboard focus. A global Escape over the visible prompt can still cancel its wait.
    func escapeOverWaitingPrompt() -> Bool {
        guard isAsking, panel.isVisible, panel.frame.contains(NSEvent.mouseLocation) else { return false }
        onWaitingEscape()
        return true
    }

    /// Dismissal never answers a recovery question, cancels recording, or consumes another app's typing.
    @discardableResult
    func dismissExtras() -> Bool {
        let popupClosed = onDismissPopup()
        if box.menuOpen { box.menuOpen = false; layout(); return true }
        if box.state == .message || (box.state == .needs && !listeningActive) {
            let waiting = waitAction != nil
            rest(); dismissedQuestion = waiting
            return true
        }
        return popupClosed
    }
    private func outside(_ event: NSEvent) {
        if event.type != .keyDown,
           OwnWindowClicks.shared.contains(event.type == .leftMouseDown ? .left : event.type == .rightMouseDown ? .right : .other,
                                           at: event.timestamp) { return }
        if let cg = event.cgEvent, VoiceEvents.isOwn(pid: cg.getIntegerValueField(.eventSourceUnixProcessID),
            userData: cg.getIntegerValueField(.eventSourceUserData)) { return }
        if event.type == .keyDown {
            // Escape has a dedicated route through HoldKey so closing options cannot count toward Esc twice.
            if event.keyCode == 53 { return }
            dismissExtras()
        } else { dismissForOutsideClick(at: NSEvent.mouseLocation) }
    }
    private func dismissForOutsideClick(at point: CGPoint) {
        if !panel.frame.contains(point) { dismissExtras() }
    }
    private func perform(_ action: String) {
        if action == "reveal" {
            edgeRevealed = true; layout(animated: false); breatheAtRest(); return
        }
        if action == "centre" {
            if let screen = currentScreen { placements.reset(displayID(screen)) }
            edgeRevealed = false; layout(); updateIdleVisibility(); return
        }
        if action == "size" {
            box.menuOpen = false; smallTalkingBar.toggle(); onSmallTalkingBar(smallTalkingBar); return
        }
        if ["options", "availability", "finish", "cancel", "paste"].contains(action) {
            let available = menuAvailability()
            box.canFinish = available.finish; box.canCancel = available.cancel; box.canPaste = available.paste
            if action == "availability" { return }
            if action == "options" { box.menuOpen.toggle(); layout(); return }
        }
        if action == "dismiss" { dismissExtras(); return }
        if action == "dismiss-mic" {
            if listeningActive {
                silenceWarningDismissed = true
                box.state = .listening; box.message = captionText
                layout()
            } else { dismissExtras() }
            return
        }
        if action == "keepBar", listeningActive {
            keepBarOnScreen.toggle(); onKeepBarOnScreen(keepBarOnScreen)
            layout(); return
        }
        box.menuOpen = false
        if action.hasPrefix("choice") {
            let callback = wordAction ?? waitAction
            rest(); callback?(action == "choice0"); return
        }
        layout()
        switch action {
        case "start": onStart()
        case "finish": if box.canFinish { onFinish() }
        case "cancel": if box.canCancel { onCancel() }
        case "paste": if box.canPaste { onPaste() }
        case "notes": onNotes()
        case "settings":
            SettingsWindow.requestedSection = box.microphoneWarning ? "Talking" : "Floating bar"
            onSettings()
        default: break
        }
    }
    private func transition(_ state: TalkingBar.State) {
        box.layer?.removeAnimation(forKey: Self.restBreathKey)
        box.state = state; changed = ProcessInfo.processInfo.systemUptime; box.stateAge = 0
        if state != .done { box.handsFreeDone = false }
        wantsVisible = true
        box.style = style; box.reducedMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        layout(); if observesEvents { panel.orderFrontRegardless() }
        tick?.invalidate(); tick = nil
        if state == .listening || state == .writing || state == .done || listeningActive {
            lastTick = changed
            let t = Timer(timeInterval: QuietInkMotion.frameInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.frame() }
            }
            RunLoop.main.add(t, forMode: .common); tick = t
        }
    }
    private func frame() {
        guard !frozen else { return }
        let now = ProcessInfo.processInfo.systemUptime, delta = min(0.2, now - lastTick); lastTick = now
        box.stateAge = now - changed
        box.reducedMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if listeningActive && (box.state == .listening || box.state == .needs) {
            box.phase += delta
            box.smooth += (latest - box.smooth) * (1 - exp(-13 * delta))
            box.seconds = max(0, Int(now - started))
            if latest < 0.02 { silentFor += delta }
            else { silentFor = 0; silenceWarningDismissed = false }
            let silent = silentFor > 1.5 && !micName.isEmpty && !silenceWarningDismissed
            if silent && box.state == .listening {
                changed = now; box.stateAge = 0
                box.state = .needs; box.message = "No sound from \(micName)"; layout()
            } else if !silent && box.state == .needs && !box.success {
                changed = now; box.stateAge = 0
                box.state = .listening; box.message = captionText; layout()
            }
        }
        box.needsDisplay = true
    }
    private func schedule(after seconds: Double, action: @escaping (HUD) -> Void) {
        hideAt?.cancel()
        let work = DispatchWorkItem { [weak self] in if let self { action(self) } }
        hideAt = work; DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
    private func layout(animated: Bool = true) {
        guard let screen = currentScreen else { return }
        let id = displayID(screen)
        box.smallNeedsMessage = !listeningActive
        box.canKeepBar = listeningActive
        box.showTimer = showTimer
        box.indicatorShape = VoiceIndicator.shape(defaults)
        box.indicatorColour = VoiceIndicator.colour(defaults.string(forKey: VoiceIndicator.colourKey) ?? VoiceIndicator.defaultColour)
        box.dragged = placements.position(on: id) != nil || dragging
        box.tucked = box.state == .resting && docked && tuckAtEdge && !edgeRevealed && !dragging
        box.setAccessibilityHelp(box.tucked ? "Voice is tucked here. Click or hover to reveal it." : "Drag to move. Click the mark for recording controls. Right-click for more options.")
        let size = box.desiredSize(maxWidth: max(48, screen.visibleFrame.width - 16))
        var fitted = placements.frame(on: id, visible: screen.visibleFrame, size: size)
        if box.state == .done {
            // The ripple canvas grows around the mark's own centre, wherever the bar sits.
            let rail = placements.frame(on: id, visible: screen.visibleFrame,
                                        size: CGSize(width: size.width, height: box.railHeight))
            fitted.origin.y = rail.midY - size.height / 2
        }
        resizeAnimatable = animated && !dragging && box.framed
        let animate = resizeAnimatable && panel.isVisible && !box.reducedMotion && !frozen
        panel.setFrame(fitted, display: false, animate: animate)
        box.rebuildControls()
        panel.invalidateShadow()
    }
    private func place() { layout() }

    /// Renders the real native view at 2x without capturing the user's desktop or starting capture services.
    @discardableResult
    func snapshot(to url: URL, hidden: Bool = false) -> NSBitmapImageRep? {
        Self.snapshot(box, to: url, hidden: hidden)
    }

    private static func snapshot(_ view: TalkingBarView, to url: URL, hidden: Bool = false) -> NSBitmapImageRep? {
        view.displayIfNeeded()
        let size = view.bounds.size, scale: CGFloat = 2
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale),
            pixelsHigh: Int(size.height * scale), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        let cg = context.cgContext
        cg.clear(CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale))
        cg.translateBy(x: 0, y: size.height * scale); cg.scaleBy(x: scale, y: -scale)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        if !hidden { view.draw(view.bounds) }
        for child in view.subviews where !hidden {
            NSGraphicsContext.saveGraphicsState()
            let transform = NSAffineTransform(); transform.translateX(by: child.frame.minX, yBy: child.frame.minY); transform.concat()
            child.draw(child.bounds); NSGraphicsContext.restoreGraphicsState()
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return nil }
        do { try png.write(to: url); return bitmap }
        catch { print("Could not write \(url.lastPathComponent): \(error)"); return nil }
    }

    /// Offscreen trial rendering. No AppDelegate, capture, insertion, live preferences or window ordering.
    static func captureStates(to directory: URL) -> Int32 {
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        catch { print("Could not create screenshot directory: \(error)"); return 1 }
        let suite = "RedpenVoice.NativeTrial." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let hud = HUD(defaults: defaults, observesEvents: false)
        hud.frozen = true
        hud.box.phase = 1.2
        var passed = 0, failed = 0, captures: [[String: Any]] = []
        func check(_ name: String, _ condition: Bool) {
            if condition { passed += 1 } else { failed += 1; print("FAIL \(name)") }
        }
        @discardableResult
        func capture(_ name: String, view: TalkingBarView? = nil) -> NSBitmapImageRep? {
            if view == nil { hud.layout(animated: false) }
            let box = view ?? hud.box
            let visible = view != nil || hud.wantsVisible
            let url = directory.appendingPathComponent(name + ".png")
            let bitmap = snapshot(box, to: url, hidden: !visible)
            check(name + " PNG written", bitmap != nil)
            let controls = box.subviews
            check(name + " controls fit", controls.allSatisfy { (box.workshopFrame ?? box.bounds).contains($0.frame) })
            check(name + " controls do not overlap", controls.enumerated().allSatisfy { index, view in
                controls.dropFirst(index + 1).allSatisfy { !view.frame.intersects($0.frame) }
            })
            if !box.shownMessage.isEmpty {
                check(name + " full warning text fits", box.messageHeight(width: box.messageFrame.width) <= box.messageFrame.height)
                check(name + " text clears all controls", controls.allSatisfy { !box.messageFrame.intersects($0.frame) })
                if let wave = box.controlsWaveFrame {
                    check(name + " text clears wave", !box.messageFrame.intersects(wave))
                }
            }
            captures.append(["file": url.lastPathComponent, "width": box.bounds.width,
                             "height": box.bounds.height, "visible": visible])
            return bitmap
        }
        // RGB assertions use point coordinates in the native view, sampled from the 2x bitmap.
        func hasInk(_ bitmap: NSBitmapImageRep?, within rect: CGRect, where predicate: (NSColor) -> Bool) -> Bool {
            guard let bitmap else { return false }
            let pixels = CGRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
                .intersection(rect.applying(CGAffineTransform(scaleX: 2, y: 2)))
            guard !pixels.isEmpty else { return false }
            for y in Int(pixels.minY)..<Int(pixels.maxY) {
                for x in Int(pixels.minX)..<Int(pixels.maxX) {
                    if let sample = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), predicate(sample) { return true }
                }
            }
            return false
        }
        func button(_ label: String) -> NSButton? {
            hud.box.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == label }
        }
        func visibleRipples(_ bitmap: NSBitmapImageRep?) -> Int {
            guard let bitmap else { return -1 }
            var count = 0, onRing = false
            for x in (bitmap.pixelsWide / 2 + 24)..<bitmap.pixelsWide {
                let isRing = (bitmap.colorAt(x: x, y: bitmap.pixelsHigh / 2)?.alphaComponent ?? 0) > 0.28
                if isRing && !onRing { count += 1 }
                onRing = isRing
            }
            return count
        }
        hud.writing(EnterSend.waitingNote)
        hud.blockedHoldNotice()
        check("blocked hold visibly explains it did not record", hud.box.state == .writing && hud.box.shownMessage.contains("didn’t record"))
        hud.blockedHoldNotice()
        hud.hideAt?.perform()
        check("blocked hold restores the waiting Enter detail", hud.box.state == .writing && hud.box.message == EnterSend.waitingNote)
        hud.writing("Still writing. Quit again for options.", showNotice: true)
        check("timeout quit options visible with closed controls", !hud.box.menuOpen && hud.box.shownMessage.contains("Quit again"))
        hud.rest(); capture("quiet-ink-hidden")
        check("idle hidden by default and frame timer stopped", !hud.wantsVisible && !hud.panel.isVisible && hud.tick == nil)
        check("panel cannot steal text focus", !hud.panel.canBecomeKey && !hud.panel.canBecomeMain)
        check("workshop loads both bundled Instrument Sans weights",
              TalkingBarView.font(15).fontName == "InstrumentSans-Regular" &&
              TalkingBarView.font(15, medium: true).fontName == "InstrumentSans-Medium")
        hud.keepBarOnScreen = true
        let resting = capture("quiet-ink-resting")
        let redInk: (NSColor) -> Bool = { $0.alphaComponent > 0.5 && $0.redComponent > 0.8 && $0.greenComponent < 0.5 }
        check("resting filament remains findable inside its fixed footprint",
              hud.box.bounds.size == CGSize(width: 116, height: 40) && hud.box.workshopFrame == nil &&
              hasInk(resting, within: CGRect(x: 14, y: 18, width: 2, height: 4), where: redInk) &&
              hasInk(resting, within: CGRect(x: 100, y: 18, width: 2, height: 4), where: redInk))
        check("visible idle has no repeating timer", hud.tick == nil)
        hud.keepBarOnScreen = false
        hud.show("", level: true); capture("trial-bottom-listening")
        check("listening runs at 60 frames per second", hud.tick?.timeInterval == 1.0 / 60)
        check("unframed indicator is 116x40", hud.panel.frame.size == CGSize(width: 116, height: 40))
        if let screen = hud.currentScreen {
            check("B above bottom centre", hud.panel.frame.midX == screen.visibleFrame.midX && hud.panel.frame.minY == screen.visibleFrame.minY + TrialBarPlacement.bottomInset)
        }
        for shape in VoiceIndicator.Shape.allCases {
            func points(_ level: CGFloat, phase: Double = 1, reduced: Bool = false) -> [CGPoint] {
                VoiceIndicator.points(shape: shape, stroke: 0, level: level, phase: phase, reducedMotion: reduced)
            }
            let quiet = points(0), speaking = points(0.75)
            check(shape.title + " follows measured level", quiet != speaking)
            check(shape.title + " quiet does not fake speech", quiet == points(0, phase: 8))
            check(shape.title + " reduced motion holds steady", points(0, reduced: true) == points(0.8, phase: 8, reduced: true))
            check(shape.title + " invalid inputs stay finite", points(.nan) == quiet && points(.infinity) == quiet
                  && points(0.75, phase: .infinity) == points(0.75, phase: 0))
            check(shape.title + " fits fixed footprint", speaking.allSatisfy { $0.x >= 0 && $0.x <= 116 && $0.y >= 0 && $0.y <= 40 })
            defaults.set(shape.rawValue, forKey: VoiceIndicator.shapeKey)
            for (name, colour) in [("red", "FF574B"), ("coral", "EE816C"), ("green", "B4E66B"), ("custom", "638CFA")] {
                defaults.set(colour, forKey: VoiceIndicator.colourKey)
                hud.show("", level: true); hud.box.smooth = 0.75
                let wave = capture("wave-" + shape.rawValue + "-" + name)
                check(shape.title + " " + name + " independent colour", VoiceIndicator.hex(hud.box.indicatorColour) == colour)
                check(shape.title + " " + name + " fixed bounds", hud.panel.frame.size == CGSize(width: 116, height: 40))
                if shape == .strokes && name == "red" {
                    check("talking wave has no trailing red dot",
                          wave != nil && !hasInk(wave, within: CGRect(x: 97, y: 16, width: 7, height: 8), where: redInk))
                }
                if shape == .ribbon && name == "red" {
                    check("ribbon has no white inner stripe",
                          wave != nil && !hasInk(wave, within: CGRect(x: 8, y: 4, width: 100, height: 32)) {
                              $0.alphaComponent > 0.85 && $0.greenComponent > 0.52
                          })
                }
            }
            hud.writing(); hud.box.stateAge = 0.12; capture("wave-" + shape.rawValue + "-settling")
        }
        defaults.removeObject(forKey: VoiceIndicator.shapeKey); defaults.removeObject(forKey: VoiceIndicator.colourKey)
        hud.show("", level: true)
        hud.box.smooth = 0.75
        hud.writing("All your words go in now")
        hud.box.stateAge = 0.80; hud.box.reducedMotion = false
        let writing = capture("quiet-ink-finishing")
        check("finishing draws a bare filament without writing text",
              hud.box.shownMessage.isEmpty && hud.box.workshopFrame == nil && writing != nil &&
              hasInk(writing, within: CGRect(x: 10, y: 18, width: 5, height: 4), where: redInk) &&
              !hasInk(writing, within: CGRect(x: 0, y: 26, width: 116, height: 14)) { $0.alphaComponent > 0.14 })
        hud.box.reducedMotion = true
        let quietWriting = capture("quiet-ink-finishing-reduced-motion")
        check("reduced motion finishing has no moving bead",
              quietWriting != nil && !hasInk(quietWriting, within: CGRect(x: 10, y: 16, width: 96, height: 8)) {
                  $0.alphaComponent > 0.8 && $0.greenComponent > 0.65
              } && hasInk(writing, within: CGRect(x: 10, y: 16, width: 96, height: 8)) {
                  $0.alphaComponent > 0.8 && $0.greenComponent > 0.65
              })
        for handsFree in [false, true] {
            // The previous hands-free success notice could also follow another HUD state.
            if handsFree { hud.show("", level: true) }
            hud.hide(handsFree: handsFree)
            hud.box.reducedMotion = false; hud.box.stateAge = handsFree ? 0.49 : 0.34
            let done = capture(handsFree ? "quiet-ink-hands-free-done" : "quiet-ink-hold-done")
            let mintDrop = hasInk(done, within: CGRect(x: 54, y: 32, width: 8, height: 8)) {
                $0.alphaComponent > 0.85 && $0.greenComponent > 0.88 && $0.blueComponent > 0.6
            }
            check(handsFree ? "hands-free done uses twin ripples with no popup" : "hold done uses a single ripple with no popup",
                  hud.box.state == .done && hud.box.handsFreeDone == handsFree && hud.tick?.timeInterval == 1.0 / 60 &&
                  hud.box.message.isEmpty && hud.box.workshopFrame == nil && mintDrop &&
                  visibleRipples(done) == (handsFree ? 2 : 1))
            hud.box.reducedMotion = true
            let still = capture(handsFree ? "quiet-ink-hands-free-reduced-motion" : "quiet-ink-hold-done-reduced-motion")
            check("reduced motion completion paints no moving ripples (hands-free \(handsFree))", visibleRipples(still) == 0)
            hud.hideAt?.perform()
            check("completion returns to rest without a timer (hands-free \(handsFree))", hud.box.state == .resting && hud.tick == nil)
        }
        hud.show("", level: true)
        check("new preference defaults to red ribbon", hud.box.indicatorShape == .ribbon && VoiceIndicator.hex(hud.box.indicatorColour) == "FF574B")
        check("invalid stored shape defaults safely", VoiceIndicator.Shape(rawValue: "other") == nil)
        check("invalid colour defaults safely", VoiceIndicator.hex(VoiceIndicator.colour("not-a-colour")) == "FF574B")
        let initialFrame = hud.panel.frame
        hud.refineCapture(textBox: CGRect(x: 5000, y: 0, width: 100, height: 100), window: nil)
        check("late focus refinement keeps recording steady", hud.panel.frame == initialFrame)
        var finished = 0, cancelled = 0, started = 0, pasted = 0, notes = 0, settings = 0
        hud.onFinish = { finished += 1 }; hud.onCancel = { cancelled += 1 }; hud.onStart = { started += 1 }
        hud.onPaste = { pasted += 1 }; hud.onNotes = { notes += 1 }; hud.onSettings = { settings += 1 }
        hud.box.seconds = 14; hud.box.smooth = 0.75
        hud.perform("options")
        let controlsImage = capture("trial-finish-cancel")
        let waveFrame = hud.box.controlsWaveFrame ?? .zero
        check("one workshop row contains the wave and all controls",
              hud.box.workshopFrame?.height == 56 && hud.box.workshopFrame?.contains(waveFrame) == true &&
              waveFrame.width >= 100 && hud.box.subviews.count == 3 &&
              hud.box.subviews.allSatisfy { $0.frame.midY == waveFrame.midY && !$0.frame.intersects(waveFrame) })
        check("Finish, Cancel and Settings are accessible", ["Finish", "Cancel", "Settings"].allSatisfy { button($0) != nil })
        if let finish = button("Finish")?.frame {
            check("Finish label is centred within its alabaster button",
                  hasInk(controlsImage, within: CGRect(x: finish.midX, y: finish.midY - 4,
                         width: finish.width / 2 - 5, height: 8)) { $0.alphaComponent > 0.95 && $0.redComponent < 0.15 })
        }
        button("Finish")?.performClick(nil)
        check("Finish once through real callback", finished == 1 && !hud.box.menuOpen)
        hud.perform("options"); button("Cancel")?.performClick(nil)
        hud.perform("paste"); hud.perform("notes"); hud.perform("settings")
        check("existing callbacks preserved", cancelled == 1 && pasted == 1 && notes == 1 && settings == 1)
        check("explicit Settings selects indicator choices", SettingsWindow.requestedSection == "Floating bar")
        hud.perform("options")
        let settingsBeforeClick = settings
        button("Settings")?.performClick(nil)
        check("overflow Settings invokes callback once", settings == settingsBeforeClick + 1 && !hud.box.menuOpen)
        hud.box.beginPointer(at: .zero, local: CGPoint(x: 58, y: hud.box.bounds.height-20)); hud.box.endPointer()
        check("wave click opens controls without Settings or finish", hud.box.menuOpen && settings == settingsBeforeClick + 1 && finished == 1)
        hud.dismissForOutsideClick(at: CGPoint(x: hud.panel.frame.midX, y: hud.panel.frame.midY))
        check("inside click does not dismiss controls", hud.box.controlsOpen)
        hud.dismissForOutsideClick(at: CGPoint(x: hud.panel.frame.minX - 1, y: hud.panel.frame.midY))
        check("outside click collapses controls without cancelling", !hud.box.controlsOpen && hud.box.state == .listening && cancelled == 1)
        hud.perform("options")
        let esc = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                  windowNumber: 0, context: nil, characters: "\u{1b}",
                                  charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)
        if let esc { hud.box.keyDown(with: esc) }
        check("Escape collapses controls without cancelling", !hud.box.controlsOpen && hud.box.state == .listening && cancelled == 1)
        defaults.set(true, forKey: "VoiceTrial.showTimer"); hud.layout(animated: false)
        let timerShot = capture("trial-timer")
        check("explicit timer stays 164x40", hud.panel.frame.size == CGSize(width: 164, height: 40))
        let clockBand = CGRect(x: 112, y: 8, width: 52, height: 24)
        check("bare timer reads on a white page", hasInk(timerShot, within: clockBand) {
            $0.alphaComponent * max($0.redComponent, $0.greenComponent, $0.blueComponent) + (1 - $0.alphaComponent) <= 0.55
        })
        check("bare timer reads on a dark page", hasInk(timerShot, within: clockBand) {
            $0.alphaComponent > 0.8 && min($0.redComponent, $0.greenComponent, $0.blueComponent) > 0.85
        })
        defaults.set(false, forKey: "VoiceTrial.showTimer")
        hud.caption("These are the actual words shown on the bar."); capture("trial-live-caption")
        check("live caption does not grow the bar", hud.box.shownMessage.isEmpty && hud.panel.frame.size == CGSize(width: 116, height: 40))
        hud.perform("options"); capture("trial-live-caption-details")
        check("live words available on click", hud.box.shownMessage.contains("actual words"))
        hud.dismissExtras()
        hud.stoppedTyping("Typing stopped (you clicked). 52 words so far, all go in at the end.")
        capture("trial-stopped-typing")
        check("typing-stop status stays discreet", hud.box.shownMessage.isEmpty && hud.listeningActive && hud.panel.frame.size == CGSize(width: 116, height: 40))
        check("typing-stop detail stays accessible", (hud.box.accessibilityValue() as? String)?.contains("you clicked") == true && hud.box.toolTip?.contains("you clicked") == true)
        hud.perform("options"); capture("trial-stopped-typing-details")
        check("stopped typing explained on click", hud.box.shownMessage.contains("you clicked") && hud.listeningActive)
        hud.dismissExtras()
        check("closing details preserves recording", hud.listeningActive && hud.box.message.contains("you clicked") && cancelled == 1)
        hud.writing("All your words go in now")
        hud.box.stateAge = 0.72; hud.box.reducedMotion = false
        capture("trial-writing-detail")
        check("writing stays fixed and details are retained", hud.box.shownMessage.isEmpty && hud.box.message == "All your words go in now" && hud.panel.frame.size == CGSize(width: 116, height: 40))
        hud.perform("options"); capture("trial-writing-controls")
        check("writing details available on click", hud.box.shownMessage == "All your words go in now")
        hud.show("No sound from Scarlett", level: false); capture("trial-no-sound")
        check("no-sound warning preserved", hud.box.shownMessage == "No sound from Scarlett")
        check("terminal warning offers microphone Settings and dismiss in one row",
              button("Check microphone") != nil && button("Dismiss microphone warning") != nil &&
              hud.box.workshopFrame?.height == 56 &&
              hud.box.subviews.allSatisfy { $0.frame.midY == hud.box.messageFrame.midY })
        let beforeMic = settings
        button("Check microphone")?.performClick(nil)
        check("Check microphone opens Talking without clearing warning", settings == beforeMic+1 && SettingsWindow.requestedSection == "Talking" && hud.box.state == .needs)
        button("Dismiss microphone warning")?.performClick(nil)
        check("terminal warning dismiss returns to rest", hud.box.state == .resting)
        SettingsWindow.requestedSection = nil
        hud.show("", level: true)
        hud.box.state = .needs; hud.box.message = "No sound from Scarlett. Check the microphone connection."
        hud.perform("options"); capture("trial-live-no-sound-controls")
        check("live warning exposes labelled controls", ["Finish", "Cancel", "Settings"].allSatisfy { button($0) != nil })
        button("Finish")?.performClick(nil)
        check("live warning Finish retains real callback", finished == 2 && hud.listeningActive)
        hud.perform("options")
        button("Cancel")?.performClick(nil)
        check("live warning Cancel retains real callback", cancelled == 2)
        let warningDismissed = hud.dismissExtras()
        check("live warning dismissal cannot cancel recording", !warningDismissed && hud.box.state == .needs && cancelled == 2)
        button("Dismiss microphone warning")?.performClick(nil)
        check("warning X hides this silence warning without cancelling",
              hud.box.state == .listening && hud.listeningActive && hud.silenceWarningDismissed && cancelled == 2)
        let longMic = String(repeating: "Scarlett USB Audio Interface ", count: 5)
        hud.show("No sound from " + longMic, level: false)
        capture("trial-long-microphone-name")
        var answer: Bool?
        hud.ask("Your words are kept. Copy them?", yes: "Copy", no: "Throw away") { answer = $0 }
        capture("trial-recovery")
        check("recovery buttons fit", hud.box.choices == ["Copy", "Throw away"] && hud.box.subviews.count >= 2)
        hud.dismissExtras(); check("dismiss never answers recovery", answer == nil && hud.dismissedQuestion)
        hud.ask("Copy words?", yes: "Copy", no: "Keep") { answer = $0 }
        (hud.box.subviews.first { ($0 as? NSButton)?.title == "Copy" } as? NSButton)?.performClick(nil)
        check("native Copy invokes original recovery callback", answer == true)
        hud.ask("Your words are kept.", yes: "Copy", no: "Throw away") { answer = $0 }
        (hud.box.subviews.first { ($0 as? NSButton)?.title == "Throw away" } as? NSButton)?.performClick(nil)
        check("native Throw away invokes original recovery callback", answer == false)
        let narrow = TalkingBarView(frame: .zero)
        narrow.state = .message
        narrow.message = String(repeating: "Your words are kept. ", count: 8)
        narrow.choices = ["Copy all of my words", "Keep the words for later"]
        let narrowSize = narrow.desiredSize(maxWidth: 248)
        narrow.frame = CGRect(origin: .zero, size: narrowSize); narrow.rebuildControls()
        capture("trial-recovery-narrow", view: narrow)
        check("narrow recovery choices stay within surface", narrow.subviews.count == 2 && narrow.subviews.allSatisfy { narrow.bounds.contains($0.frame) })
        check("narrow recovery choices wrap without overlap", narrow.subviews.count == 2 &&
              narrow.subviews[0].frame.maxY < narrow.subviews[1].frame.minY)
        check("narrow recovery text clears choices", narrow.subviews.allSatisfy { !narrow.messageFrame.intersects($0.frame) })
        let priorAppearance = VoiceAppearance.selection
        for appearance in ["light", "dark", "colour"] {
            VoiceAppearance.apply(appearance)
            let colour = TalkingBarView.surface.usingColorSpace(.sRGB)!
            check("overlay stays dark with " + appearance + " windows", max(colour.redComponent, colour.greenComponent, colour.blueComponent) < 0.1)
        }
        VoiceAppearance.apply(priorAppearance)
        hud.show("", level: true)
        if let screen = hud.currentScreen {
            hud.placements.save(center: CGPoint(x: screen.visibleFrame.minX + 20, y: screen.visibleFrame.midY),
                                on: hud.displayID(screen), visible: screen.visibleFrame, dock: true)
            hud.rest(); capture("trial-edge-tab")
            check("docked idle retrievable with keep off", hud.wantsVisible && hud.box.tucked && hud.panel.frame.width == 12)
            hud.perform("reveal"); capture("trial-edge-revealed")
            check("tab reveal is functional", !hud.box.tucked && hud.panel.frame.width == 116)
            hud.show("", level: true); capture("trial-edge-recording")
            check("recording never tucked", !hud.box.tucked && hud.panel.frame.width == 116)
            hud.perform("centre"); capture("trial-centre-again")
            check("centre clears only current placement", hud.placements.position(on: hud.displayID(screen)) == nil && hud.panel.frame.width == 116)
            // Fix A: bare-mark transitions never block on animated panel resizes; framed surfaces still may.
            hud.show("", level: true); hud.writing(); hud.hide(); hud.show("", level: true)
            check("press during Done resizes at once", !hud.resizeAnimatable && hud.panel.frame.height == 40)
            defaults.set(true, forKey: "VoiceTrial.showTimer")
            hud.show("", level: true); hud.writing()
            check("timed release resizes at once", !hud.resizeAnimatable && hud.panel.frame.width == 116)
            defaults.set(false, forKey: "VoiceTrial.showTimer")
            hud.keepBarOnScreen = true
            hud.show("", level: true); hud.writing(); hud.hide(); hud.hideAt?.perform()
            check("Done returns to visible rest at once", hud.box.state == .resting && !hud.resizeAnimatable && hud.panel.frame.height == 40)
            hud.keepBarOnScreen = false
            hud.flash("Didn’t catch that", for: 2.5); hud.show("", level: true)
            check("press over a notice resizes at once", !hud.resizeAnimatable)
            hud.show("", level: true); hud.perform("options")
            check("controls row may still animate open", hud.resizeAnimatable)
            hud.dismissExtras()
            hud.show("No sound from Scarlett", level: false)
            check("notice may still animate open", hud.resizeAnimatable)
            // Fix D: Done ripple canvas centres on the rail's own centre at every saved placement.
            let id = hud.displayID(screen), visible = screen.visibleFrame
            hud.keepBarOnScreen = true
            let anchorCases: [(String, CGFloat?)] = [
                ("default", nil), ("bottom", visible.minY + 20), ("middle", visible.midY), ("top", visible.maxY - 20)
            ]
            for (name, y) in anchorCases {
                if let y {
                    hud.placements.save(center: CGPoint(x: visible.midX, y: y), on: id, visible: visible, dock: false)
                } else {
                    hud.placements.reset(id)
                }
                hud.show("", level: true); hud.writing()
                let wx = hud.panel.frame.midX, wy = hud.panel.frame.midY
                hud.hide()
                let dx = hud.panel.frame.midX, dy = hud.panel.frame.midY, dh = hud.panel.frame.height
                hud.hideAt?.perform()
                let rx = hud.panel.frame.midX, ry = hud.panel.frame.midY
                check("ink holds its place through finishing, Done and rest (\(name))",
                      wy == dy && dy == ry && wx == dx && dx == rx && dh == QuietInkMotion.completionHeight)
            }
            hud.placements.reset(id)
            hud.keepBarOnScreen = false
        }
        hud.keepBarOnScreen = true; hud.rest(); hud.perform("start")
        check("idle click original start", started == 1)
        hud.writing()
        check("writing runs at 60 frames per second", hud.tick?.timeInterval == 1.0 / 60)
        hud.shutdown()
        check("shutdown stops active frame timer and hides bar", hud.tick == nil && !hud.wantsVisible)
        defaults.removePersistentDomain(forName: suite)
        let result: [String: Any] = ["passed": passed, "failed": failed, "captures": captures,
            "scope": "Offscreen native trial. No physical multi-display, recording, insertion, media or installation proof."]
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: directory.appendingPathComponent("verification.json"))
        }
        print("Native trial HUD checks: \(passed) passed, \(failed) failed")
        return failed == 0 ? 0 : 1
    }

    func shutdown() {
        hideAt?.cancel(); tick?.invalidate(); tick = nil; wantsVisible = false; panel.orderOut(nil)
        box.layer?.removeAnimation(forKey: Self.restBreathKey)
        monitors.forEach(NSEvent.removeMonitor); monitors.removeAll()
        if let screenWatch { NotificationCenter.default.removeObserver(screenWatch) }; screenWatch = nil
        preferenceWatches.forEach(NotificationCenter.default.removeObserver); preferenceWatches.removeAll()
    }
}

private final class TalkingBarPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func animationResizeTime(_ newFrame: NSRect) -> TimeInterval { 0.28 }
}
