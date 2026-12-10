import AppKit
import XCTest
@testable import RedpenVoice
import VoiceCore

final class QuietInkTests: XCTestCase {
    @MainActor
    func testCompactStatesAndWorkshopUseTheirOwnFootprints() {
        let view = TalkingBarView(frame: .zero)
        XCTAssertEqual(view.desiredSize(maxWidth: 512), CGSize(width: 116, height: 40))
        view.showTimer = true
        XCTAssertEqual(view.desiredSize(maxWidth: 512), CGSize(width: 164, height: 40))
        view.state = .writing
        view.message = "All your words go in now"
        XCTAssertEqual(view.shownMessage, "")
        XCTAssertEqual(view.desiredSize(maxWidth: 512), CGSize(width: 116, height: 40))
        view.menuOpen = true
        view.frame.size = view.desiredSize(maxWidth: 512)
        view.rebuildControls()
        XCTAssertEqual(view.shownMessage, "All your words go in now")
        guard let wave = view.controlsWaveFrame else { return XCTFail("Missing wave inside the workshop") }
        XCTAssertTrue(view.subviews.allSatisfy {
            $0.frame.midY == wave.midY && !$0.frame.intersects(view.messageFrame)
        })
        view.state = .done
        XCTAssertEqual(view.shownMessage, "")
        XCTAssertEqual(view.desiredSize(maxWidth: 512), CGSize(width: 116, height: 72))
    }

    @MainActor
    func testWorkshopUsesBundledFontWeights() {
        TalkingBarView.registerFonts()
        XCTAssertEqual(TalkingBarView.font(15).fontName, "InstrumentSans-Regular")
        XCTAssertEqual(TalkingBarView.font(15, medium: true).fontName, "InstrumentSans-Medium")
    }

    func testReducedMotionKeepsTheFilamentAndCompletionStill() {
        XCTAssertEqual(QuietInkMotion.settled(at: 0, reducedMotion: true), 1)
        XCTAssertNil(QuietInkMotion.bead(at: 0.8, reducedMotion: true))
        let start = QuietInkMotion.completion(at: 0, handsFree: true, reducedMotion: true)
        let later = QuietInkMotion.completion(at: 0.5, handsFree: true, reducedMotion: true)
        XCTAssertEqual(start.dropRadius, 4)
        XCTAssertEqual(start.dropRadius, later.dropRadius)
        XCTAssertEqual(start.opacity, later.opacity)
        XCTAssertTrue(start.ripples.isEmpty && later.ripples.isEmpty)
    }

    func testHandsFreeStaggersTheSecondRippleAndGivesItTimeToFade() {
        XCTAssertEqual(QuietInkMotion.completionDuration(handsFree: false), 0.70)
        XCTAssertEqual(QuietInkMotion.completionDuration(handsFree: true), 0.95)
        let early = QuietInkMotion.completion(at: 0.30, handsFree: true, reducedMotion: false)
        let twin = QuietInkMotion.completion(at: 0.50, handsFree: true, reducedMotion: false)
        let single = QuietInkMotion.completion(at: 0.35, handsFree: false, reducedMotion: false)
        XCTAssertEqual(early.ripples.count, 1)
        XCTAssertEqual(twin.ripples.count, 2)
        XCTAssertEqual(single.ripples.count, 1)
        XCTAssertGreaterThan(twin.ripples.first?.radius ?? 0, twin.ripples.last?.radius ?? 0)
        XCTAssertEqual(QuietInkMotion.completion(at: 0.95, handsFree: true, reducedMotion: false).opacity, 0)
    }
}
