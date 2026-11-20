import AppKit
import XCTest
import VoiceCore

final class FormattedPasteTests: XCTestCase {
    @MainActor func testPrivatePasteboardPastesLiteralParagraphsIntoNativeEditor() throws {
        let text = "Hello!\n\n1. One\n2. Two"
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("previous clipboard", forType: .string)
        let loan = try XCTUnwrap(PasteClipboardLoan(text, pasteboard: board))
        let editor = NSTextView(frame: .zero)
        editor.isRichText = false
        XCTAssertTrue(editor.readSelection(from: board, type: .string))
        XCTAssertEqual(editor.string, text)
        XCTAssertEqual(loan.finish(confirmed: true), .restored)
        XCTAssertEqual(board.string(forType: .string), "previous clipboard")
    }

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
