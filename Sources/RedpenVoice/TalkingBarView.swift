import AppKit
import CoreText
import VoiceCore

/// The Obsidian Aperture housing, waveform and native controls.
@MainActor
final class TalkingBarView: NSView {
    static func color(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
    // The workshop is dark over other apps, regardless of the selected window appearance.
    static var surface: NSColor { color(0x111319) }
    static var text: NSColor { color(0xFAFAFA) }
    static var body: NSColor { color(0xCBD0D8) }
    static var mint: NSColor { color(0x8CF5C0) }
    static var amber: NSColor { color(0xF0B85B) }

    static func font(_ size: CGFloat, medium: Bool = false) -> NSFont {
        NSFont(name: medium ? "InstrumentSans-Medium" : "InstrumentSans-Regular", size: size)
            ?? NSFont.systemFont(ofSize: size, weight: medium ? .medium : .regular)
    }
    static func registerFonts() { _ = registeredFonts }
    private static let registeredFonts: Void = {
        let roots = [Bundle.main.resourceURL?.appendingPathComponent("Fonts"),
                     URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                        .deletingLastPathComponent().appendingPathComponent("Resources/Fonts")]
        for root in roots.compactMap({ $0 }) {
            for name in ["InstrumentSans-Regular", "InstrumentSans-Medium"] {
                let url = root.appendingPathComponent(name + ".ttf")
                if FileManager.default.fileExists(atPath: url.path) {
                    CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
                }
            }
            if NSFont(name: "InstrumentSans-Regular", size: 14) != nil { break }
        }
    }()

    var state = TalkingBar.State.resting
    var indicatorShape = VoiceIndicator.Shape.ribbon
    var indicatorColour = VoiceIndicator.colour(VoiceIndicator.defaultColour) {
        didSet {
            if indicatorColour != oldValue {
                displayInk = VoiceIndicator.legibleInk(indicatorColour, on: Self.surface)
            }
        }
    }
    private var displayInk = VoiceIndicator.colour(VoiceIndicator.defaultColour)
    var recordingActive: Bool { state == .listening || (state == .needs && canKeepBar) }
    var hasRecordingControls: Bool { state == .listening || state == .writing || (state == .needs && canKeepBar) }
    var microphoneWarning: Bool { state == .needs && message.hasPrefix("No sound from ") && choices.isEmpty }
    var controlsOpen: Bool { menuOpen && hasRecordingControls }
    var shownMessage: String {
        // Routine listening detail is available on click, not an automatic banner over the user's work.
        // Actual errors and recovery questions use other states and keep their text and choices visible.
        if state == .done { return "" }
        if state == .listening {
            if !menuOpen { return "" }
            if message.range(of: #"^(\d+ words?|Hands-free · (\d+ words? · )?tap .+ to stop)$"#, options: .regularExpression) != nil { return "" }
        }
        if state == .writing && !menuOpen && !showsWritingNotice { return "" }
        return message
    }
    var showsWritingNotice = false
    var menuOpen = false
    var message = ""
    var success = false
    var seconds = 0
    var words = 0
    var phase = 0.0
    var stateAge = 1.0
    var smooth: CGFloat = 0
    var reducedMotion = false
    var showTimer = false
    var tucked = false
    var choices: [String] = []
    var canFinish = true
    var canCancel = true
    var canPaste = true
    var canKeepBar = false
    var talkKey = "Fn"
    var onAction: (String) -> Void = { _ in }
    var dragAnchor: (CGRect) -> CGPoint = { CGPoint(x: $0.midX, y: $0.midY) }
    var onDrag: (CGPoint, Bool) -> Void = { _, _ in }
    var onReveal: (Bool) -> Void = { _ in }
    private var buttons: [BarButton] = []
    private var dragStart: (pointer: CGPoint, anchor: CGPoint)?
    private var dragDestination = CGPoint.zero
    private var pointerWasTucked = false
    private var moved = false
    private var workshop: WorkshopLayout?
    var detailsOpacity: CGFloat = 1 {
        didSet {
            for button in buttons { button.alphaValue = detailsOpacity }
            needsDisplay = true
        }
    }
    var dismissingDetails = false {
        didSet { buttons.forEach { $0.setAccessibilityElement(!dismissingDetails) } }
    }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }
    var messageFrame: CGRect { workshop?.message ?? .zero }
    var workshopFrame: CGRect? { workshop?.surface }
    var workshopText: String { workshop?.text ?? "" }
    var controlsWaveFrame: CGRect? { workshop?.wave }
    var waveCenter: CGPoint {
        switch state {
        case .done: return CGPoint(x: bounds.midX, y: bounds.midY)
        case .resting: return CGPoint(x: min(bounds.midX, QuietInkMotion.restingSize.width / 2), y: bounds.midY)
        case .writing, .listening:
            let x = min(bounds.midX, QuietInkMotion.talkingSize.width / 2)
            let y = controlsOpen || workshop?.clock != nil ? max(bounds.midY, bounds.height - 27) : bounds.midY
            return CGPoint(x: x, y: y)
        case .message, .needs: return CGPoint(x: min(bounds.midX, 44), y: workshop?.wave?.midY ?? bounds.midY)
        }
    }

    override func makeBackingLayer() -> CALayer {
        let layer = super.makeBackingLayer()
        layer.cornerRadius = 4
        layer.cornerCurve = .continuous
        layer.masksToBounds = true
        return layer
    }

    var capsulePath: CGPath {
        CGPath(roundedRect: bounds, cornerWidth: 4, cornerHeight: 4, transform: nil)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard capsulePath.contains(local) else { return nil }
        let hit = super.hitTest(point)
        if hit is BarButton, dismissingDetails || detailsOpacity <= 0.01 { return nil }
        return hit
    }

    private struct Action {
        let title: String
        let name: String
        var icon = ""
        var primary = false
        var enabled = true
        var fixedWidth: CGFloat?

        @MainActor var width: CGFloat {
            if let fixedWidth { return fixedWidth }
            if title.isEmpty { return 36 }
            return ceil((title as NSString).size(withAttributes: [.font: TalkingBarView.font(14, medium: primary)]).width)
                + (icon.isEmpty ? 24 : 46)
        }
    }

    private struct WorkshopLayout {
        var surface: CGRect
        var message = CGRect.zero
        var wave: CGRect?
        var clock: CGRect?
        var text = ""
        var actions: [(Action, CGRect)] = []
    }

    private static let rowHeight: CGFloat = 54
    private static let padding: CGFloat = 12
    private static let buttonHeight: CGFloat = 34

    var messageAttributes: [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        return [.font: Self.font(15), .foregroundColor: Self.text, .paragraphStyle: paragraph]
    }

    private var displayedMessage: String {
        microphoneWarning ? "No sound · " + shownMessage.dropFirst("No sound from ".count) : shownMessage
    }

    func messageHeight(width: CGFloat) -> CGFloat {
        guard !displayedMessage.isEmpty else { return 0 }
        return ceil((displayedMessage as NSString).boundingRect(with: CGSize(width: max(1, width), height: 2000),
                    options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: messageAttributes).height)
    }

    private var noticeActions: [Action] {
        if microphoneWarning {
            return [Action(title: "Check mic", name: "settings", primary: true, fixedWidth: 104),
                    Action(title: "", name: "dismiss-mic", icon: "x")]
        }
        let responses = choices.enumerated().map { index, title in
            Action(title: title, name: "choice\(index)", icon: title == "Copy" ? "check" : "", primary: index == 0)
        }
        return responses + [Action(title: "", name: "dismiss", icon: "x")]
    }

    var framed: Bool { !tucked && (controlsOpen || state == .needs || !shownMessage.isEmpty || !choices.isEmpty) }

    private func workshopLayout(width: CGFloat) -> WorkshopLayout? {
        guard framed else { return nil }
        let pad = Self.padding, row = Self.rowHeight, right = width - pad
        var layout = WorkshopLayout(surface: CGRect(x: 0, y: 0, width: width, height: row), text: displayedMessage)
        if controlsOpen {
            let finish = Action(title: "Finish", name: "finish", icon: "check", primary: true, enabled: canFinish)
            let cancel = Action(title: "", name: "cancel", icon: "x", enabled: canCancel)
            let detailHeight = messageHeight(width: width - 2 * pad)
            let rowTop = detailHeight > 0 ? detailHeight + 12 : 0
            let y = rowTop + (row - Self.buttonHeight) / 2
            let xScale = width / QuietInkMotion.controlsSize.width
            layout.actions = [(finish, CGRect(x: 216 * xScale, y: y, width: 106 * xScale, height: Self.buttonHeight)),
                              (cancel, CGRect(x: 334 * xScale, y: y, width: 36 * xScale, height: Self.buttonHeight))]
            layout.clock = CGRect(x: 154 * xScale, y: rowTop, width: 46 * xScale, height: row)
            layout.wave = CGRect(x: 23 * xScale, y: rowTop, width: 106 * xScale, height: row)
            layout.message = CGRect(x: pad, y: 6, width: width - 2 * pad, height: detailHeight)
            layout.surface.size.height += rowTop
            return layout
        }

        let actions = noticeActions
        let textX: CGFloat = 84
        let actionsWidth = actions.map(\.width).reduce(0, +) + CGFloat(actions.count - 1) * 10
        let inlineTextWidth = right - textX - actionsWidth - 14
        let inline = inlineTextWidth >= 116
        let textWidth = max(1, inline ? inlineTextWidth : right - textX)
        let textHeight = messageHeight(width: textWidth)
        if inline {
            layout.surface.size.height = max(row, textHeight + 2 * pad)
            let midY = layout.surface.midY
            layout.message = CGRect(x: textX, y: midY - textHeight / 2, width: textWidth, height: textHeight)
            var x = right - actionsWidth
            for action in actions {
                layout.actions.append((action, CGRect(x: x, y: midY - Self.buttonHeight / 2,
                                                      width: action.width, height: Self.buttonHeight)))
                x += action.width + 10
            }
        } else {
            layout.message = CGRect(x: textX, y: pad, width: textWidth, height: textHeight)
            var x = pad, y = layout.message.maxY + 10
            for action in actions {
                let actionWidth = min(action.width, right - pad)
                if x > pad && x + actionWidth > right { x = pad; y += Self.buttonHeight + 6 }
                layout.actions.append((action, CGRect(x: x, y: y, width: actionWidth, height: Self.buttonHeight)))
                x += actionWidth + 10
            }
            layout.surface.size.height = y + Self.buttonHeight + pad
        }
        layout.wave = CGRect(x: 22, y: layout.message.midY - 8, width: 44, height: 16)
        return layout
    }

    func desiredSize(maxWidth: CGFloat) -> CGSize {
        var size: CGSize
        if tucked { size = CGSize(width: 12, height: 44) }
        else if controlsOpen { size = QuietInkMotion.controlsSize }
        else if framed {
            let messageWidth = ceil((displayedMessage as NSString).size(withAttributes: messageAttributes).width)
            let actionsWidth = noticeActions.reduce(CGFloat(0)) { $0 + $1.width + 10 }
            let fitted = messageWidth + actionsWidth + 100
            size = CGSize(width: min(540, max(QuietInkMotion.noticeSize.width, fitted)), height: Self.rowHeight)
        } else {
            switch state {
            case .resting: size = QuietInkMotion.restingSize
            case .writing, .done: size = QuietInkMotion.finishingSize
            default: size = QuietInkMotion.talkingSize
            }
        }
        size.width = min(maxWidth, size.width)
        if let layout = workshopLayout(width: size.width) { size.height = layout.surface.height }
        return size
    }

    func clearDetails() {
        buttons.forEach { $0.removeFromSuperview() }
        buttons.removeAll()
        workshop = nil
        needsDisplay = true
    }

    func rebuildControls() {
        clearDetails()
        workshop = workshopLayout(width: bounds.width)
        for (action, frame) in workshop?.actions ?? [] {
            let button = BarButton(frame: frame)
            button.title = action.title
            button.icon = action.icon
            button.primary = action.primary
            button.isEnabled = action.enabled
            button.alphaValue = detailsOpacity
            button.run = { [weak self] in
                guard let self, !self.dismissingDetails, self.detailsOpacity > 0.01 else { return }
                self.onAction(action.name)
            }
            let label = action.name == "dismiss-mic" ? "Dismiss microphone warning"
                : action.title == "Check mic" ? "Check microphone"
                : action.title.isEmpty ? action.name.capitalized : action.title
            button.setAccessibilityLabel(label)
            button.toolTip = label
            addSubview(button)
            buttons.append(button)
        }
        updateAccessibility()
    }

    func updateAccessibility() {
        setAccessibilityElement(true)
        setAccessibilityRole(menuOpen || !choices.isEmpty || state == .message || state == .needs ? .group : .button)
        setAccessibilityLabel(tucked ? "Reveal Voice" : recordingActive ? "Recording. Show Finish and Cancel" : state == .resting ? "Start dictation" : state.rawValue.capitalized)
        setAccessibilityValue(message.isEmpty ? (showTimer ? "\(seconds) seconds" : "") : message)
        toolTip = hasRecordingControls ? (message.isEmpty ? "Click for Finish and Cancel. Right-click for more options." : message + " Click for details and controls.") : nil
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        subviews.forEach { $0.needsDisplay = true }
    }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }
    override func mouseEntered(with event: NSEvent) {
        if tucked { onReveal(true) }
    }
    override func mouseExited(with event: NSEvent) {
        if dragStart == nil && state == .resting { onReveal(false) }
    }
    override func rightMouseDown(with event: NSEvent) {
        onAction("availability")
        let menu = NSMenu()
        menu.autoenablesItems = false
        var rows: [(String, String, Bool)] = []
        if state == .resting { rows.append(("Dictate", "start", true)) }
        else if state == .listening || state == .needs || state == .writing {
            rows += [("Finish", "finish", canFinish), ("Cancel", "cancel", canCancel)]
        }
        rows += [("Paste last", "paste", canPaste), ("Meeting notes", "notes", true),
                 ("Settings", "settings", true), ("Move to bottom centre", "centre", true)]
        for row in rows {
            let item = NSMenuItem(title: row.0, action: #selector(contextAction(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = row.1; item.isEnabled = row.2; menu.addItem(item)
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
    @objc private func contextAction(_ sender: NSMenuItem) {
        if let action = sender.representedObject as? String { onAction(action) }
    }
    override func mouseDown(with event: NSEvent) {
        beginPointer(at: NSEvent.mouseLocation, local: convert(event.locationInWindow, from: nil))
    }
    // Native events and passive checks use the same click/drag classifier.
    func beginPointer(at point: CGPoint, local: CGPoint) {
        dragStart = (point, dragAnchor(window?.frame ?? bounds))
        moved = false
        pointerWasTucked = tucked
    }
    override func mouseDragged(with event: NSEvent) {
        movePointer(to: NSEvent.mouseLocation)
    }
    func movePointer(to now: CGPoint) {
        guard let start = dragStart else { return }
        let dx = now.x - start.pointer.x, dy = now.y - start.pointer.y
        if abs(dx) + abs(dy) > 3 { moved = true }
        if moved {
            NSCursor.closedHand.set()
            // The compact anchor stays fixed as a reference even if the panel changes size.
            dragDestination = CGPoint(x: start.anchor.x + dx, y: start.anchor.y + dy)
            onDrag(dragDestination, false)
        }
    }
    func resetPointerGesture() {
        guard dragStart != nil else { return }
        dragStart = nil
        moved = false
        pointerWasTucked = false
        dragDestination = .zero
        NSCursor.openHand.set()
    }
    override func mouseUp(with event: NSEvent) { endPointer() }
    func endPointer() {
        guard dragStart != nil else { return }
        dragStart = nil
        if moved { onDrag(dragDestination, true) }
        else if pointerWasTucked { onAction("reveal") }
        else if hasRecordingControls { onAction("options") }
        else if state == .resting { onAction("start") }
        // A click on a notice clears it, like Esc. Listening ignores it (dismissal never stops a recording).
        else if state == .message || state == .done || state == .needs { onAction("dismiss") }
        NSCursor.openHand.set()
    }
    override func accessibilityPerformPress() -> Bool {
        if tucked { onAction("reveal") }
        else if state == .resting { onAction("start") }
        else if hasRecordingControls { onAction("options") }
        else { return false }
        return true
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onAction("dismiss") }
        else if event.keyCode == 36 || event.keyCode == 49 { _ = accessibilityPerformPress() }
        else { super.keyDown(with: event) }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        bounds.fill(using: .copy)
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        guard let cg = NSGraphicsContext.current?.cgContext else { return }

        let done = state == .done ? QuietInkMotion.doneAppearance(age: stateAge, reducedMotion: reducedMotion) : nil
        let amberRim = state == .needs || state == .message || (dismissingDetails && workshop?.clock == nil)
        let outline = capsulePath
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.addPath(outline)
        cg.clip()
        cg.setFillColor(Self.surface.cgColor)
        cg.fill(bounds)
        if let done {
            cg.setFillColor(Self.mint.withAlphaComponent(0.19 * done.mint).cgColor)
            cg.fill(bounds)
        }

        // A centred stroke clipped by the outline leaves one physical pixel on the inside.
        cg.setLineWidth(2 / max(1, abs(cg.ctm.a)))
        cg.setStrokeColor(NSColor.white.withAlphaComponent(0.10 * (1 - (done?.mint ?? 0))).cgColor)
        cg.addPath(outline)
        cg.strokePath()
        if amberRim || done != nil {
            let accent = amberRim ? Self.amber.withAlphaComponent(0.36) : Self.mint.withAlphaComponent(0.56 * (done?.mint ?? 0))
            cg.setStrokeColor(accent.cgColor)
            cg.addPath(outline)
            cg.strokePath()
        }

        if tucked {
            Self.body.setFill()
            NSBezierPath(roundedRect: CGRect(x: 4.5, y: bounds.midY - 9, width: 3, height: 18),
                         xRadius: 1.5, yRadius: 1.5).fill()
            return
        }
        if let done { drawDone(done, in: cg) }
        else { drawMark(in: cg) }

        if let workshop, detailsOpacity > 0 {
            cg.saveGState()
            cg.setAlpha(detailsOpacity)
            if !workshop.text.isEmpty {
                (workshop.text as NSString).draw(with: workshop.message,
                    options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: messageAttributes)
            }
            if let clock = workshop.clock {
                drawClock(at: CGPoint(x: clock.minX, y: clock.midY), size: 14)
                cg.setFillColor(NSColor.white.withAlphaComponent(0.09).cgColor)
                cg.fill(CGRect(x: clock.maxX, y: clock.midY - 12, width: 1, height: 24))
            }
            cg.restoreGState()
        } else if showTimer && !controlsOpen && (state == .resting || state == .listening) {
            drawClock(at: CGPoint(x: bounds.maxX - 29, y: bounds.maxY - 7), size: 9)
        }
    }

    private func drawClock(at point: CGPoint, size: CGFloat) {
        let clock = "\(seconds / 60):\(String(format: "%02d", seconds % 60))"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium),
            .foregroundColor: Self.text.withAlphaComponent(0.86)
        ]
        let origin = CGPoint(x: point.x, y: point.y - (clock as NSString).size(withAttributes: attrs).height / 2)
        (clock as NSString).draw(at: origin, withAttributes: attrs)
    }

    private func drawDone(_ appearance: QuietInkMotion.DoneAppearance, in cg: CGContext) {
        guard appearance.mint > 0 else { return }
        cg.saveGState()
        cg.translateBy(x: bounds.midX, y: bounds.midY)
        cg.scaleBy(x: appearance.checkScale, y: appearance.checkScale)
        let size: CGFloat = 14.5
        cg.setLineWidth(2.15)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)
        cg.setStrokeColor(Self.mint.withAlphaComponent(appearance.mint).cgColor)
        cg.addLines(between: [CGPoint(x: -0.38 * size, y: 0.04 * size),
                              CGPoint(x: -0.10 * size, y: 0.34 * size),
                              CGPoint(x: 0.42 * size, y: -0.30 * size)])
        cg.strokePath()
        cg.restoreGState()
    }

    private func drawMark(in cg: CGContext) {
        let outgoingNotice = dismissingDetails && workshop?.clock == nil ? workshop?.wave : nil
        let center = outgoingNotice.map { CGPoint(x: $0.midX, y: $0.midY) } ?? waveCenter
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.translateBy(x: center.x, y: center.y)
        switch state {
        case .resting, .listening:
            if outgoingNotice != nil {
                drawFilament(width: 44, ink: Self.amber.withAlphaComponent(0.88), in: cg)
                return
            }
            let resting = state == .resting
            let count = indicatorShape == .strokes ? 3 : indicatorShape == .thread ? 2 : 1
            for index in (0..<count).reversed() {
                let points = VoiceIndicator.points(shape: indicatorShape, stroke: index, level: smooth, phase: phase,
                                                   reducedMotion: reducedMotion, resting: resting)
                let opacity: CGFloat = (resting ? 0.82 : 1) * (index == 1 && indicatorShape == .thread ? 0.64 : 1)
                let width: CGFloat = resting ? 2 : indicatorShape == .thread ? 2.15 : 3.25
                drawSilk(points, ink: displayInk.withAlphaComponent(opacity), endWidth: 1.05, middleWidth: width, in: cg)
            }
        case .writing:
            let scan = QuietInkMotion.scanPosition(age: stateAge, reducedMotion: reducedMotion)
            drawFilament(width: outgoingNotice == nil ? 96 : 44, ink: Self.color(0xA8AFBD).withAlphaComponent(0.56), scan: scan, in: cg)
        case .needs, .message:
            drawFilament(width: 44, ink: Self.amber.withAlphaComponent(0.88), in: cg)
        case .done: break
        }
    }

    private func drawFilament(width: CGFloat, ink: NSColor, scan: CGFloat? = nil, in cg: CGContext) {
        let points = (0...16).map { CGPoint(x: (CGFloat($0) / 16 - 0.5) * width, y: 0) }
        drawSilk(points, ink: ink, endWidth: 1.05, middleWidth: 2.15, scan: scan, in: cg)
    }

    private func drawSilk(_ points: [CGPoint], ink: NSColor, endWidth: CGFloat, middleWidth: CGFloat, scan: CGFloat? = nil, in cg: CGContext) {
        // Offset the sampled centreline along its normals to make one smooth, filled ribbon.
        var upper: [CGPoint] = [], lower: [CGPoint] = []
        for i in points.indices {
            let before = points[max(0, i - 1)], after = points[min(points.count - 1, i + 1)]
            let dx = after.x - before.x, dy = after.y - before.y
            let u = CGFloat(i) / CGFloat(points.count - 1)
            let radius = (endWidth + (middleWidth - endWidth) * pow(sin(u * .pi), 0.55)) / 2
            let length = max(hypot(dx, dy), 0.0001)
            let nx = -dy / length * radius, ny = dx / length * radius
            upper.append(CGPoint(x: points[i].x + nx, y: points[i].y + ny))
            lower.append(CGPoint(x: points[i].x - nx, y: points[i].y - ny))
        }
        let path = CGMutablePath()
        path.addLines(between: upper + lower.reversed())
        path.closeSubpath()
        cg.setFillColor(ink.cgColor)
        cg.addPath(path)
        cg.fillPath()
        if let scan {
            let alabaster = Self.color(0xFAFAFC)
            let clear = alabaster.withAlphaComponent(0).cgColor
            let position = (scan - 0.5) * path.boundingBox.width
            if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                colors: [clear, alabaster.cgColor, clear] as CFArray, locations: [0, 0.5, 1]) {
                cg.saveGState()
                cg.addPath(path)
                cg.clip()
                cg.drawLinearGradient(gradient, start: CGPoint(x: position - 32, y: 0),
                                      end: CGPoint(x: position + 32, y: 0), options: [])
                cg.restoreGState()
            }
        }
    }

}

@MainActor
private final class BarButton: NSButton {
    var icon = ""
    var primary = false
    var run: () -> Void = {}
    private var hovered = false
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        target = self
        action = #selector(activate)
        setButtonType(.momentaryChange)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    @objc private func activate() { run() }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds, xRadius: 2, yRadius: 2)
        let highlighted = isEnabled && (hovered || isHighlighted)
        if primary || highlighted {
            let background = primary
                ? TalkingBarView.color(highlighted ? 0xFFFFFF : 0xF3F3F1).withAlphaComponent(isEnabled ? 1 : 0.38)
                : NSColor.white.withAlphaComponent(0.08)
            background.setFill()
            shape.fill()
        }
        let ink = (primary ? TalkingBarView.color(0x0A0B0E) : TalkingBarView.body)
            .withAlphaComponent(isEnabled || primary ? 1 : 0.35)
        let font = TalkingBarView.font(14, medium: primary)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink, .paragraphStyle: paragraph]
        let titleWidth = min(bounds.width - 8, ceil((title as NSString).size(withAttributes: attrs).width))
        let iconWidth: CGFloat = icon.isEmpty ? 0 : 14
        let gap: CGFloat = !icon.isEmpty && !title.isEmpty ? 6 : 0
        let start = max(4, bounds.midX - (titleWidth + iconWidth + gap) / 2)
        if !icon.isEmpty {
            drawIcon(at: CGPoint(x: start + iconWidth / 2, y: bounds.midY), ink: ink)
        }
        if !title.isEmpty {
            let height = ceil((title as NSString).size(withAttributes: attrs).height)
            let x = start + iconWidth + gap
            (title as NSString).draw(with: CGRect(x: x, y: bounds.midY - height / 2,
                width: bounds.width - x - 4, height: height),
                options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine], attributes: attrs)
        }
        if window?.firstResponder === self {
            TalkingBarView.body.setStroke()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 2, yRadius: 2).stroke()
        }
    }

    private func drawIcon(at center: CGPoint, ink: NSColor) {
        let x = center.x, y = center.y, path = NSBezierPath()
        switch icon {
        case "check":
            path.move(to: CGPoint(x: x - 4, y: y))
            path.line(to: CGPoint(x: x - 1, y: y + 3))
            path.line(to: CGPoint(x: x + 4, y: y - 3))
        case "x":
            path.move(to: CGPoint(x: x - 4, y: y - 4))
            path.line(to: CGPoint(x: x + 4, y: y + 4))
            path.move(to: CGPoint(x: x + 4, y: y - 4))
            path.line(to: CGPoint(x: x - 4, y: y + 4))
        default:
            return
        }
        ink.setStroke()
        path.lineWidth = 1.6
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.stroke()
    }
}
