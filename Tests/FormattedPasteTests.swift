import XCTest
import VoiceCore

final class FormattedPasteTests: XCTestCase {
    func testReadBackRequiresAllParagraphsAndBlankLines() {
        let words = "Hello!\n\n1. One\n2. Two"
        let caret = NSRange(location: 0, length: 0)
        let evidence = PasteEvidence(before: "", range: caret, text: words, loose: true)
        XCTAssertTrue(evidence.landed(value: words, range: nil))
        XCTAssertTrue(evidence.landed(value: words.replacingOccurrences(of: "\n", with: "\r\n"), range: nil))
        XCTAssertFalse(evidence.landed(value: words.replacingOccurrences(of: "\n\n", with: "\n"), range: nil))
        XCTAssertFalse(evidence.landed(value: words.replacingOccurrences(of: "\n", with: " "), range: nil))
        XCTAssertFalse(evidence.landed(value: nil, range: NSRange(location: words.utf16.count, length: 0)))
    }
}
