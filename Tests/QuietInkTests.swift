import AppKit
import XCTest
@testable import RedpenVoice
import VoiceCore

final class QuietInkTests: XCTestCase {
    @MainActor
    func testCompactStatesAndWorkshopUseTheirOwnFootprints() {
        let view = TalkingBarView(frame: .zero)
        XCTAssertEqual(view.desiredSize(maxWidth: 512), CGSize(width: 118, height: 22))
        view.showTimer = true
        XCTAssertEqual(view.desiredSize(maxWidth: 512), CGSize(width: 118, height: 22))
        view.state = .listening
        XCTAssertEqual(view.desiredSize(maxWidth: 512), CGSize(width: 152, height: 46))
        view.menuOpen = true
        XCTAssertEqual(view.desiredSize(maxWidth: 512), CGSize(width: 382, height: 54))
        view.state = .writing
        view.menuOpen = false
        view.message = "All your words go in now"
        XCTAssertEqual(view.shownMessage, "")
        XCTAssertEqual(view.desiredSize(maxWidth: 512), CGSize(width: 132, height: 34))
        view.menuOpen = true
        view.frame.size = view.desiredSize(maxWidth: 512)
        view.rebuildControls()
        XCTAssertEqual(view.shownMessage, "All your words go in now")
        guard let wave = view.controlsWaveFrame else { return XCTFail("Missing waveform") }
        XCTAssertTrue(view.subviews.allSatisfy {
            $0.frame.midY == wave.midY && !$0.frame.intersects(view.messageFrame)
        })
        view.state = .done
        XCTAssertEqual(view.shownMessage, "")
        XCTAssertEqual(view.desiredSize(maxWidth: 512), CGSize(width: 132, height: 34))
        view.state = .needs
        view.menuOpen = false
        view.message = "No sound from Scarlett"
        XCTAssertEqual(view.desiredSize(maxWidth: 512), CGSize(width: 404, height: 54))
    }

    @MainActor
    func testWorkshopUsesBundledFontWeights() {
        TalkingBarView.registerFonts()
        XCTAssertEqual(TalkingBarView.font(15).fontName, "InstrumentSans-Regular")
        XCTAssertEqual(TalkingBarView.font(15, medium: true).fontName, "InstrumentSans-Medium")
    }

    @MainActor
    func testLiveBoundsClipHitTestingAndFadeDisablesOutgoingControls() {
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 500, height: 120))
        let view = TalkingBarView(frame: CGRect(x: 22, y: 5, width: 382, height: 54))
        host.addSubview(view)
        view.state = .listening
        view.menuOpen = true
        view.rebuildControls()
        XCTAssertEqual(view.subviews.count, 2)
        for button in view.subviews {
            let center = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: host)
            view.detailsOpacity = 0.4
            XCTAssertTrue(view.hitTest(center) === button)
            view.dismissingDetails = true
            XCTAssertNil(view.hitTest(center))
            view.dismissingDetails = false
        }
        let oldButton = view.subviews[0]
        let oldCenter = oldButton.convert(CGPoint(x: oldButton.bounds.midX, y: oldButton.bounds.midY), to: host)
        view.setFrameSize(QuietInkMotion.talkingSize)
        XCTAssertNil(view.hitTest(oldCenter))
        XCTAssertNil(view.hitTest(view.convert(.zero, to: host)))
    }

    func testRightwardPlacementAnchorsToCompactAndClampsOnTheSameDisplay() {
        let visible = CGRect(x: -1280, y: 38, width: 1280, height: 720)
        var placements = TrialBarPlacement()
        let compact = placements.frame(on: 9, visible: visible, size: QuietInkMotion.talkingSize)
        let expanded = placements.frame(on: 9, visible: visible, size: QuietInkMotion.controlsSize,
                                        anchoredTo: QuietInkMotion.talkingSize)
        XCTAssertEqual(expanded.minX, compact.minX)
        XCTAssertEqual(expanded.midY, compact.midY)
        XCTAssertEqual(expanded.maxX - compact.maxX, 230)
        placements.save(center: CGPoint(x: visible.maxX - 100, y: visible.midY), on: 9, visible: visible, dock: false)
        let clamped = placements.frame(on: 9, visible: visible, size: QuietInkMotion.controlsSize,
                                       anchoredTo: QuietInkMotion.talkingSize)
        XCTAssertEqual(clamped.maxX, visible.maxX)
        XCTAssertEqual(clamped.width, 382)
        XCTAssertEqual(clamped.midY, visible.midY)
    }

    func testFinishingScansFromFrameOneAndReducedMotionKeepsItStill() {
        XCTAssertNotNil(QuietInkMotion.scanPosition(age: 0, reducedMotion: false))
        XCTAssertNotEqual(QuietInkMotion.scanPosition(age: 0, reducedMotion: false),
                          QuietInkMotion.scanPosition(age: 1.0 / 60, reducedMotion: false))
        XCTAssertNil(QuietInkMotion.scanPosition(age: 0, reducedMotion: true))
    }

    func testListeningRiseAndFallUseDifferentResponseTimes() {
        let rise = QuietInkMotion.listeningLevel(0, toward: 1, elapsed: 0.028)
        let fall = QuietInkMotion.listeningLevel(1, toward: 0, elapsed: 0.165)
        XCTAssertEqual(rise, 1 - 1 / exp(1.0), accuracy: 0.0001)
        XCTAssertEqual(fall, 1 / exp(1.0), accuracy: 0.0001)
        XCTAssertGreaterThan(QuietInkMotion.listeningLevel(1, toward: 0, elapsed: 0.028), 0.8)
        XCTAssertEqual(QuietInkMotion.listeningLevel(0.4, toward: 0.9, elapsed: 0), 0.4)
    }

    func testDoneWashAndCheckEaseTogetherThenTheWholeCapsuleFades() {
        let start = QuietInkMotion.doneAppearance(age: 0, reducedMotion: false)
        let first = QuietInkMotion.doneAppearance(age: 1.0 / 60, reducedMotion: false)
        XCTAssertEqual(start.mint, 0)
        XCTAssertEqual(start.checkScale, 0.8)
        XCTAssertGreaterThan(first.mint, 0)
        XCTAssertLessThan(first.mint, 1)
        XCTAssertEqual(first.checkScale, 0.8 + 0.2 * first.mint)
        XCTAssertEqual(QuietInkMotion.doneAppearance(age: 0.065, reducedMotion: false).mint, 1)
        XCTAssertEqual(QuietInkMotion.doneAppearance(age: 0.190, reducedMotion: false).opacity, 1)
        XCTAssertEqual(QuietInkMotion.doneAppearance(age: 0.265, reducedMotion: false).opacity, 0.5, accuracy: 0.0001)
        XCTAssertEqual(QuietInkMotion.doneAppearance(age: 0.340, reducedMotion: false).opacity, 0)
        XCTAssertEqual(QuietInkMotion.doneAppearance(age: 0, reducedMotion: true).mint, 1)
        XCTAssertEqual(QuietInkMotion.doneAppearance(age: 0.300, reducedMotion: true).opacity, 1)
        XCTAssertEqual(QuietInkMotion.doneAppearance(age: 0.340, reducedMotion: true).opacity, 0)
    }
}
