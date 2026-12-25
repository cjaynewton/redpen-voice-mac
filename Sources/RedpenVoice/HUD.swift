import AppKit
import ApplicationServices
import VoiceCore
import QuartzCore

/// One nonactivating piece for recording, writing, messages and the user's options.
@MainActor
final class HUD {
    struct Screen: Equatable {
        let id: UInt32
        let frame: CGRect
        let visibleFrame: CGRect

        init(id: UInt32, frame: CGRect, visibleFrame: CGRect) {
            self.id = id; self.frame = frame; self.visibleFrame = visibleFrame
        }

        var isUsable: Bool {
            func drawable(_ rect: CGRect) -> Bool {
                !rect.isInfinite && rect.width > 0 && rect.height > 0
                    && [rect.minX, rect.minY, rect.maxX, rect.maxY, rect.width, rect.height].allSatisfy(\.isFinite)
            }
            return id != 0 && drawable(frame) && drawable(visibleFrame)
        }

        init(_ screen: NSScreen) {
            self.init(id: (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0,
                      frame: screen.frame, visibleFrame: screen.visibleFrame)
        }
    }

    struct Presentation {
        let isVisible: () -> Bool
        let setVisible: (Bool) -> Void
    }

    struct Environment {
        var screens: () -> [Screen] = { NSScreen.screens.map(Screen.init) }
        var pointer: () -> CGPoint = { NSEvent.mouseLocation }
        var clock: () -> Double = { ProcessInfo.processInfo.systemUptime }
        var reduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
        var enqueue: (Double, DispatchWorkItem) -> Void = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
        var notifications = NotificationCenter.default
        var workspaceNotifications = NSWorkspace.shared.notificationCenter
        var presentation: Presentation?
    }

    private let environment: Environment
    private var panelVisible: Bool { environment.presentation?.isVisible() ?? panel.isVisible }
    private func orderFront() {
        if let presentation = environment.presentation { presentation.setVisible(true) }
        else if observesEvents { panel.orderFrontRegardless() }
    }
    private func orderOut() {
        if let presentation = environment.presentation { presentation.setVisible(false) }
        else { panel.orderOut(nil) }
    }

    var style = "pen" { didSet { if panelVisible { layout() } } }
    var onSmallTalkingBar: (Bool) -> Void = { _ in }
    var smallTalkingBar = false { didSet { layout(animated: false) } }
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
            if oldValue != keepBarOnScreen && isResting { rest() }
        }
    }
    /// Also tracked by offscreen checks, where ordering a real desktop window is deliberately disabled.
    private(set) var wantsVisible = false
    private var isResting: Bool { box.state != .done && (!wantsVisible || box.state == .resting) }
    var onDismissPopup: () -> Bool = { false }
    /// Told whenever the bar goes back to idle, however it got there (Esc, a click, a timeout, a finish).
    var onRested: () -> Void = {}
    private var stuckSince: Date?
    var menuAvailability: () -> (finish: Bool, cancel: Bool, paste: Bool) = { (true, true, true) }
    var talkKey = "Fn" { didSet { box.talkKey = talkKey } }
    let panel: NSPanel
    let box = TalkingBarView(frame: .zero)
    private var hideAt: DispatchWorkItem?
    private var fadeOut: DispatchWorkItem?
    private var tick: Timer?
    private var started = 0.0, changed = 0.0, lastTick = 0.0
    private var captionText = ""
    private var typingStopped = false
    var isTypingStopped: Bool { typingStopped }
    private var selectedDisplayID: UInt32?
    private var laidOutScreen: Screen?
    private var gestureScreen: Screen?
    private var startBox: CGRect?
    private var wordAction: ((Bool) -> Void)?
    private var waitAction: ((Bool) -> Void)?
    var isAsking: Bool { waitAction != nil }
    private var dismissedQuestion = false
    private var latest: CGFloat = 0, silentFor = 0.0
    private var silenceWarningDismissed = false
    private var listeningActive = false {
        didSet { if oldValue && !listeningActive { logListeningFrameGaps() } }
    }
    private var listeningFrames = 0
    private var listeningGapsOver25 = 0
    private var monitors: [Any] = []
    private var observations: [(NotificationCenter, NSObjectProtocol)] = []
    private var recovery: DispatchWorkItem?
    private var settledRecovery: DispatchWorkItem?
    private var recoveryPending = false
    private var recenter: Recenter?
    private var recenteredDisplayID: UInt32?
    private var isShutdown = false

    private enum Recenter {
        case selected
        case display(UInt32)
    }
    var placements = TrialBarPlacement()
    private var dragCenter: CGPoint?
    private var edgeRevealed = false
    private let defaults: UserDefaults
    private let observesEvents: Bool
    private var frozen = false
    private var resize: Resize?
    private var offscreenTime: Double?
    private var offscreenViewport: CGRect?
    private var offscreenReduceMotion: Bool?
    private var now: Double { offscreenTime ?? environment.clock() }
    private var reduceMotion: Bool { offscreenReduceMotion ?? environment.reduceMotion() }

    private struct Resize {
        let from: CGRect
        let to: CGRect
        let began: Double
        let moveDuration: Double
        let outgoingOpacity: CGFloat
        let showsDetails: Bool

        var fadeOutDuration: Double { outgoingOpacity > 0 ? QuietInkMotion.detailsFadeDuration : 0 }
        var moveEnd: Double { fadeOutDuration + moveDuration }
        var end: Double { moveEnd + (showsDetails ? QuietInkMotion.detailsFadeDuration : 0) }
    }

    private static let doneFadeKey = "obsidianDoneFade"
    private static let restBreathKey = "quietInkRestBreath"
    private static let visibilityKey = "quietInkVisibility"
    private var showTimer: Bool { defaults.bool(forKey: "VoiceTrial.showTimer") }
    private var tuckAtEdge: Bool { (defaults.object(forKey: "VoiceTrial.tuckAtEdge") as? Bool) ?? true }
    private func usableScreens() -> [Screen] { environment.screens().filter(\.isUsable) }

    private func selectedScreen(in screens: [Screen]) -> Screen? {
        screens.first { $0.id == selectedDisplayID }
    }

    private func pointerScreen(in screens: [Screen]) -> Screen? {
        let pointer = environment.pointer()
        return screens.first { $0.frame.contains(pointer) }
    }

    private var currentScreen: Screen? {
        let screens = usableScreens()
        return selectedScreen(in: screens) ?? pointerScreen(in: screens) ?? screens.first
    }

    private func idleVisible(on screen: Screen?) -> Bool {
        // An unavailable snapshot cannot establish that a previously selected dock disappeared.
        let id = screen?.id ?? selectedDisplayID ?? laidOutScreen?.id
        return keepBarOnScreen || (tuckAtEdge && id.flatMap { placements.position(on: $0)?.edge } != nil)
    }

    /// Key-down must not wait for Accessibility. The initial screen stays fixed until the next dictation.
    func flushInitialDisplay() {
        guard !recoveryPending else { return }
        panel.displayIfNeeded()
        CATransaction.flush()
    }

    func captureImmediately() {
        let screens = usableScreens()
        startBox = nil
        if let screen = pointerScreen(in: screens) ?? screens.first {
            selectedDisplayID = screen.id
        }
    }

    func refineCapture(textBox: CGRect?, window: CGRect?) {
        let screens = environment.screens()
        guard let primary = screens.first else { return }
        startBox = textBox.map { BarScreen.fromAccessibility($0, primaryTop: primary.frame.maxY) }
        let choice = BarScreen.choose(screens: screens.map(\.frame), textBox: startBox,
                                     window: window.map { BarScreen.fromAccessibility($0, primaryTop: primary.frame.maxY) },
                                     pointer: environment.pointer())
        // A late AX result cannot move a visible dictation, writing progress or recovery notice.
        if isResting {
            if let choice { selectedDisplayID = screens[choice.index].id }
            if wantsVisible && panelVisible { place() }
        }

    }

    func captureScreen(textBox: CGRect?) {
        let screens = environment.screens()
        startBox = nil
        guard let primary = screens.first else { return }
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
                                     pointer: environment.pointer())
        if let choice {
            selectedDisplayID = screens[choice.index].id
            Log.note("bar: on screen \(choice.index + 1) (\(choice.reason))")
        }
    }

    init(defaults: UserDefaults = .standard, observesEvents: Bool = true, environment: Environment? = nil) {
        self.environment = environment ?? Environment()
        self.defaults = defaults; self.observesEvents = observesEvents
        panel = TalkingBarPanel(contentRect: NSRect(origin: .zero, size: QuietInkMotion.restingSize),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        TalkingBarView.registerFonts()
        panel.level = .statusBar; panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hasShadow = true; panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        box.frame = panel.contentView!.bounds; box.autoresizingMask = [.width, .height]
        box.wantsLayer = observesEvents || self.environment.presentation != nil
        panel.contentView = box
        box.onAction = { [weak self] in self?.perform($0) }
        box.onReveal = { [weak self] reveal in
            guard let self else { return }
            self.edgeRevealed = reveal; self.layout(animated: false)
            if reveal { self.breatheAtRest() }
            else { self.box.layer?.removeAnimation(forKey: Self.restBreathKey) }
        }
        box.dragAnchor = { [weak self] frame in
            guard let self else { return CGPoint(x: frame.midX, y: frame.midY) }
            self.gestureScreen = self.laidOutScreen
            guard self.box.framed || self.resize != nil, let screen = self.laidOutScreen else {
                return CGPoint(x: frame.midX, y: frame.midY)
            }
            let compact = self.placements.frame(on: screen.id,
                                                visible: self.offscreenViewport ?? screen.visibleFrame,
                                                size: QuietInkMotion.talkingSize)
            return CGPoint(x: compact.midX, y: compact.midY)
        }
        box.onDrag = { [weak self] center, ended in
            guard let self else { return }
            let screens = self.usableScreens()
            if self.cancelStaleGesture(on: screens) { return }
            let current = self.selectedScreen(in: screens) ?? self.pointerScreen(in: screens) ?? screens.first
            let screen = ended ? current : screens.first { $0.frame.contains(center) } ?? current
            guard let screen else { return }
            self.box.menuOpen = false
            self.selectedDisplayID = screen.id
            self.dragCenter = ended ? nil : center
            self.edgeRevealed = !ended
            if ended {
                self.gestureScreen = nil
                // Docking still looks at the clamped panel. The saved position uses the compact anchor.
                self.placements.save(center: center, on: screen.id,
                                     visible: self.offscreenViewport ?? screen.visibleFrame,
                                     dock: true, dockAtX: self.panel.frame.midX)
            }
            self.layout(on: screen, animated: false)
        }
        for name in ["VoiceTrialBarPreferencesChanged", "VoiceAppearanceChanged"] {
            observe(Notification.Name(name), on: self.environment.notifications) { hud, _ in
                if hud.isResting { hud.updateIdleVisibility() }
                hud.layout(animated: false)
            }
        }
        observe(Notification.Name("VoiceTrialBarCentreAgain"), on: self.environment.notifications) { hud, note in
            hud.recenter = (note.object as? NSNumber).map { .display($0.uint32Value) } ?? .selected
            hud.queueRecovery()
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
        }
        if observesEvents || self.environment.presentation != nil {
            observe(NSApplication.didChangeScreenParametersNotification, on: self.environment.notifications) { hud, _ in
                hud.queueRecovery()
            }
            for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                         NSWorkspace.activeSpaceDidChangeNotification] {
                observe(name, on: self.environment.workspaceNotifications) { hud, _ in hud.queueRecovery() }
            }
        }
    }

    private func observe(_ name: Notification.Name, on center: NotificationCenter,
                         action: @escaping (HUD, Notification) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, !self.isShutdown else { return }
                action(self, note)
            }
        }
        observations.append((center, token))
    }

    private func queueRecovery() {
        if recovery == nil {
            let work = DispatchWorkItem { [weak self] in
                self?.recovery = nil
                self?.recoverPresentation()
            }
            recovery = work
            environment.enqueue(0, work)
        }
        // WindowServer can settle its ordering after the first notification and layout.
        settledRecovery?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.settledRecovery = nil
            self?.recoverPresentation()
        }
        settledRecovery = work
        environment.enqueue(0.18, work)
    }

    func recoverIfPending() {
        if recoveryPending && recovery == nil { recoverPresentation() }
    }

    private func deferPresentation() {
        recoveryPending = true
        resize = nil
        updateFrameTimer()
    }

    @discardableResult
    private func cancelStaleGesture(on screens: [Screen]) -> Bool {
        guard let gestureScreen,
              !screens.contains(gestureScreen) || laidOutScreen.map({ !screens.contains($0) }) == true else {
            return false
        }
        box.resetPointerGesture()
        dragCenter = nil
        self.gestureScreen = nil
        edgeRevealed = false
        return true
    }

    private func recoverPresentation() {
        guard !isShutdown else { return }
        let screens = usableScreens()
        cancelStaleGesture(on: screens)
        let selected = selectedScreen(in: screens)
        let pointer = pointerScreen(in: screens)
        let screen: Screen?
        if isResting {
            switch recenter {
            case .display(let id): screen = screens.first { $0.id == id } ?? pointer ?? selected ?? screens.first
            case .selected: screen = selected ?? pointer ?? screens.first
            case nil:
                screen = screens.first { $0.id == recenteredDisplayID } ?? pointer ?? selected ?? screens.first
            }
        } else {
            screen = selected ?? pointer ?? screens.first
        }
        guard let screen else {
            deferPresentation()
            return
        }
        recoveryPending = false
        selectedDisplayID = screen.id
        if laidOutScreen?.id != screen.id {
            box.resetPointerGesture()
            gestureScreen = nil
            dragCenter = nil
            edgeRevealed = false
        }
        if recenter != nil {
            placements.reset(screen.id)
            edgeRevealed = false
            recenter = nil
            recenteredDisplayID = screen.id
        }
        if recovery == nil && settledRecovery == nil { recenteredDisplayID = nil }
        if isResting, wantsVisible != idleVisible(on: screen) {
            rest(on: screen, recovering: true)
        } else if wantsVisible {
            layout(on: screen, animated: false)
            if box.state != .done { present(recovering: true) }
        }
    }

    /// Idle is hidden by default. The optional resting tab never counts as a pending warning/question.
    func rest() { rest(on: currentScreen) }

    private func rest(on screen: Screen?, recovering: Bool = false) {
        guard !isShutdown else { return }
        if screen == nil { deferPresentation() }
        let appearing = !wantsVisible && box.state == .done && !box.reducedMotion
        hideAt?.cancel(); hideAt = nil; tick?.invalidate(); tick = nil
        listeningActive = false
        typingStopped = false; captionText = ""; wordAction = nil; waitAction = nil; dismissedQuestion = false
        edgeRevealed = false
        if idleVisible(on: screen) {
            clearRestingView()
            transition(.resting, on: screen, appearing: appearing, recovering: recovering)
            if !appearing && !recovering && screen != nil { breatheAtRest() }
        } else {
            wantsVisible = false
            resize = nil
            if fadeOut == nil {
                box.layer?.removeAnimation(forKey: Self.restBreathKey)
                let hide: (HUD) -> Void = { hud in
                    hud.fadeOut = nil
                    hud.orderOut()
                    hud.clearRestingView()
                }
                if panelVisible, !reduceMotion, let layer = box.layer {
                    // Keep the drawing for its fade. The HUD is already idle and cannot take a click.
                    startDismissal(on: layer)
                    let work = DispatchWorkItem { [weak self] in if let self { hide(self) } }
                    fadeOut = work
                    environment.enqueue(QuietInkMotion.visibilityDuration, work)
                } else { hide(self) }
            }
        }
        stuckSince = nil
        onRested()
    }

    private func clearRestingView() {
        box.state = .resting; box.stateAge = 0
        box.message = ""; box.choices = []; box.menuOpen = false; box.success = false
    }

    @discardableResult
    private func fadePanel(_ layer: CALayer, from opacity: Float, to target: Float) -> CABasicAnimation {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = target
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = opacity
        fade.toValue = target
        fade.duration = QuietInkMotion.visibilityDuration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(fade, forKey: Self.visibilityKey)
        CATransaction.commit()
        return fade
    }

    @discardableResult
    private func startDismissal(on layer: CALayer) -> CABasicAnimation {
        panel.ignoresMouseEvents = true
        let opacity = layer.presentation()?.opacity ?? layer.opacity
        layer.removeAnimation(forKey: Self.doneFadeKey)
        let fade = fadePanel(layer, from: opacity, to: 0)
        CATransaction.flush()
        return fade
    }

    private func preparePanelForPresentation(appearing: Bool = false) {
        let wasDismissing = fadeOut != nil
        fadeOut?.cancel(); fadeOut = nil
        panel.ignoresMouseEvents = box.state == .done
        guard let layer = box.layer else { return }
        let wasDone = layer.animation(forKey: Self.doneFadeKey) != nil
        layer.removeAnimation(forKey: Self.doneFadeKey)
        if !box.reducedMotion && (appearing || box.state != .resting && (!panelVisible || wasDismissing)) {
            fadePanel(layer, from: wasDismissing ? (layer.presentation()?.opacity ?? 0) : 0, to: 1)
        } else if wasDone || wasDismissing || !panelVisible || layer.opacity == 0 {
            layer.removeAnimation(forKey: Self.visibilityKey)
            layer.opacity = 1
        }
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
        guard isResting else { return }
        let screen = currentScreen
        if wantsVisible != idleVisible(on: screen) { rest(on: screen) }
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
            logListeningFrameGaps()
            started = now; captionText = text; box.words = 0; box.seconds = 0
            latest = 0; box.smooth = 0; silentFor = 0; silenceWarningDismissed = false
        }
        transition(level ? .listening : text.hasPrefix("No sound from ") ? .needs : .message)
        if observesEvents { StartTrace.note(.barOrdered, gesture: traceID, value: panelVisible ? 1 : 0) }
    }

    func writing(_ note: String = "", showNotice: Bool = false) {
        box.showsWritingNotice = showNotice
        listeningActive = false
        wordAction = nil; waitAction = nil; dismissedQuestion = false; box.choices = []
        hideAt?.cancel(); hideAt = nil; box.menuOpen = false
        box.message = note; box.success = false
        if wantsVisible && box.state == .writing { layout() }
        else { transition(.writing) }
    }
    static let loadingMessage = "Redpen is still loading"

    func blockedHoldNotice() {
        let message = "That hold didn’t record. Release the key and try again."
        guard wantsVisible, box.state == .writing else { flash(message, for: 3); return }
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
        guard wantsVisible, box.state == .listening else { return }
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
        guard wantsVisible, box.state == .listening else { return }
        box.message = line; layout()
    }

    /// Resume the existing listening bar without resetting its timer or drawing.
    func resumeTyping(_ line: String) {
        typingStopped = false
        listeningCaption(line)
    }
    private func listen() {
        if !wantsVisible || (box.state != .listening && box.state != .needs) { show("", level: true) }
    }

    func flash(_ text: String, ok: Bool = false, for seconds: Double = 1.2) {
        show(text, level: false, ok: ok)
        schedule(after: seconds) { $0.rest() }
    }
    /// Both success paths use the same brief confirmation.
    func hide(handsFree: Bool = false) {
        guard handsFree || (wantsVisible && box.state == .writing) else { rest(); return }
        listeningActive = false
        box.message = ""; box.choices = []; box.menuOpen = false
        transition(.done)
        if let layer = box.layer, !box.reducedMotion {
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [1, 1, 0]
            fade.keyTimes = [0, NSNumber(value: QuietInkMotion.doneFadeStart / QuietInkMotion.doneDuration), 1]
            fade.duration = QuietInkMotion.doneDuration
            fade.timingFunctions = [CAMediaTimingFunction(name: .linear), CAMediaTimingFunction(name: .easeInEaseOut)]
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = 0
            layer.removeAnimation(forKey: Self.visibilityKey)
            layer.add(fade, forKey: Self.doneFadeKey)
            CATransaction.commit()
            CATransaction.flush()
        }
        schedule(after: QuietInkMotion.doneDuration) { $0.completeDone() }
    }

    private func completeDone() {
        orderOut()
        wantsVisible = false
        resize = nil
        tick?.invalidate(); tick = nil
        if idleVisible(on: currentScreen) && !box.reducedMotion {
            schedule(after: QuietInkMotion.doneRestDelay) { $0.rest() }
        } else { rest() }
    }
    @discardableResult
    func suggest(_ word: String, action: @escaping (Bool) -> Void) -> Bool {
        guard isResting, !wantsVisible || !box.menuOpen else { return false }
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
        guard isAsking, panelVisible, panel.frame.contains(NSEvent.mouseLocation) else { return false }
        onWaitingEscape()
        return true
    }

    /// Dismissal never answers a recovery question, cancels recording, or consumes another app's typing.
    @discardableResult
    func dismissExtras() -> Bool {
        let popupClosed = onDismissPopup()
        guard wantsVisible else { return popupClosed }
        if box.menuOpen { box.menuOpen = false; layout(); return true }
        if box.state == .writing, box.showsWritingNotice {
            box.showsWritingNotice = false
            layout()
            return true
        }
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
    func perform(_ action: String) {
        guard wantsVisible else { return }
        if action == "reveal" {
            edgeRevealed = true; layout(animated: false); breatheAtRest(); return
        }
        if action == "centre" {
            if let screen = currentScreen { placements.reset(screen.id) }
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
        transition(state, on: currentScreen)
    }

    private func transition(_ state: TalkingBar.State, on screen: Screen?,
                            appearing: Bool = false, recovering: Bool = false) {
        guard !isShutdown else { return }
        let wasVisible = wantsVisible
        let freshPress = state == .listening && (box.state != .resting || fadeOut != nil ||
            (resize != nil && panel.frame.width > QuietInkMotion.talkingSize.width))
        box.layer?.removeAnimation(forKey: Self.restBreathKey)
        box.state = state; changed = now; box.stateAge = 0
        wantsVisible = true
        box.reducedMotion = reduceMotion
        if let screen {
            selectedDisplayID = screen.id
            recoveryPending = false
            layout(on: screen, animated: !recovering && !freshPress && state != .done, wasVisible: wasVisible)
            present(appearing: appearing, recovering: recovering)
        } else {
            // The new state owns the bar even when it cannot be presented yet.
            fadeOut?.cancel(); fadeOut = nil
            deferPresentation()
        }
        tick?.invalidate(); tick = nil
        lastTick = changed
        updateFrameTimer()
    }

    private func present(appearing: Bool = false, recovering: Bool = false) {
        guard observesEvents || environment.presentation != nil else { return }
        if recovering {
            fadeOut?.cancel(); fadeOut = nil
            panel.ignoresMouseEvents = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            box.layer?.removeAnimation(forKey: Self.visibilityKey)
            box.layer?.removeAnimation(forKey: Self.doneFadeKey)
            box.layer?.opacity = 1
            CATransaction.commit()
        } else {
            preparePanelForPresentation(appearing: appearing)
        }
        orderFront()
        if recovering || box.state == .writing { flushInitialDisplay() }
    }

    private func updateFrameTimer() {
        let needsTicks = wantsVisible && (resize != nil || listeningActive || box.state == .writing || box.state == .done)
        if needsTicks, tick == nil {
            let t = Timer(timeInterval: QuietInkMotion.frameInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.frame() }
            }
            RunLoop.main.add(t, forMode: .common); tick = t
        } else if !needsTicks {
            tick?.invalidate(); tick = nil
        }
    }

    func frame() {
        guard !frozen else { return }
        let timestamp = now, gap = timestamp - lastTick
        let delta = max(0, min(0.2, gap))
        lastTick = timestamp
        box.stateAge = timestamp - changed
        if box.reducedMotion != reduceMotion {
            box.reducedMotion = reduceMotion
            if reduceMotion { layout(animated: false) }
        }
        advanceResize(at: timestamp)
        if listeningActive && (box.state == .listening || box.state == .needs) {
            listeningFrames += 1
            if gap > 0.025 { listeningGapsOver25 += 1 }
            box.smooth = QuietInkMotion.listeningLevel(box.smooth, toward: latest, elapsed: delta)
            box.phase += delta * (0.58 + sqrt(box.smooth) * 3.85)
            box.seconds = max(0, Int(timestamp - started))
            if latest < 0.02 { silentFor += delta }
            else { silentFor = 0; silenceWarningDismissed = false }
            let silent = silentFor > 1.5 && !micName.isEmpty && !silenceWarningDismissed
            if silent && box.state == .listening {
                changed = timestamp; box.stateAge = 0
                box.state = .needs; box.message = "No sound from \(micName)"; layout()
            } else if !silent && box.state == .needs && !box.success {
                changed = timestamp; box.stateAge = 0
                box.state = .listening; box.message = captionText; layout()
            }
        }
        box.needsDisplay = true
        updateFrameTimer()
    }

    private func logListeningFrameGaps() {
        guard listeningFrames > 0 else { return }
        let samples = listeningFrames, over25 = listeningGapsOver25
        listeningFrames = 0; listeningGapsOver25 = 0
        DispatchQueue.global(qos: .utility).async {
            Log.note("bar frame gaps: samples=\(samples) over25=\(over25)")
        }
    }
    private func schedule(after seconds: Double, action: @escaping (HUD) -> Void) {
        hideAt?.cancel()
        let work = DispatchWorkItem { [weak self] in if let self { action(self) } }
        hideAt = work; environment.enqueue(seconds, work)
    }
    private func layout(animated: Bool = true) {
        guard !isShutdown else { return }
        guard let screen = currentScreen else { deferPresentation(); return }
        layout(on: screen, animated: animated)
    }

    private func layout(on screen: Screen, animated: Bool, wasVisible: Bool? = nil) {
        guard wantsVisible || !panelVisible else { return }
        let changedDisplay = laidOutScreen?.id != screen.id
        laidOutScreen = screen
        let id = screen.id, visible = offscreenViewport ?? screen.visibleFrame
        box.canKeepBar = listeningActive
        box.showTimer = showTimer
        box.indicatorShape = VoiceIndicator.shape(defaults)
        box.indicatorColour = VoiceIndicator.colour(defaults.string(forKey: VoiceIndicator.colourKey) ?? VoiceIndicator.defaultColour)
        let dragging = dragCenter != nil
        box.tucked = box.state == .resting && placements.position(on: id)?.edge != nil && tuckAtEdge && !edgeRevealed && !dragging
        box.setAccessibilityHelp(box.tucked ? "Voice is tucked here. Click or hover to reveal it." : "Drag to move. Click the mark for recording controls. Right-click for more options.")
        box.updateAccessibility()
        let size = box.desiredSize(maxWidth: visible.width)
        var layoutPlacements = placements
        if let dragCenter { layoutPlacements.save(center: dragCenter, on: id, visible: visible, dock: false) }
        var target = layoutPlacements.frame(on: id, visible: visible, size: size,
                                            anchoredTo: box.framed ? QuietInkMotion.talkingSize : nil)
        if !box.tucked && !box.framed && layoutPlacements.position(on: id) == nil {
            let baseline = visible.minY + TrialBarPlacement.bottomInset + QuietInkMotion.talkingSize.height / 2
            target.origin.y = min(max(visible.minY, baseline - target.height / 2), visible.maxY - target.height)
        }
        let onScreen = panelVisible || (offscreenTime != nil && (wasVisible ?? wantsVisible))
        let canAnimate = animated && !changedDisplay && onScreen && !dragging && !box.tucked && !box.reducedMotion && !frozen
        if canAnimate, let resize, resize.to == target, resize.showsDetails == box.framed {
            if box.workshopFrame != nil && !box.dismissingDetails { box.rebuildControls() }
            return
        }
        if canAnimate, panel.frame != target {
            let outgoingOpacity = box.workshopFrame == nil ? 0 : box.detailsOpacity
            let duration: Double = box.controlsOpen ? 0.09 : box.framed ? 0.12 : 0.135
            let animation = Resize(from: panel.frame, to: target, began: now, moveDuration: duration,
                                   outgoingOpacity: outgoingOpacity, showsDetails: box.framed)
            resize = animation
            box.dismissingDetails = outgoingOpacity > 0
            advanceResize(at: animation.began)
        } else {
            resize = nil
            setBarFrame(target)
            box.dismissingDetails = false
            box.detailsOpacity = 1
            box.rebuildControls()
        }
        box.needsDisplay = true
        updateFrameTimer()
    }

    private func setBarFrame(_ frame: CGRect) {
        guard panel.frame != frame else { return }
        panel.setFrame(frame, display: false)
    }

    private func advanceResize(at timestamp: Double) {
        guard let resize else { return }
        let age = timestamp - resize.began
        if age < resize.fadeOutDuration {
            let fade = QuietInkMotion.easeOut(age / resize.fadeOutDuration)
            box.detailsOpacity = resize.outgoingOpacity * (1 - fade)
            return
        }

        if age < resize.moveEnd {
            if box.workshopFrame != nil { box.clearDetails() }
            box.detailsOpacity = 0
            let progress = QuietInkMotion.eased((age - resize.fadeOutDuration) / resize.moveDuration)
            func mix(_ from: CGFloat, _ to: CGFloat) -> CGFloat { from + (to - from) * progress }
            setBarFrame(CGRect(x: mix(resize.from.minX, resize.to.minX), y: mix(resize.from.minY, resize.to.minY),
                               width: mix(resize.from.width, resize.to.width), height: mix(resize.from.height, resize.to.height)))
            return
        }

        setBarFrame(resize.to)
        if resize.showsDetails {
            if box.workshopFrame == nil || box.dismissingDetails {
                box.detailsOpacity = 0
                box.dismissingDetails = false
                box.rebuildControls()
            }
            box.detailsOpacity = QuietInkMotion.easeOut((age - resize.moveEnd) / QuietInkMotion.detailsFadeDuration)
        } else {
            box.clearDetails()
            box.dismissingDetails = false
        }
        if age >= resize.end { self.resize = nil }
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
        if !hidden {
            let opacity = view.state == .done
                ? QuietInkMotion.doneAppearance(age: view.stateAge, reducedMotion: view.reducedMotion).opacity : 1
            cg.setAlpha(opacity)
            cg.beginTransparencyLayer(auxiliaryInfo: nil)
            cg.addPath(view.capsulePath)
            cg.clip()
            view.draw(view.bounds)
            for child in view.subviews where !child.isHidden && child.alphaValue > 0 {
                cg.saveGState()
                cg.setAlpha(child.alphaValue)
                cg.translateBy(x: child.frame.minX, y: child.frame.minY)
                child.draw(child.bounds)
                cg.restoreGState()
            }
            cg.endTransparencyLayer()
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
        defer { defaults.removePersistentDomain(forName: suite) }
        if CommandLine.arguments.contains("--obsidian-motion-frames") {
            return hud.captureMotion(to: directory)
        }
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
        let redInk: (NSColor) -> Bool = { $0.redComponent > 0.7 && $0.redComponent > $0.greenComponent + 0.25 }
        let glint: (NSColor) -> Bool = { $0.redComponent > 0.78 && abs($0.redComponent - $0.greenComponent) < 0.05 }
        let mintInk: (NSColor) -> Bool = { $0.greenComponent > 0.45 && $0.greenComponent > $0.redComponent + 0.15 }
        func mintCheck(_ image: NSBitmapImageRep?) -> Bool {
            hasInk(image, within: CGRect(x: 58, y: 10, width: 16, height: 14), where: mintInk)
        }
        hud.writing(EnterSend.waitingNote)
        hud.blockedHoldNotice()
        check("blocked hold visibly explains it did not record", hud.box.state == .writing && hud.box.shownMessage.contains("didn’t record"))
        hud.blockedHoldNotice()
        hud.hideAt?.perform()
        check("blocked hold restores the waiting Enter detail", hud.box.state == .writing && hud.box.message == EnterSend.waitingNote)
        hud.writing("Still writing. Quit again for options.", showNotice: true)
        check("timeout quit options visible with closed controls", !hud.box.menuOpen && hud.box.shownMessage.contains("Quit again"))
        hud.flash("Earlier notice"); hud.show(Self.loadingMessage, level: false); capture("still-loading")
        _ = hud.restIfStuck(idle: true, now: Date()); _ = hud.restIfStuck(idle: true, now: Date().addingTimeInterval(600))
        check("loading message stays up until it is replaced",
              hud.wantsVisible && hud.hideAt == nil && hud.box.shownMessage == Self.loadingMessage)
        hud.flash("Redpen is ready", ok: true)
        check("ready message replaces loading and clears itself", hud.box.shownMessage == "Redpen is ready" && hud.hideAt != nil)
        hud.rest(); capture("quiet-ink-hidden")
        check("idle hidden by default and frame timer stopped", !hud.wantsVisible && !hud.panelVisible && hud.tick == nil)
        check("panel cannot steal text focus", !hud.panel.canBecomeKey && !hud.panel.canBecomeMain)
        check("workshop loads both bundled Instrument Sans weights",
              TalkingBarView.font(15).fontName == "InstrumentSans-Regular" &&
              TalkingBarView.font(15, medium: true).fontName == "InstrumentSans-Medium")
        hud.keepBarOnScreen = true
        let resting = capture("quiet-ink-resting")
        check("resting filament remains findable inside 118×22 capsule",
              hud.box.bounds.size == QuietInkMotion.restingSize &&
              hasInk(resting, within: CGRect(x: 18, y: 9, width: 4, height: 4), where: redInk) &&
              hasInk(resting, within: CGRect(x: 96, y: 9, width: 4, height: 4), where: redInk))
        check("flat obsidian fill and transparent rounded outer corner",
              resting?.colorAt(x: 0, y: 0)?.alphaComponent == 0 &&
              [CGPoint(x: 20, y: 6), CGPoint(x: 180, y: 32)].allSatisfy { point in
                  guard let rgb = resting?.colorAt(x: Int(point.x), y: Int(point.y))?.usingColorSpace(.sRGB) else { return false }
                  return VoiceIndicator.hex(rgb) == "111319" && rgb.alphaComponent == 1
              })
        check("visible idle has no repeating timer", hud.tick == nil)
        hud.keepBarOnScreen = false
        hud.show("", level: true); capture("trial-bottom-listening")
        check("listening runs at 60 frames per second", hud.tick?.timeInterval == 1.0 / 60)
        check("talking capsule is 152×46", hud.panel.frame.size == QuietInkMotion.talkingSize)
        if let screen = hud.currentScreen {
            check("talking above bottom centre", hud.panel.frame.midX == screen.visibleFrame.midX && hud.panel.frame.minY == screen.visibleFrame.minY + TrialBarPlacement.bottomInset)
        }
        for shape in VoiceIndicator.Shape.allCases {
            func points(_ level: CGFloat, phase: Double = 1, reduced: Bool = false) -> [CGPoint] {
                VoiceIndicator.points(shape: shape, stroke: 0, level: level, phase: phase, reducedMotion: reduced)
            }
            let quiet = points(0), speaking = points(0.75)
            check(shape.title + " follows measured level", quiet != speaking)
            check(shape.title + " quiet keeps a fine mark", quiet.allSatisfy { abs($0.y) < 5 })
            check(shape.title + " pause retains phase", quiet != points(0, phase: 8))
            check(shape.title + " reduced motion holds steady", points(0, reduced: true) == points(0.8, phase: 8, reduced: true))
            check(shape.title + " invalid inputs stay finite", points(.nan) == quiet && points(.infinity) == quiet
                  && points(0.75, phase: .infinity) == points(0.75, phase: 0))
            check(shape.title + " fits active capsule", speaking.allSatisfy { abs($0.x) < 76 && abs($0.y) < 23 })
            defaults.set(shape.rawValue, forKey: VoiceIndicator.shapeKey)
            for (name, colour) in [("red", "FF574B"), ("coral", "EE816C"), ("green", "B4E66B"), ("custom", "638CFA"), ("dark", "080511")] {
                defaults.set(colour, forKey: VoiceIndicator.colourKey)
                hud.show("", level: true); hud.box.smooth = 0.75
                let wave = capture("wave-" + shape.rawValue + "-" + name)
                check(shape.title + " " + name + " independent colour", VoiceIndicator.hex(hud.box.indicatorColour) == colour)
                check(shape.title + " " + name + " fixed bounds", hud.panel.frame.size == QuietInkMotion.talkingSize)
                if name == "dark" {
                    let lifted = VoiceIndicator.legibleInk(hud.box.indicatorColour, on: TalkingBarView.surface)
                    let contrast = (VoiceIndicator.luminance(lifted) + 0.05) / (VoiceIndicator.luminance(TalkingBarView.surface) + 0.05)
                    check(shape.title + " dark ink clears 4.5:1 and renders visibly", contrast >= 4.5 &&
                          hasInk(wave, within: hud.box.bounds.insetBy(dx: 15, dy: 4)) { $0.greenComponent > 0.44 })
                }
                if shape == .strokes && name == "red" {
                    check("talking wave has no trailing red dot",
                          wave != nil && !hasInk(wave, within: CGRect(x: 110, y: 16, width: 14, height: 14), where: redInk))
                }
                if shape == .ribbon && name == "red" {
                    check("ribbon has no white inner stripe",
                          wave != nil && !hasInk(wave, within: CGRect(x: 8, y: 4, width: 136, height: 38), where: glint))
                }
            }
            defaults.set("FF574B", forKey: VoiceIndicator.colourKey)
            hud.keepBarOnScreen = true; hud.rest()
            let idle = capture("resting-" + shape.rawValue)
            check(shape.title + " renders a resting mark", hasInk(idle, within: hud.box.bounds.insetBy(dx: 10, dy: 3), where: redInk))
            hud.show("", level: true); hud.writing(); hud.box.reducedMotion = false
            let finishing = capture("wave-" + shape.rawValue + "-settling")
            check(shape.title + " is neutral on key-up", hasInk(finishing, within: hud.box.bounds, where: glint)
                  && !hasInk(finishing, within: hud.box.bounds, where: redInk))
        }
        hud.keepBarOnScreen = false
        defaults.removeObject(forKey: VoiceIndicator.shapeKey); defaults.removeObject(forKey: VoiceIndicator.colourKey)
        hud.show("", level: true); hud.box.smooth = 0.75
        hud.writing("All your words go in now")
        hud.box.reducedMotion = false
        let release = capture("quiet-ink-finishing-frame-one")
        hud.box.stateAge = 0.80
        let writing = capture("quiet-ink-finishing")
        let line = CGRect(x: 16, y: 15, width: 100, height: 4)
        check("frame one has a neutral scan and no red", hud.box.shownMessage.isEmpty &&
              hud.box.bounds.size == QuietInkMotion.finishingSize &&
              hasInk(release, within: line, where: glint) && !hasInk(release, within: hud.box.bounds, where: redInk))
        check("finishing glint is confined to the line",
              hasInk(writing, within: line, where: glint) &&
              !hasInk(writing, within: CGRect(x: 0, y: 0, width: 132, height: 14), where: glint) &&
              !hasInk(writing, within: CGRect(x: 0, y: 20, width: 132, height: 14), where: glint))
        hud.box.reducedMotion = true
        let stillWriting = capture("quiet-ink-finishing-reduced-motion")
        check("reduced motion finishing holds a neutral line without scanning", stillWriting != nil &&
              !hasInk(stillWriting, within: line, where: glint) &&
              hasInk(stillWriting, within: line) { $0.blueComponent > 0.36 && $0.redComponent < $0.blueComponent })
        for handsFree in [false, true] {
            if handsFree { hud.show("", level: true) }
            hud.hide(handsFree: handsFree)
            hud.box.reducedMotion = false
            let name = handsFree ? "hands-free" : "hold"
            let initial = capture("quiet-ink-" + name + "-done-start")
            check(name + " Done starts dark without an empty mint capsule", !mintCheck(initial) &&
                  !hasInk(initial, within: hud.box.bounds, where: mintInk))
            hud.box.stateAge = 1.0 / 60
            let first = capture(handsFree ? "quiet-ink-hands-free-done-017" : "quiet-ink-done-017")
            hud.box.stateAge = 0.10
            let done = capture("quiet-ink-" + name + "-done")
            check(name + " Done eases in with both mint and a check, then holds",
                  hud.box.bounds.size == QuietInkMotion.finishingSize && hud.box.message.isEmpty &&
                  mintCheck(first) && mintCheck(done) &&
                  (first?.colorAt(x: 24, y: 34)?.greenComponent ?? 0) < (done?.colorAt(x: 24, y: 34)?.greenComponent ?? 0))
            hud.box.stateAge = 0.265
            let fade = capture("quiet-ink-" + name + "-done-fading")
            check(name + " Done fades the entire capsule", abs((fade?.colorAt(x: 24, y: 34)?.alphaComponent ?? 0) - 0.5) < 0.02)
            hud.box.reducedMotion = true; hud.box.stateAge = 0
            let still = capture("quiet-ink-" + name + "-reduced-motion")
            check(name + " Reduced Motion presents a static check immediately", mintCheck(still))
            hud.hideAt?.perform()
            check(name + " completion returns to rest without a timer", hud.box.state == .resting && hud.tick == nil)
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
              hud.box.workshopFrame?.height == 54 && hud.box.workshopFrame?.contains(waveFrame) == true &&
              waveFrame.width == 106 && hud.box.subviews.count == 2 &&
              hud.box.subviews.allSatisfy { $0.frame.midY == waveFrame.midY && !$0.frame.intersects(waveFrame) })
        check("Finish and Cancel are accessible", ["Finish", "Cancel"].allSatisfy { button($0) != nil })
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
        let settingsBeforeClick = settings
        hud.box.beginPointer(at: .zero, local: hud.box.waveCenter); hud.box.endPointer()
        check("wave click opens controls without Settings or finish", hud.box.menuOpen && settings == settingsBeforeClick && finished == 1)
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
        check("explicit timer fits the 152×46 capsule", hud.panel.frame.size == QuietInkMotion.talkingSize)
        check("timer stays legible on the capsule", hasInk(timerShot, within: CGRect(x: 122, y: 31, width: 29, height: 13)) {
            $0.alphaComponent == 1 && min($0.redComponent, $0.greenComponent, $0.blueComponent) > 0.70
        })
        defaults.set(false, forKey: "VoiceTrial.showTimer")
        hud.caption("These are the actual words shown on the bar."); capture("trial-live-caption")
        check("live caption does not grow the bar", hud.box.shownMessage.isEmpty && hud.panel.frame.size == QuietInkMotion.talkingSize)
        hud.perform("options"); capture("trial-live-caption-details")
        check("live words available on click", hud.box.shownMessage.contains("actual words"))
        hud.dismissExtras()
        hud.stoppedTyping("Typing stopped (you clicked). 52 words so far, all go in at the end.")
        capture("trial-stopped-typing")
        check("typing-stop status stays discreet", hud.box.shownMessage.isEmpty && hud.listeningActive && hud.panel.frame.size == QuietInkMotion.talkingSize)
        check("typing-stop detail stays accessible", (hud.box.accessibilityValue() as? String)?.contains("you clicked") == true && hud.box.toolTip?.contains("you clicked") == true)
        hud.perform("options"); capture("trial-stopped-typing-details")
        check("stopped typing explained on click", hud.box.shownMessage.contains("you clicked") && hud.listeningActive)
        hud.dismissExtras()
        check("closing details preserves recording", hud.listeningActive && hud.box.message.contains("you clicked") && cancelled == 1)
        hud.writing("All your words go in now")
        hud.box.stateAge = 0.72; hud.box.reducedMotion = false
        capture("trial-writing-detail")
        check("writing stays fixed and details are retained", hud.box.shownMessage.isEmpty && hud.box.message == "All your words go in now" && hud.panel.frame.size == QuietInkMotion.finishingSize)
        hud.perform("options"); capture("trial-writing-controls")
        check("writing details available on click", hud.box.shownMessage == "All your words go in now")
        hud.show("No sound from Scarlett", level: false); capture("trial-no-sound")
        check("no-sound warning preserved", hud.box.shownMessage == "No sound from Scarlett")
        check("terminal warning offers microphone Settings and dismiss in one row",
              button("Check microphone") != nil && button("Dismiss microphone warning") != nil &&
              hud.box.workshopFrame?.height == 54 &&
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
        check("live warning exposes labelled controls", ["Finish", "Cancel"].allSatisfy { button($0) != nil })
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
        check("narrow recovery choices stay within surface", narrow.subviews.count == 3 && narrow.subviews.allSatisfy { narrow.bounds.contains($0.frame) })
        check("narrow recovery choices wrap without overlap", narrow.subviews.count == 3 &&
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
                                on: screen.id, visible: screen.visibleFrame, dock: true)
            hud.rest(); capture("trial-edge-tab")
            check("docked idle retrievable with keep off", hud.wantsVisible && hud.box.tucked && hud.panel.frame.width == 12)
            hud.perform("reveal"); capture("trial-edge-revealed")
            check("tab reveal is functional", !hud.box.tucked && hud.panel.frame.size == QuietInkMotion.restingSize)
            hud.show("", level: true); capture("trial-edge-recording")
            check("recording never tucked", !hud.box.tucked && hud.panel.frame.size == QuietInkMotion.talkingSize)
            hud.perform("centre"); capture("trial-centre-again")
            check("centre clears only current placement", hud.placements.position(on: screen.id) == nil && hud.panel.frame.size == QuietInkMotion.talkingSize)
            let id = screen.id, visible = screen.visibleFrame
            hud.placements.save(center: CGPoint(x: visible.maxX - 90, y: visible.midY),
                                on: id, visible: visible, dock: false)
            hud.show("", level: true); hud.perform("options")
            check("right-edge clamp keeps the entire controls capsule on screen",
                  hud.panel.frame.width == 382 && hud.panel.frame.maxX == visible.maxX)
            hud.placements.reset(id)
        }
        hud.keepBarOnScreen = true; hud.rest(); hud.perform("start")
        check("idle click original start", started == 1)
        hud.writing()
        check("writing runs at 60 frames per second", hud.tick?.timeInterval == 1.0 / 60)
        hud.shutdown()
        checkPointerDrag(check)
        checkStagedMotion(check)
        checkDetailsRefresh(check)
        check("shutdown stops active frame timer and hides bar", hud.tick == nil && !hud.wantsVisible)
        let result: [String: Any] = ["passed": passed, "failed": failed, "captures": captures,
            "scope": "Offscreen native trial. No physical multi-display, recording, insertion, media or installation proof."]
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: directory.appendingPathComponent("verification.json"))
        }
        print("Native trial HUD checks: \(passed) passed, \(failed) failed")
        return failed == 0 ? 0 : 1
    }

    private static func checkPointerDrag(_ check: (String, Bool) -> Void) {
        let hud = HUD(observesEvents: false)
        defer { hud.shutdown() }
        guard let screen = hud.currentScreen else { check("R2-1 drag has a screen", false); return }
        let id = screen.id, visible = screen.visibleFrame

        func drag(_ name: String, width: CGFloat, nearRight: Bool) {
            hud.placements.reset(id)
            if nearRight {
                hud.placements.save(center: CGPoint(x: visible.maxX - 90, y: visible.midY),
                                    on: id, visible: visible, dock: false)
            }
            hud.show("", level: true)
            let compact = hud.panel.frame
            if width == 382 { hud.perform("options") }
            if width == 404 { hud.show("No sound from Mic A", level: false) }
            let initial = hud.panel.frame
            let local = hud.box.waveCenter
            let pointer = CGPoint(x: initial.minX + local.x, y: initial.maxY - local.y)
            hud.box.beginPointer(at: pointer, local: local)
            // A second move exercises the coordinate change after the controls collapse.
            hud.box.movePointer(to: CGPoint(x: pointer.x + 5, y: pointer.y))
            hud.box.movePointer(to: CGPoint(x: pointer.x + 10, y: pointer.y))
            let during = hud.panel.frame
            hud.box.endPointer()
            let released = hud.panel.frame
            hud.show("", level: true)
            let restored = hud.panel.frame
            print("R2-1 \(name): width=\(initial.width) rightGap=\(visible.maxX - initial.maxX)"
                  + " dragDx=\(during.minX - initial.minX) releaseDx=\(released.minX - initial.minX)"
                  + " compactDx=\(restored.minX - compact.minX) compactDy=\(restored.minY - compact.minY)")
            let expected = compact.offsetBy(dx: 10, dy: 0)
            let anchorMoved = abs(restored.minX - expected.minX) <= 1 &&
                abs(restored.minY - expected.minY) <= 1 && restored.size == expected.size
            let expectedNoticeX = min(initial.minX + 10, visible.maxX - initial.width)
            let followsPointer = width == 404
                ? abs(during.minX - expectedNoticeX) <= 1 && during.size == initial.size
                : abs(during.minX - expected.minX) <= 1 && during.size == compact.size
            check("R2-1 " + name, initial.width == width && (!nearRight || initial.maxX == visible.maxX) &&
                  anchorMoved && followsPointer && released == during)
        }

        drag("controls", width: 382, nearRight: false)
        drag("notice", width: 404, nearRight: false)
        drag("clamped controls", width: 382, nearRight: true)
        drag("clamped notice", width: 404, nearRight: true)
        drag("compact", width: 152, nearRight: false)
    }

    private static func checkDetailsRefresh(_ check: (String, Bool) -> Void) {
        let hud = HUD(observesEvents: false)
        defer { hud.shutdown() }
        hud.offscreenViewport = CGRect(x: 0, y: 0, width: 1280, height: 720)
        hud.offscreenReduceMotion = false
        func advance(_ time: Double) { hud.offscreenTime = time; hud.frame() }
        func verify(_ name: String, at time: Double, before: String, after: String, update: () -> Void) {
            advance(time)
            let oldText = hud.box.workshopText
            let opacity = hud.box.detailsOpacity
            let frame = hud.panel.frame
            let began = hud.resize?.began
            update()
            let sameAnimation = began != nil && hud.resize?.began == began &&
                hud.panel.frame == frame && hud.box.detailsOpacity == opacity
            advance(time + 0.25)
            let newText = hud.box.workshopText
            print("R2-2 \(name): opacity=\(opacity) before=\(oldText) after=\(newText) sameAnimation=\(sameAnimation)")
            check("R2-2 " + name, opacity > 0 && opacity < 1 && oldText == before &&
                  newText == after && sameAnimation && hud.resize == nil)
        }

        hud.offscreenTime = 0
        hud.show("", level: true)
        hud.caption("First caption")
        hud.perform("options")
        verify("caption at 115 ms", at: 0.115, before: "First caption", after: "Final caption") {
            hud.caption("Final caption")
        }
        hud.dismissExtras()
        advance(0.65)
        hud.show("No sound from Mic A", level: false)
        verify("notice at 149 ms", at: 0.65 + 0.149, before: "No sound · Mic A", after: "No sound · Mic B") {
            hud.show("No sound from Mic B", level: false)
        }
    }

    private static func checkStagedMotion(_ check: (String, Bool) -> Void) {
        let defaults = UserDefaults(suiteName: "RedpenVoice.NativeMotion." + UUID().uuidString)!
        let hud = HUD(defaults: defaults, observesEvents: false)
        defer { hud.shutdown() }
        hud.offscreenViewport = CGRect(x: 0, y: 0, width: 1280, height: 720)
        hud.offscreenReduceMotion = false
        func advance(_ time: Double) { hud.offscreenTime = time; hud.frame() }
        func hit(_ button: NSView) -> NSView? {
            hud.box.hitTest(hud.box.convert(CGPoint(x: button.frame.midX, y: button.frame.midY), to: hud.box.superview))
        }
        hud.offscreenTime = 0
        hud.show("", level: true)
        let compact = hud.panel.frame
        hud.perform("options")
        advance(0.05)
        check("opening grows from the anchored left edge before showing any controls",
              hud.panel.frame.minX == compact.minX && hud.box.waveCenter.x == 76 &&
              hud.panel.frame.width > compact.width && hud.panel.frame.width < 382 &&
              hud.box.detailsOpacity == 0 && hud.box.subviews.isEmpty)
        advance(0.13)
        check("opening controls fade inside the full capsule and hit where drawn",
              hud.panel.frame.size == QuietInkMotion.controlsSize && hud.box.detailsOpacity > 0 &&
              hud.box.detailsOpacity < 1 && hud.box.subviews.count == 2 &&
              hud.box.subviews.allSatisfy { hud.box.bounds.contains($0.frame) && hit($0) === $0 })
        advance(0.18)
        check("expanded wave anchor does not move", hud.panel.frame.minX + hud.box.waveCenter.x == compact.midX)
        let expanded = hud.panel.frame
        hud.dismissExtras()
        advance(0.22)
        check("closing fades and disables controls before resizing",
              hud.panel.frame == expanded && hud.box.detailsOpacity > 0 &&
              hud.box.detailsOpacity < 1 && hud.box.subviews.allSatisfy { hit($0) !== $0 })
        advance(0.28)
        check("closing shrinks only after controls are gone", hud.box.detailsOpacity == 0 &&
              hud.box.subviews.isEmpty && hud.panel.frame.width < expanded.width && hud.panel.frame.width > compact.width)
        advance(0.41)
        check("closing recovers the original compact frame", hud.panel.frame == compact)

        hud.show("No sound from Scarlett", level: false)
        advance(0.46)
        check("Needs You stages its amber housing before text or buttons",
              hud.box.state == .needs && hud.box.detailsOpacity == 0 && hud.box.subviews.isEmpty &&
              hud.panel.frame.width < 404)
        advance(0.57)
        check("Needs You reveals amber notice and controls only after growth",
              hud.panel.frame.size == QuietInkMotion.noticeSize && hud.box.detailsOpacity > 0 && hud.box.subviews.count == 2 &&
              hud.box.subviews.allSatisfy { hud.box.bounds.contains($0.frame) && hit($0) === $0 })
        advance(0.63)
        hud.keepBarOnScreen = true
        hud.dismissExtras()
        advance(0.67)
        check("Needs You fades in place on dismissal",
              hud.panel.frame.size == QuietInkMotion.noticeSize && hud.box.detailsOpacity > 0 && hud.box.detailsOpacity < 1)
        advance(0.76)
        check("Needs You shrinks with no contents exposed", hud.box.subviews.isEmpty && hud.panel.frame.width < 404)

        hud.show("", level: true)
        check("fresh press interrupts an in-flight notice close", hud.resize == nil && hud.panel.frame == compact)
        hud.writing()
        advance(0.91)
        hud.hide()
        check("Done snaps to finishing geometry and is clear of controls",
              hud.panel.frame.size == QuietInkMotion.finishingSize && hud.box.subviews.isEmpty && hud.box.state == .done)
        advance(1.25)
        hud.hideAt?.perform()
        check("Done clears before showing the optional resting capsule", !hud.wantsVisible && hud.tick == nil)
        hud.hideAt?.perform()
        check("visible idle returns at the resting size", hud.wantsVisible && hud.panel.frame.size == QuietInkMotion.restingSize)

        hud.offscreenReduceMotion = true
        hud.show("", level: true)
        hud.perform("options")
        check("Reduce Motion opens controls immediately", hud.resize == nil && hud.box.detailsOpacity == 1 &&
              hud.panel.frame.size == QuietInkMotion.controlsSize)
        hud.dismissExtras()
        check("Reduce Motion closes controls immediately", hud.resize == nil && hud.panel.frame == compact)
        hud.writing(); hud.hide(); hud.hideAt?.perform()
        check("Reduce Motion restores rest immediately", hud.wantsVisible && hud.box.state == .resting && hud.resize == nil)

        hud.box.wantsLayer = true
        if let layer = hud.box.layer {
            hud.offscreenReduceMotion = false
            hud.box.reducedMotion = false
            let animation = hud.startDismissal(on: layer)
            hud.fadeOut = DispatchWorkItem {}
            let ignoresImmediately = hud.panel.ignoresMouseEvents
            // Stall the same turn after the fade transaction, before any scheduled cleanup can run.
            Thread.sleep(forTimeInterval: 0.14)
            check("dismissal becomes click-through before a same-turn stall", ignoresImmediately)
            check("dismissal submits a compositor fade before a same-turn stall",
                  animation.duration == QuietInkMotion.visibilityDuration &&
                  (animation.toValue as? NSNumber)?.doubleValue == 0)
            check("dismissal commits a fully transparent compositor target", layer.opacity == 0)
            hud.preparePanelForPresentation()
            check("presentation cancels pending dismissal and restores hit testing", hud.fadeOut == nil &&
                  !hud.panel.ignoresMouseEvents && layer.opacity == 1)
        } else { check("dismissal layer exists", false) }
    }

    /// Native offscreen capture for the design comparison. The level envelope is a fixture.
    private func captureMotion(to directory: URL) -> Int32 {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--obsidian-motion-frames"), index + 1 < args.count,
              let data = try? Data(contentsOf: URL(fileURLWithPath: args[index + 1])),
              let levels = try? JSONDecoder().decode([Float].self, from: data), levels.count >= 1230 else {
            print("Pass a 1230-frame level envelope to --obsidian-motion-frames.")
            return 1
        }

        offscreenViewport = CGRect(x: 0, y: 0, width: 1368, height: 720)
        offscreenReduceMotion = false
        let gallery = VoiceIndicator.Shape.allCases.map { shape -> HUD in
            let bar = HUD(defaults: defaults, observesEvents: false)
            bar.offscreenViewport = offscreenViewport
            bar.offscreenReduceMotion = false
            bar.offscreenTime = 17
            bar.keepBarOnScreen = true
            bar.box.indicatorShape = shape
            return bar
        }
        defer { shutdown(); gallery.forEach { $0.shutdown() } }
        var frames: [[[String: Any]]] = []
        for number in 0..<1230 {
            let time = Double(number) / 60
            offscreenTime = time
            switch number {
            case 0: keepBarOnScreen = true
            case 84: show("", level: true); keepBarOnScreen = false
            case 372, 963: writing()
            case 447, 996: hide()
            case 468, 1017: hideAt?.perform()
            case 501: show("", level: true)
            case 543: perform("options"); started = time - 14
            case 649: dismissExtras()
            case 684: show("No sound from Scarlett", level: false); keepBarOnScreen = true
            case 793: dismissExtras()
            case 869: show("", level: true); keepBarOnScreen = false
            default: break
            }
            frameLevel(levels[number])
            if time < 17 {
                frames.append(autoreleasepool {
                    if wantsVisible { return [motionFrame(number, directory: directory)] }
                    return []
                })
            } else {
                frames.append(autoreleasepool {
                    gallery.enumerated().map { index, bar in
                        bar.offscreenTime = time
                        if number == 1077 { bar.show("", level: true) }
                        if number == 1191 { bar.rest() }
                        bar.box.indicatorShape = VoiceIndicator.Shape.allCases[index]
                        bar.frameLevel(levels[number])
                        return bar.motionFrame(number, column: index, directory: directory)
                    }
                })
            }
        }
        guard !frames.flatMap({ $0 }).contains(where: { $0["file"] == nil }),
              let manifest = try? JSONSerialization.data(withJSONObject: frames) else { return 1 }
        do { try manifest.write(to: directory.appendingPathComponent("motion-frames.json")) }
        catch { print("Could not write motion manifest: \(error)"); return 1 }
        print("Recorded \(frames.count) frames from the native HUD, without ordering a window.")
        return 0
    }

    private func frameLevel(_ value: Float) {
        level(value)
        if wantsVisible { frame() }
    }

    private func motionFrame(_ number: Int, column: Int? = nil, directory: URL) -> [String: Any] {
        let name = "frame-\(number)" + (column.map { "-\($0)" } ?? "") + ".png"
        guard snapshot(to: directory.appendingPathComponent(name)) != nil else { return [:] }
        return ["file": name, "x": panel.frame.minX, "y": panel.frame.maxY,
                "width": panel.frame.width, "height": panel.frame.height]
    }

    deinit {
        observations.forEach { $0.0.removeObserver($0.1) }
        recovery?.cancel()
        settledRecovery?.cancel()
        hideAt?.cancel()
        fadeOut?.cancel()
        tick?.invalidate()
        monitors.forEach(NSEvent.removeMonitor)
    }

    func shutdown() {
        guard !isShutdown else { return }
        isShutdown = true
        observations.forEach { $0.0.removeObserver($0.1) }
        observations.removeAll()
        recovery?.cancel(); recovery = nil
        settledRecovery?.cancel(); settledRecovery = nil
        recoveryPending = false; recenter = nil; recenteredDisplayID = nil
        hideAt?.cancel(); hideAt = nil; fadeOut?.cancel(); fadeOut = nil
        tick?.invalidate(); tick = nil; listeningActive = false; wantsVisible = false; orderOut()
        box.layer?.removeAnimation(forKey: Self.restBreathKey)
        box.layer?.removeAnimation(forKey: Self.visibilityKey)
        box.layer?.removeAnimation(forKey: Self.doneFadeKey)
        resize = nil
        monitors.forEach(NSEvent.removeMonitor); monitors.removeAll()
    }
}

private final class TalkingBarPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
