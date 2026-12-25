import AppKit
import XCTest
@testable import RedpenVoice
import VoiceCore

final class HUDRecoveryTests: XCTestCase {
    private func isTemporary(_ path: String) -> Bool {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return ["/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/"].contains {
            resolved.hasPrefix($0)
        }
    }

    override func setUpWithError() throws {
        guard let log = ProcessInfo.processInfo.environment["REDPEN_VOICE_TEST_LOG"], isTemporary(log) else {
            throw XCTSkip("Set REDPEN_VOICE_TEST_LOG to an isolated temporary log.")
        }
    }

    @MainActor
    private final class Fixture {
        static let a = HUD.Screen(id: 1, frame: CGRect(x: 0, y: 0, width: 1280, height: 720),
                                  visibleFrame: CGRect(x: 0, y: 26, width: 1280, height: 664))
        static let b = HUD.Screen(id: 2, frame: CGRect(x: -2300, y: -300, width: 1440, height: 900),
                                  visibleFrame: CGRect(x: -2280, y: -270, width: 1400, height: 820))
        let notifications = NotificationCenter()
        let workspace = NotificationCenter()
        let suite = "RedpenVoice.HUDRecovery." + UUID().uuidString
        lazy var defaults = UserDefaults(suiteName: suite)!
        var screens = [a]
        var pointer = CGPoint(x: a.frame.midX, y: a.frame.midY)
        var time = 0.0
        var work: [(at: Double, item: DispatchWorkItem)] = []
        var reduced = false
        var visible = false
        var orders: [CGRect] = []
        var snapshots = 0
        lazy var hud: HUD = {
            var environment = HUD.Environment()
            environment.screens = { [unowned self] in
                snapshots += 1
                return screens
            }
            environment.pointer = { [unowned self] in pointer }
            environment.clock = { [unowned self] in time }
            environment.reduceMotion = { [unowned self] in reduced }
            environment.enqueue = { [unowned self] delay, item in work.append((time + delay, item)) }
            environment.notifications = notifications
            environment.workspaceNotifications = workspace
            environment.presentation = .init(isVisible: { [unowned self] in visible },
                                             setVisible: { [unowned self] shown in
                visible = shown
                if shown { orders.append(hud.panel.frame) }
            })
            return HUD(defaults: defaults, observesEvents: false, environment: environment)
        }()

        init(reduced: Bool = false) {
            _ = NSApplication.shared
            self.reduced = reduced
        }

        func finish() {
            hud.shutdown()
            defaults.removePersistentDomain(forName: suite)
        }

        func advance(_ seconds: Double) {
            let end = time + seconds
            while let next = work.indices.min(by: { work[$0].at < work[$1].at }), work[next].at <= end {
                let job = work.remove(at: next)
                time = job.at
                if !job.item.isCancelled { job.item.perform() }
            }
            time = end
        }

        func topology() { notifications.post(name: NSApplication.didChangeScreenParametersNotification, object: nil) }
        func recenter(on screen: HUD.Screen) {
            notifications.post(name: Notification.Name("VoiceTrialBarCentreAgain"), object: NSNumber(value: screen.id))
        }
        func dock(_ screen: HUD.Screen) {
            hud.placements.save(center: CGPoint(x: screen.visibleFrame.minX, y: screen.visibleFrame.midY),
                                on: screen.id, visible: screen.visibleFrame, dock: true)
        }
        func assertPresented(in screen: HUD.Screen, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(visible, "Expected window ordering", file: file, line: line)
            XCTAssertTrue(screen.visibleFrame.contains(hud.panel.frame), "Panel must fit the usable frame", file: file, line: line)
            XCTAssertGreaterThan(hud.panel.frame.width, 0, file: file, line: line)
            XCTAssertGreaterThan(hud.panel.frame.height, 0, file: file, line: line)
            XCTAssertEqual(hud.box.layer?.opacity, 1, file: file, line: line)
            XCTAssertFalse(hud.panel.ignoresMouseEvents, file: file, line: line)
            XCTAssertFalse(hud.panel.canBecomeKey, file: file, line: line)
            XCTAssertFalse(hud.panel.canBecomeMain, file: file, line: line)
            XCTAssertTrue(hud.panel.styleMask.contains(.nonactivatingPanel), file: file, line: line)
            XCTAssertFalse(hud.panel.isVisible, "Fixture must suppress real ordering", file: file, line: line)
        }
    }

    @MainActor
    func testSettingsSwitchUpdatesTheLiveHUDUsingOneModel() throws {
        guard let isolated = ProcessInfo.processInfo.environment["REDPEN_VOICE_DIR"],
              Config.dir.standardizedFileURL.path == URL(fileURLWithPath: isolated).standardizedFileURL.path,
              isTemporary(isolated) else {
            throw XCTSkip("Set REDPEN_VOICE_DIR to an isolated temporary directory.")
        }
        let f = Fixture()
        let original = try? Data(contentsOf: Config.url)
        defer {
            f.finish()
            if let original { try? original.write(to: Config.url, options: .atomic) }
            else { try? FileManager.default.removeItem(at: Config.url) }
        }
        Config().save()
        let app = AppDelegate(hud: f.hud)
        let model = app.makeSettingsModel()
        XCTAssertNil(model.config.keepBarOnScreen)
        XCTAssertFalse(f.visible)

        model.config.keepBarOnScreen = true
        XCTAssertEqual(Config.load().keepBarOnScreen, true)
        f.assertPresented(in: Fixture.a)
        model.config.keepBarOnScreen = false
        f.advance(0.13)
        XCTAssertFalse(f.visible)
        XCTAssertEqual(Config.load().keepBarOnScreen, false)

        f.hud.show("", level: true)
        f.hud.level(0.3)
        f.hud.caption("Three separate words")
        f.hud.perform("options")
        f.advance(2)
        f.hud.frame()
        let controls = f.hud.box.subviews.count
        let seconds = f.hud.box.seconds
        XCTAssertGreaterThan(controls, 0)
        model.config.keepBarOnScreen = true
        XCTAssertTrue(f.hud.keepBarOnScreen)
        model.config.keepBarOnScreen = false
        XCTAssertFalse(f.hud.keepBarOnScreen)
        XCTAssertEqual(f.hud.box.state, .listening)
        XCTAssertEqual(f.hud.box.words, 3)
        XCTAssertEqual(f.hud.box.seconds, seconds)
        XCTAssertEqual(f.hud.box.subviews.count, controls)
        XCTAssertEqual(Config.load().keepBarOnScreen, false)
        f.hud.rest()
        f.advance(0.13)
        XCTAssertFalse(f.visible)
    }

    @MainActor
    func testDisplayRemovalOrdersAgainAtChangedAndIdenticalRectangles() {
        for identical in [false, true] {
            let f = Fixture()
            defer { f.finish() }
            let a = Fixture.a
            let b = identical ? HUD.Screen(id: 2, frame: a.frame, visibleFrame: a.visibleFrame) : Fixture.b
            f.hud.captureImmediately()
            f.hud.keepBarOnScreen = true
            let old = f.hud.panel.frame
            f.visible = false
            f.hud.box.layer?.opacity = 0
            let staleFade = CABasicAnimation(keyPath: "opacity")
            staleFade.duration = 60
            f.hud.box.layer?.add(staleFade, forKey: "quietInkVisibility")
            f.hud.panel.ignoresMouseEvents = true
            f.screens = [b]
            f.topology()
            f.advance(0.3)
            f.assertPresented(in: b)
            XCTAssertEqual(f.hud.panel.frame == old, identical)
            XCTAssertNil(f.hud.box.layer?.animation(forKey: "quietInkVisibility"))
            XCTAssertNil(f.hud.placements.position(on: b.id))
        }
    }

    @MainActor
    func testEmptyInvalidAndInitiallyAbsentScreensRecoverOnGuard() {
        for docked in [false, true] {
            let f = Fixture()
            defer { f.finish() }
            let a = Fixture.a
            if docked { f.dock(a) }
            f.hud.captureImmediately()
            f.hud.keepBarOnScreen = true
            let frame = f.hud.panel.frame
            let orders = f.orders.count
            let position = f.hud.placements.position(on: a.id)
            for invalid: [HUD.Screen] in [
                [], [.init(id: a.id, frame: a.frame, visibleFrame: .zero)],
                [.init(id: 0, frame: a.frame, visibleFrame: a.visibleFrame)],
            ] {
                f.screens = invalid
                f.visible = false
                f.topology()
                f.advance(0.3)
                f.hud.recoverIfPending()
                XCTAssertTrue(f.hud.wantsVisible)
                XCTAssertEqual(f.hud.panel.frame, frame)
                XCTAssertEqual(f.orders.count, orders)
                XCTAssertEqual(f.hud.placements.position(on: a.id), position)
            }
            f.screens = [a]
            f.hud.recoverIfPending()
            f.assertPresented(in: a)
            XCTAssertEqual(f.hud.panel.frame, frame)
            XCTAssertEqual(f.hud.box.tucked, docked)
            let recoveredOrders = f.orders.count
            let recoveredSnapshots = f.snapshots
            for _ in 0..<3 { f.hud.recoverIfPending() }
            XCTAssertEqual(f.orders.count, recoveredOrders)
            XCTAssertEqual(f.snapshots, recoveredSnapshots)
        }
        let f = Fixture()
        defer { f.finish() }
        f.screens = []
        f.hud.keepBarOnScreen = true
        XCTAssertTrue(f.hud.wantsVisible)
        XCTAssertTrue(f.orders.isEmpty)
        f.hud.show("", level: true)
        XCTAssertTrue(f.orders.isEmpty)
        f.screens = [Fixture.a]
        f.hud.recoverIfPending()
        f.assertPresented(in: Fixture.a)
        XCTAssertEqual(f.hud.box.state, .listening)
    }

    @MainActor
    func testEachWorkspaceSignalOrdersAndCoalescesASettledFollowUp() {
        for signal in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                       NSWorkspace.activeSpaceDidChangeNotification] {
            let f = Fixture()
            defer { f.finish() }
            f.hud.keepBarOnScreen = true
            f.visible = false
            f.orders.removeAll()
            let snapshots = f.snapshots
            for _ in 0..<4 { f.workspace.post(name: signal, object: nil) }
            f.advance(0)
            f.assertPresented(in: Fixture.a)
            XCTAssertEqual(f.orders.count, 1)
            XCTAssertEqual(f.snapshots, snapshots + 1)
            f.visible = false
            f.advance(0.4)
            f.assertPresented(in: Fixture.a)
            XCTAssertEqual(f.orders.count, 2)
            XCTAssertEqual(f.snapshots, snapshots + 2)
            f.hud.recoverIfPending()
            f.advance(1)
            XCTAssertEqual(f.orders.count, 2)
        }
    }

    @MainActor
    func testPressAcrossGapSnapsAndActiveCaptureSurvivesSettingsAndWake() {
        let f = Fixture()
        defer { f.finish() }
        let (a, b) = (Fixture.a, Fixture.b)
        f.screens = [a, b]
        f.hud.captureImmediately()
        f.hud.keepBarOnScreen = true
        f.pointer = CGPoint(x: b.frame.midX, y: b.frame.midY)
        f.hud.captureImmediately()
        f.hud.show("", level: true)
        XCTAssertTrue(b.visibleFrame.contains(f.orders.last ?? .zero))
        XCTAssertEqual(f.hud.panel.frame.size, QuietInkMotion.talkingSize)
        f.pointer = CGPoint(x: a.frame.midX, y: a.frame.midY)
        f.recenter(on: a)
        f.workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        f.advance(0.3)
        f.assertPresented(in: b)
        XCTAssertEqual(f.hud.box.state, .listening)
        f.hud.perform("options")
        XCTAssertEqual(f.hud.panel.frame.size, QuietInkMotion.talkingSize, "Same-display expansion still animates")
        f.advance(0.3)
        f.hud.frame()
        XCTAssertEqual(f.hud.panel.frame.size, QuietInkMotion.controlsSize)
    }

    @MainActor
    func testIdleSettingsRecentersOnInvokingDisplayAndUnplugCancelsDrag() {
        let f = Fixture()
        defer { f.finish() }
        let (a, b) = (Fixture.a, Fixture.b)
        f.screens = [a, b]
        f.dock(b)
        f.hud.captureImmediately()
        f.hud.keepBarOnScreen = true
        f.recenter(on: b)
        f.advance(0.4)
        f.assertPresented(in: b)
        XCTAssertNil(f.hud.placements.position(on: b.id))
        f.visible = false
        // With native recovery, idle workspace events follow the pointer back to A.
        f.workspace.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        f.advance(0.4)
        f.assertPresented(in: a)
        let start = CGPoint(x: f.hud.panel.frame.midX, y: f.hud.panel.frame.midY)
        var starts = 0
        f.hud.onStart = { starts += 1 }
        f.hud.box.beginPointer(at: start, local: .zero)
        f.hud.box.movePointer(to: CGPoint(x: start.x + 100, y: start.y + 150))
        f.screens = [b]
        f.topology()
        f.advance(0.4)
        let recovered = f.hud.panel.frame
        f.hud.box.endPointer()
        XCTAssertEqual(f.hud.panel.frame, recovered)
        XCTAssertNil(f.hud.placements.position(on: b.id))
        XCTAssertEqual(starts, 0)

        f.hud.box.beginPointer(at: CGPoint(x: recovered.midX, y: recovered.midY), local: .zero)
        f.hud.box.movePointer(to: CGPoint(x: recovered.midX + 55, y: recovered.midY + 100))
        f.hud.box.endPointer()
        XCTAssertNotNil(f.hud.placements.position(on: b.id))
        XCTAssertGreaterThan(f.hud.panel.frame.midY, recovered.midY)

        // Reconfiguration between down/up can invalidate a potential click as well as a moved drag.
        f.hud.box.beginPointer(at: .zero, local: .zero)
        let moved = HUD.Screen(id: b.id, frame: b.frame.offsetBy(dx: 100, dy: 0),
                               visibleFrame: b.visibleFrame.offsetBy(dx: 100, dy: 0))
        f.screens = [moved]
        f.topology()
        f.advance(0.4)
        f.hud.box.endPointer()
        XCTAssertEqual(starts, 0)
    }

    @MainActor
    func testSurvivorDockPolicyWithOnAndOff() {
        for (keep, survivorDock) in [(false, false), (false, true), (true, false)] {
            let f = Fixture()
            defer { f.finish() }
            let (a, b) = (Fixture.a, Fixture.b)
            f.screens = [a, b]
            f.dock(a)
            if survivorDock { f.dock(b) }
            f.hud.captureImmediately()
            f.hud.keepBarOnScreen = keep
            f.hud.rest()
            XCTAssertTrue(f.hud.box.tucked)
            f.screens = []
            f.topology()
            f.advance(0.4)
            XCTAssertTrue(f.hud.wantsVisible)
            f.screens = [b]
            f.topology()
            f.advance(0.4)
            XCTAssertEqual(f.visible, keep || survivorDock)
            if keep || survivorDock {
                f.assertPresented(in: b)
                XCTAssertEqual(f.hud.box.tucked, survivorDock)
                XCTAssertEqual(f.hud.panel.frame.width, survivorDock ? 12 : QuietInkMotion.restingSize.width)
            }
            if !survivorDock { XCTAssertNil(f.hud.placements.position(on: b.id)) }
            XCTAssertNotNil(f.hud.placements.position(on: a.id))
        }
    }

    @MainActor
    func testHideInterruptionAndDoneKeepTheirTimingWithBothMotionSettings() {
        for reduced in [false, true] {
            let f = Fixture(reduced: reduced)
            defer { f.finish() }
            let a = Fixture.a
            f.hud.keepBarOnScreen = true
            f.hud.keepBarOnScreen = false
            if !reduced { XCTAssertTrue(f.visible); XCTAssertTrue(f.hud.panel.ignoresMouseEvents) }
            f.hud.keepBarOnScreen = true
            f.advance(0.13)
            f.assertPresented(in: a)
            f.hud.keepBarOnScreen = false
            f.advance(0.06)
            f.hud.show("", level: true)
            f.advance(0.13)
            f.assertPresented(in: a)
            XCTAssertEqual(f.hud.box.state, .listening)

            f.hud.keepBarOnScreen = true
            f.hud.writing()
            f.hud.hide()
            let count = f.orders.count
            XCTAssertEqual(f.hud.box.layer?.opacity, reduced ? 1 : 0)
            XCTAssertTrue(f.hud.panel.ignoresMouseEvents)
            let hadDoneAnimation = f.hud.box.layer?.animation(forKey: "obsidianDoneFade") != nil
            f.topology()
            f.advance(0.33)
            XCTAssertEqual(f.hud.box.state, .done)
            XCTAssertEqual(f.hud.box.layer?.animation(forKey: "obsidianDoneFade") != nil, hadDoneAnimation)
            XCTAssertEqual(f.hud.box.layer?.opacity, reduced ? 1 : 0)
            XCTAssertTrue(f.hud.panel.ignoresMouseEvents)
            XCTAssertEqual(f.orders.count, count)
            f.advance(0.02)
            if !reduced {
                XCTAssertFalse(f.visible)
                f.topology()
                f.advance(0.02)
                XCTAssertFalse(f.visible, "Screen changes must preserve the 60 ms gap")
                XCTAssertEqual(f.orders.count, count)
                f.advance(0.04)
            }
            XCTAssertTrue(f.visible)
            XCTAssertEqual(f.hud.box.state, .resting)
            XCTAssertFalse(f.hud.panel.ignoresMouseEvents)
        }
    }

    @MainActor
    func testRecoveryKeepsNoticeQuestionAndResizeStateWithBothMotionSettings() {
        for reduced in [false, true] {
            let f = Fixture(reduced: reduced)
            defer { f.finish() }
            let (a, b) = (Fixture.a, Fixture.b)
            f.hud.flash("Saved for later", for: 0.5)
            f.visible = false
            f.topology()
            f.advance(0.49)
            f.assertPresented(in: a)
            XCTAssertEqual(f.hud.box.message, "Saved for later")
            f.advance(0.02)
            XCTAssertFalse(f.hud.wantsVisible)
            f.advance(0.13)
            XCTAssertFalse(f.visible)

            var answers: [Bool] = []
            f.hud.ask("Insert now?", yes: "Insert", no: "Keep", for: 0.5) { answers.append($0) }
            f.screens = [b]
            f.topology()
            f.advance(0.49)
            f.assertPresented(in: b)
            XCTAssertTrue(f.hud.isAsking)
            XCTAssertEqual(f.hud.box.choices, ["Insert", "Keep"])
            let buttons = f.hud.box.subviews.compactMap { $0 as? NSButton }
            XCTAssertEqual(buttons.map(\.title).filter { !$0.isEmpty }, ["Insert", "Keep"])
            let insert = buttons.first { $0.title == "Insert" }
            XCTAssertNotNil(insert)
            insert?.performClick(nil)
            f.advance(0.15)
            XCTAssertEqual(answers, [true])
            XCTAssertFalse(f.visible)
            f.hud.ask("Try again?", yes: "Yes", no: "No", for: 0.4) { answers.append($0) }
            f.topology()
            f.advance(0.39)
            XCTAssertTrue(f.hud.isAsking)
            f.advance(0.02)
            XCTAssertFalse(f.hud.isAsking)
            XCTAssertEqual(answers, [true])

            f.hud.show("", level: true)
            f.hud.level(0.5)
            f.hud.caption("Four words stay here")
            f.hud.perform("options")
            f.screens = [a]
            f.topology()
            f.advance(0)
            f.assertPresented(in: a)
            XCTAssertEqual(f.hud.box.state, .listening)
            XCTAssertEqual(f.hud.box.words, 4)
            XCTAssertEqual(f.hud.box.workshopText, "Four words stay here")
            XCTAssertEqual(f.hud.panel.frame.size, f.hud.box.desiredSize(maxWidth: a.visibleFrame.width))
            XCTAssertEqual(f.hud.box.subviews.count, 2)
            f.hud.dismissExtras()
            f.hud.writing("Writing notice", showNotice: true)
            f.visible = false
            f.topology()
            f.advance(0)
            f.assertPresented(in: a)
            XCTAssertEqual(f.hud.box.state, .writing)
            XCTAssertEqual(f.hud.box.message, "Writing notice")
            f.hud.show("No sound from test mic", level: false)
            f.visible = false
            f.topology()
            f.advance(0)
            f.assertPresented(in: a)
            XCTAssertEqual(f.hud.box.state, .needs)
            XCTAssertEqual(f.hud.box.subviews.count, 2)
        }
    }

    @MainActor
    func testQueuedRecoveryRereadsDismissalNewRecordingAndShutdown() {
        let f = Fixture()
        defer { f.finish() }
        f.hud.flash("Dismiss me", for: 0.1)
        f.topology()
        f.hud.dismissExtras()
        let orders = f.orders.count
        f.advance(0.4)
        XCTAssertEqual(f.orders.count, orders)
        XCTAssertFalse(f.visible)

        f.hud.flash("Old", for: 0.1)
        f.topology()
        f.hud.show("", level: true)
        f.advance(0.4)
        XCTAssertEqual(f.hud.box.state, .listening)
        f.assertPresented(in: Fixture.a)

        // A new recording owns its state even when the prior fade finishes during a display outage.
        f.hud.rest()
        f.screens = []
        f.visible = false
        let deferredOrders = f.orders.count
        f.hud.show("", level: true)
        f.hud.caption("Still listening")
        f.advance(0.2)
        XCTAssertEqual(f.orders.count, deferredOrders)
        XCTAssertEqual(f.hud.box.state, .listening)
        f.screens = [Fixture.a]
        f.hud.recoverIfPending()
        f.assertPresented(in: Fixture.a)
        XCTAssertEqual(f.hud.box.message, "Still listening")

        f.topology()
        f.hud.shutdown()
        let afterShutdown = f.orders.count
        f.advance(0.5)
        f.topology()
        f.workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        f.recenter(on: Fixture.a)
        f.hud.recoverIfPending()
        f.advance(0.5)
        XCTAssertEqual(f.orders.count, afterShutdown)
        XCTAssertFalse(f.visible)
    }
}
