import AppKit
import CoreText
import VoiceCore

/// The unframed Quiet Ink mark and its unified controls and notices.
@MainActor
final class TalkingBarView: NSView {
    static func color(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
    // The workshop is dark over other apps, regardless of the selected window appearance.
    static var surface: NSColor { color(0x101116) }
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
    var indicatorColour = VoiceIndicator.colour(VoiceIndicator.defaultColour)
    /// Only the embedded Settings preview supplies a backdrop. The floating HUD stays transparent.
    var previewBackdrop: NSColor?
    var style = "pen"
    var small = false
    var smallNeedsMessage = false
    var showTimer = false
    var dragged = false
    var tucked = false
    var recordingActive: Bool { state == .listening || (state == .needs && canKeepBar) }
    var hasRecordingControls: Bool { state == .listening || state == .writing || (state == .needs && canKeepBar) }
    var compact: Bool { false }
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
    var handsFreeDone = false
    var choices: [String] = []
    var canFinish = true
    var canCancel = true
    var canPaste = true
    var canKeepBar = false
    var keepBarOnScreen = false
    var talkKey = "Fn"
    var onAction: (String) -> Void = { _ in }
    var onDrag: (CGPoint, Bool) -> Void = { _, _ in }
    var onReveal: (Bool) -> Void = { _ in }
    private var buttons: [BarButton] = []
    private var dragStart: CGPoint?
    private var dragOrigin = CGPoint.zero
    private var dragSize = CGSize.zero
    private var pointerWasTucked = false
    private var moved = false
    private var gripPressed = false
    private var hoverGrip = false
    private var workshop: WorkshopLayout?
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }
    var railHeight: CGFloat { tucked ? 44 : 40 }
    var messageFrame: CGRect { workshop?.message ?? .zero }
    var workshopFrame: CGRect? { workshop?.surface }
    var controlsWaveFrame: CGRect? { workshop?.wave }

    private struct Action {
        let title: String
        let name: String
        var icon = ""
        var primary = false
        var enabled = true

        @MainActor var width: CGFloat {
            if title.isEmpty { return 32 }
            return ceil((title as NSString).size(withAttributes: [.font: TalkingBarView.font(14, medium: primary)]).width)
                + (icon.isEmpty ? 24 : 46)
        }
    }

    private struct WorkshopLayout {
        var surface: CGRect
        var message = CGRect.zero
        var wave: CGRect?
        var clock: CGRect?
        var accent: NSColor?
        var actions: [(Action, CGRect)] = []
    }

    private static let shadowInset: CGFloat = 12
    private static let rowHeight: CGFloat = 56
    private static let padding: CGFloat = 12
    private static let buttonHeight: CGFloat = 32

    var messageAttributes: [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        return [.font: Self.font(15), .foregroundColor: Self.text, .paragraphStyle: paragraph]
    }

    func messageHeight(width: CGFloat) -> CGFloat {
        guard !shownMessage.isEmpty else { return 0 }
        return ceil((shownMessage as NSString).boundingRect(with: CGSize(width: max(1, width), height: 2000),
                    options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: messageAttributes).height)
    }

    private var noticeActions: [Action] {
        if microphoneWarning {
            return [Action(title: "Check microphone", name: "settings", primary: true),
                    Action(title: "", name: "dismiss-mic", icon: "x")]
        }
        return choices.enumerated().map { index, title in
            Action(title: title, name: "choice\(index)", icon: title == "Copy" ? "check" : "", primary: index == 0)
        }
    }

    var framed: Bool { !tucked && (controlsOpen || microphoneWarning || !shownMessage.isEmpty || !choices.isEmpty) }

    private func workshopLayout(width: CGFloat) -> WorkshopLayout? {
        guard framed else {
            return nil
        }
        let inset = Self.shadowInset, pad = Self.padding, row = Self.rowHeight
        let left = inset + pad, right = width - left
        var layout = WorkshopLayout(surface: CGRect(x: inset, y: inset, width: width - 2 * inset, height: row))
        if controlsOpen {
            let finish = Action(title: "Finish", name: "finish", icon: "check", primary: true, enabled: canFinish)
            let cancel = Action(title: "", name: "cancel", icon: "x", enabled: canCancel)
            let settings = Action(title: "", name: "settings", icon: "overflow")
            let detailHeight = messageHeight(width: right - left)
            let addedHeight = detailHeight > 0 ? detailHeight + 12 : 0
            let rowTop = inset + addedHeight
            let y = rowTop + (row - Self.buttonHeight) / 2
            var x = right
            for action in [settings, cancel, finish] {
                x -= action.width
                layout.actions.insert((action, CGRect(x: x, y: y, width: action.width, height: Self.buttonHeight)), at: 0)
                x -= 6
            }
            let clockX = min(left + 116, x - 51)
            layout.clock = CGRect(x: clockX, y: rowTop, width: 50, height: row)
            layout.wave = CGRect(x: left, y: rowTop, width: max(0, clockX - left - 4), height: row)
            layout.message = CGRect(x: left, y: inset + 8, width: right - left, height: detailHeight)
            layout.surface.size.height += addedHeight
            return layout
        }

        let actions = noticeActions
        let accent = microphoneWarning ? Self.amber : choices.first == "Copy" || success ? Self.mint : nil
        let textX = left + (accent == nil ? 0 : 48)
        let actionsWidth = actions.map(\.width).reduce(0, +) + CGFloat(max(0, actions.count - 1)) * 8
        let inlineTextWidth = right - textX - actionsWidth - (actions.isEmpty ? 0 : 14)
        let inline = inlineTextWidth >= 120 || actions.isEmpty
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
                x += action.width + 8
            }
        } else {
            layout.message = CGRect(x: textX, y: inset + pad, width: textWidth, height: textHeight)
            var x = left, y = layout.message.maxY + 10
            for action in actions {
                let actionWidth = min(action.width, right - left)
                if x > left && x + actionWidth > right { x = left; y += Self.buttonHeight + 6 }
                layout.actions.append((action, CGRect(x: x, y: y, width: actionWidth, height: Self.buttonHeight)))
                x += actionWidth + 8
            }
            layout.surface.size.height = y + Self.buttonHeight + pad - inset
        }
        if let accent {
            layout.accent = accent
            layout.wave = CGRect(x: left, y: layout.message.midY - 8, width: 34, height: 16)
        }
        return layout
    }

    func desiredSize(maxWidth: CGFloat) -> CGSize {
        let expanded = controlsOpen || microphoneWarning || !shownMessage.isEmpty || !choices.isEmpty
        let timed = showTimer && (state == .resting || state == .listening)
        var size = TrialBarPlacement.size(timer: timed, dragged: dragged, expanded: controlsOpen, tucked: tucked)
        if state == .done { size.height = QuietInkMotion.completionHeight }
        if expanded && !controlsOpen {
            let messageWidth = ceil((shownMessage as NSString).size(withAttributes: messageAttributes).width)
            let actionWidth = noticeActions.reduce(CGFloat(0)) { $0 + $1.width + 8 }
            let accentWidth: CGFloat = microphoneWarning || choices.first == "Copy" || success ? 48 : 0
            size.width = min(540, max(248, messageWidth + actionWidth + accentWidth + 64))
        }
        size.width = min(maxWidth, size.width)
        if let layout = workshopLayout(width: size.width) {
            size.height = layout.surface.maxY + Self.shadowInset
        }
        return size
    }

    func rebuildControls() {
        buttons.forEach { $0.removeFromSuperview() }
        buttons.removeAll()
        workshop = workshopLayout(width: bounds.width)
        for (action, frame) in workshop?.actions ?? [] {
            let button = BarButton(frame: frame)
            button.title = action.title
            button.icon = action.icon
            button.primary = action.primary
            button.isEnabled = action.enabled
            button.run = { [weak self] in self?.onAction(action.name) }
            let label = action.title.isEmpty
                ? (action.name == "dismiss-mic" ? "Dismiss microphone warning" : action.name.capitalized)
                : action.title
            button.setAccessibilityLabel(label)
            button.toolTip = label
            addSubview(button)
            buttons.append(button)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(menuOpen || !choices.isEmpty || state == .message || state == .needs ? .group : .button)
        setAccessibilityLabel(tucked ? "Reveal Voice" : recordingActive ? "Recording. Show Finish, Cancel and Settings" : state == .resting ? "Start dictation" : state.rawValue.capitalized)
        let accessibleMessage = message
        setAccessibilityValue(accessibleMessage.isEmpty ? (showTimer ? "\(seconds) seconds" : "") : accessibleMessage)
        toolTip = hasRecordingControls ? (message.isEmpty ? "Click for Finish, Cancel and Settings." : message + " Click for details and controls.") : nil
        needsDisplay = true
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
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func resetCursorRects() {
        addCursorRect(CGRect(x: 0, y: bounds.height - railHeight, width: max(0, bounds.width - (state == .done ? 0 : 40)), height: railHeight), cursor: .openHand)
    }
    override func mouseMoved(with event: NSEvent) {
        hoverGrip = CGRect(x: 8, y: bounds.height - railHeight, width: 20, height: railHeight).contains(convert(event.locationInWindow, from: nil))
        needsDisplay = true
    }
    override func mouseEntered(with event: NSEvent) {
        if tucked { onReveal(true) }
    }
    override func mouseExited(with event: NSEvent) {
        hoverGrip = false; needsDisplay = true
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
        dragStart = point; dragOrigin = window?.frame.origin ?? .zero; dragSize = window?.frame.size ?? bounds.size; moved = false
        pointerWasTucked = tucked
        gripPressed = CGRect(x: 8, y: bounds.height - railHeight, width: 24, height: railHeight).contains(local)
    }
    override func mouseDragged(with event: NSEvent) {
        movePointer(to: NSEvent.mouseLocation)
    }
    func movePointer(to now: CGPoint) {
        guard let start = dragStart else { return }
        let dx = now.x - start.x, dy = now.y - start.y
        if abs(dx) + abs(dy) > 3 { moved = true }
        if moved {
            NSCursor.closedHand.set()
            let size = window?.frame.size ?? dragSize
            onDrag(CGPoint(x: dragOrigin.x + dx + (dragSize.width - size.width) / 2,
                           y: dragOrigin.y + dy + (dragSize.height - size.height) / 2), false)
        }
    }
    override func mouseUp(with event: NSEvent) { endPointer() }
    func endPointer() {
        guard dragStart != nil else { return }
        dragStart = nil
        if moved { onDrag(window?.frame.origin ?? dragOrigin, true) }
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
        // Clear previously painted pixels when a full notice contracts into the transparent mark.
        (previewBackdrop ?? .clear).setFill()
        bounds.fill(using: .copy)
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        if tucked {
            Self.body.setFill()
            NSBezierPath(roundedRect: CGRect(x: 4, y: (bounds.height - 18) / 2, width: 3, height: 18),
                         xRadius: 1.5, yRadius: 1.5).fill()
            return
        }
        if let workshop {
            drawWorkshop(workshop.surface, in: cg)
            if !shownMessage.isEmpty {
                (shownMessage as NSString).draw(with: workshop.message,
                    options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: messageAttributes)
            }
            if let wave = workshop.wave {
                if let accent = workshop.accent {
                    drawFilament(at: CGPoint(x: wave.midX, y: wave.midY), width: wave.width, ink: accent, in: cg)
                } else {
                    drawMark(at: CGPoint(x: wave.midX, y: wave.midY), scale: min(1, wave.width / 108), in: cg)
                }
            }
            if let clock = workshop.clock {
                drawClock(at: CGPoint(x: clock.minX, y: clock.midY))
                cg.setFillColor(NSColor.white.withAlphaComponent(0.08).cgColor)
                cg.fill(CGRect(x: clock.maxX, y: clock.midY - 12, width: 1, height: 24))
            }
        } else {
            let timed = showTimer && (state == .resting || state == .listening)
            let center = CGPoint(x: bounds.midX - (timed ? 24 : 0), y: bounds.midY)
            drawMark(at: center, scale: 1, in: cg)
            if timed { drawClock(at: CGPoint(x: center.x + 58, y: center.y), unframed: true) }
        }
    }

    private func drawWorkshop(_ rect: CGRect, in cg: CGContext) {
        let outline = CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil)
        cg.saveGState()
        cg.setShadow(offset: CGSize(width: 0, height: -3), blur: 9,
                     color: NSColor.black.withAlphaComponent(0.52).cgColor)
        cg.setFillColor(Self.surface.cgColor)
        cg.addPath(outline)
        cg.fillPath()
        cg.restoreGState()

        cg.saveGState()
        cg.addPath(outline)
        cg.clip()
        if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
            colors: [Self.color(0x1C1E26).cgColor, Self.surface.cgColor] as CFArray, locations: nil) {
            cg.drawLinearGradient(gradient, start: CGPoint(x: rect.midX, y: rect.minY),
                                  end: CGPoint(x: rect.midX, y: rect.maxY), options: [])
        }
        cg.setStrokeColor(NSColor.white.withAlphaComponent(0.06).cgColor)
        cg.setLineWidth(2)
        cg.addPath(outline)
        cg.strokePath()
        cg.setFillColor(NSColor.white.withAlphaComponent(0.11).cgColor)
        cg.fill(CGRect(x: rect.minX + 3, y: rect.minY + 1, width: rect.width - 6, height: 0.5))
        cg.restoreGState()
    }

    private func drawClock(at point: CGPoint, unframed: Bool = false) {
        let clock = "\(seconds / 60):\(String(format: "%02d", seconds % 60))"
        var attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .medium),
            .foregroundColor: Self.text.withAlphaComponent(0.86)
        ]
        let origin = CGPoint(x: point.x, y: point.y - (clock as NSString).size(withAttributes: attrs).height / 2)
        if unframed {
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.9)
            shadow.shadowBlurRadius = 2
            shadow.shadowOffset = .zero
            attrs[.shadow] = shadow
            (clock as NSString).draw(at: origin, withAttributes: attrs)
        }
        (clock as NSString).draw(at: origin, withAttributes: attrs)
    }

    private func drawMark(at center: CGPoint, scale: CGFloat, in cg: CGContext) {
        guard scale > 0 else { return }
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.translateBy(x: center.x, y: center.y)
        cg.scaleBy(x: scale, y: scale)
        switch state {
        case .resting:
            drawFilament(at: .zero, width: QuietInkMotion.restingWidth,
                         ink: indicatorColour.withAlphaComponent(0.72), in: cg)
        case .writing:
            let settled = QuietInkMotion.settled(at: stateAge, reducedMotion: reducedMotion)
            if settled < 1 {
                drawListeningWave(flatten: settled, in: cg)
            }
            let filamentOpacity = indicatorShape == .ribbon && settled < 1 ? 0 : settled
            if filamentOpacity > 0 {
                drawFilament(at: .zero, width: QuietInkMotion.filamentWidth,
                             ink: indicatorColour.withAlphaComponent(filamentOpacity), in: cg)
            }
            if let bead = QuietInkMotion.bead(at: stateAge, reducedMotion: reducedMotion) {
                let x = (bead - 0.5) * QuietInkMotion.filamentWidth
                let opacity = min(1, 12 * min(bead, 1 - bead))
                cg.saveGState()
                cg.clip(to: CGRect(x: -48, y: -4, width: 96, height: 8))
                bloom(at: CGPoint(x: x, y: 0), radius: 5, ink: .white, opacity: opacity * 0.55, in: cg)
                cg.setFillColor(NSColor.white.withAlphaComponent(opacity * 0.87).cgColor)
                cg.fillEllipse(in: CGRect(x: x - 2.4, y: -0.8, width: 4.8, height: 1.6))
                cg.restoreGState()
            }
        case .done:
            let motion = QuietInkMotion.completion(at: stateAge, handsFree: handsFreeDone, reducedMotion: reducedMotion)
            drawFilament(at: .zero, width: motion.filamentWidth, ink: indicatorColour, in: cg)
            if motion.dropRadius > 0 {
                bloom(at: .zero, radius: 24, ink: Self.mint, opacity: motion.opacity * 0.36, in: cg)
                cg.setFillColor(Self.mint.withAlphaComponent(motion.opacity).cgColor)
                let r = motion.dropRadius
                cg.fillEllipse(in: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r))
            }
            for ring in motion.ripples {
                cg.setStrokeColor(Self.mint.withAlphaComponent(ring.opacity * motion.opacity).cgColor)
                cg.setLineWidth(ring.width)
                let r = ring.radius
                cg.strokeEllipse(in: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r))
            }
        case .listening:
            drawListeningWave(flatten: 0, in: cg)
        case .needs:
            drawFilament(at: .zero, width: 44, ink: Self.amber, in: cg)
        case .message:
            break
        }
    }

    private func drawListeningWave(flatten: CGFloat, in cg: CGContext) {
        let count = indicatorShape == .strokes ? 3 : indicatorShape == .thread ? 2 : 1
        for index in 0..<count {
            let points = VoiceIndicator.points(shape: indicatorShape, stroke: index, level: smooth, phase: phase,
                                               reducedMotion: reducedMotion).map {
                CGPoint(x: ($0.x - 58) * (1 - 0.04 * flatten), y: ($0.y - 20) * (1 - flatten))
            }
            if indicatorShape == .ribbon {
                drawSilk(points, ink: indicatorColour, endWidth: 1.2, middleWidth: 3.6 - 1.5 * flatten, in: cg)
            } else {
                let alpha: CGFloat = index == 1 && indicatorShape == .thread ? 0.72 : 1
                let width: CGFloat = indicatorShape == .strokes ? 3.0 : 1.7
                drawSilk(points, ink: indicatorColour.withAlphaComponent(alpha * (1 - flatten)),
                         endWidth: width * 0.7, middleWidth: width, in: cg)
            }
        }
    }

    private func drawFilament(at center: CGPoint, width: CGFloat, ink: NSColor, in cg: CGContext) {
        guard width > 0.1 else { return }
        let points = (0...16).map { CGPoint(x: center.x + (CGFloat($0) / 16 - 0.5) * width, y: center.y) }
        drawSilk(points, ink: ink, endWidth: 1.1, middleWidth: 2.1, in: cg)
    }

    private func drawSilk(_ points: [CGPoint], ink: NSColor, endWidth: CGFloat, middleWidth: CGFloat, in cg: CGContext) {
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
        cg.saveGState()
        cg.setStrokeColor(NSColor.black.withAlphaComponent(0.38 * ink.alphaComponent).cgColor)
        cg.setLineWidth(1.1)
        cg.setLineJoin(.round)
        cg.addPath(path)
        cg.strokePath()
        cg.setShadow(offset: .zero, blur: 4, color: ink.withAlphaComponent(0.45 * ink.alphaComponent).cgColor)
        cg.setFillColor(ink.cgColor)
        cg.addPath(path)
        cg.fillPath()
        cg.restoreGState()
    }

    private func bloom(at center: CGPoint, radius: CGFloat, ink: NSColor, opacity: CGFloat, in cg: CGContext) {
        guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
            colors: [ink.withAlphaComponent(opacity).cgColor, ink.withAlphaComponent(0).cgColor] as CFArray,
            locations: nil) else { return }
        cg.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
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
        let ink = (primary ? TalkingBarView.color(0x0B0C0F) : TalkingBarView.body)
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
        case "overflow":
            ink.setFill()
            for offset in [-4.0, 0, 4] {
                NSBezierPath(ovalIn: CGRect(x: x + offset - 1, y: y - 1, width: 2, height: 2)).fill()
            }
            return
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
