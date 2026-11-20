import Foundation
import XCTest
@testable import VoiceCore

final class EnterReviewTests: XCTestCase {
    func testVerifiedReturnSurvivesOriginalDeadlineAndSendsOnce() {
        var enter = EnterSend()
        enter.arm(now: 0)
        XCTAssertEqual(enter.keyDown(code: 36, flags: 0, own: false, repeated: false, now: 0), .hold(id: 1))
        enter.disarm()
        XCTAssertTrue(enter.waitLonger(id: 1, now: 4.99))
        XCTAssertFalse(enter.dropAtDeadline(id: 1, now: 5.01))
        XCTAssertEqual(enter.release(id: 1), 36)
        XCTAssertNil(enter.release(id: 1))
        XCTAssertEqual(enter.keyDown(code: 36, flags: 0, own: false, repeated: false, now: 6), .pass)
    }

    func testEnterRequiresEveryWordAtAnUnselectedCaret() {
        func matches(_ words: String, _ before: String, after: String = "", selection: Int = 0) -> Bool {
            EnterSend.wordsAtCaret(words, text: before + after, caret: NSRange(location: before.utf16.count, length: selection))
        }
        XCTAssertTrue(matches("Ready now.", "🙂 Yes, ready now."))
        XCTAssertTrue(matches("Ready now.", "🙂 ready now ", after: "please"))
        XCTAssertTrue(matches("Done!", " all  Done! "))
        XCTAssertFalse(matches("Ready now.", "Ready"))
        XCTAssertFalse(matches("send", "resend"))
        XCTAssertFalse(matches("send", "send elsewhere"))
        XCTAssertFalse(matches("send", "send", after: " something", selection: 2))
        XCTAssertFalse(matches("", "hello"))
    }

    func testUndoDeletesOnlyItsOwnedRunAtTheOriginalCaret() throws {
        let box = "same 🐝 same"
        let run = (box as NSString).range(of: "same", options: .backwards)
        func edit(_ text: String, caret: NSRange) -> DraftReplacement? {
            DraftReplacement(expectedBox: box, actual: text, cursor: caret, draft: "same",
                             replacement: "", exactRange: run, proven: true)
        }
        let end = NSRange(location: NSMaxRange(run), length: 0)
        XCTAssertEqual(try XCTUnwrap(edit(box, caret: end)).expected, "same 🐝 ")
        XCTAssertNil(edit(box, caret: NSRange(location: 4, length: 0)))
        XCTAssertNil(edit(box, caret: run))
        XCTAssertNil(edit("diff 🐝 same", caret: end))
    }
}
