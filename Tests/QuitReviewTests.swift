import XCTest
@testable import RedpenVoice

final class QuitReviewTests: XCTestCase {
    func testCancelOrFinalWriterAnswersDeferredQuitExactlyOnce() {
        var quit = DictationQuit.idle
        XCTAssertEqual(quit.request(unfinished: false), .quit)
        XCTAssertEqual(quit.request(unfinished: true), .finishFirst)
        XCTAssertEqual(quit.request(unfinished: true), .alreadyWaiting)
        XCTAssertFalse(quit.workChanged(unfinished: true))
        XCTAssertTrue(quit.workChanged(unfinished: false))
        XCTAssertFalse(quit.workChanged(unfinished: false))
        XCTAssertFalse(quit.timeout())
    }

    func testDeadlineCancelsQuitAndLeavesUnfinishedDictationRecoverable() {
        var quit = DictationQuit.idle
        XCTAssertEqual(quit.request(unfinished: true), .finishFirst)
        XCTAssertTrue(quit.timeout())
        XCTAssertFalse(quit.timeout())
        XCTAssertEqual(quit.request(unfinished: true), .askBeforeDiscarding)
        // Choosing Keep Writing leaves this dictation's explicit quit option available.
        XCTAssertEqual(quit.request(unfinished: true), .askBeforeDiscarding)
        XCTAssertFalse(quit.workChanged(unfinished: false))
        // A later dictation gets its own full wait.
        XCTAssertEqual(quit.request(unfinished: true), .finishFirst)
    }
}
