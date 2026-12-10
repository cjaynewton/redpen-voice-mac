import Foundation
import XCTest
import VoiceCore
@testable import RedpenVoice

final class FormattedEndingTests: XCTestCase {
    func testMultilineEndingCannotBeRetyped() {
        for separator in ["\n", "\n\n", "\r\n", "\u{2028}", "\u{2029}"] {
            XCTAssertFalse(AppDelegate.canRetypeEnding("1. Open the folder.\(separator)2. Check the label."))
        }
        XCTAssertTrue(AppDelegate.canRetypeEnding("Open the folder. Check the label."))
    }

    func testLiveEndingHoldsFormattedResultBeforeDraftSwapOrSend() throws {
        let ending = try source(from: "private func end(at", until: "// MARK: Menu")
        XCTAssertTrue(ending.contains("let holdFormattedEnding = (draftHandled || typedLive > 0) && !Self.canRetypeEnding(text)"))
        XCTAssertTrue(ending.contains("if let d = myDrafting, draftHandled, !holdFormattedEnding, !newer {"))
        XCTAssertTrue(ending.contains("if typedLive > 0, !holdFormattedEnding {"))
        XCTAssertTrue(ending.contains("var kept = holdFormattedEnding || heldAfterUncheckedSend"))
        XCTAssertTrue(ending.contains("if (draftHandled && !whole) || kept {}"))
        XCTAssertTrue(ending.contains("finishEnter(gen: gen, wordsIn: inserted && deliveryVerified"))
    }

    func testRiskSwapRejectsFormattedInputBeforeSpacesAreJoinedOrDraftIsUndone() throws {
        let formatted = "Open the folder.\n\nCheck five labels."
        let mark = try XCTUnwrap(RiskyWords.find(final: formatted, other: "Open the folder. Check two labels.", names: []).first)
        XCTAssertEqual(mark.swapped, "Open the folder. Check two labels.")
        XCTAssertFalse(AppDelegate.canRetypeEnding(formatted))

        let marks = try source(from: "private func pointOutWords(", until: "private func swapRisky(")
        let gate = try XCTUnwrap(marks.range(of: "guard Self.canRetypeEnding(text)"))
        let flatten = try XCTUnwrap(marks.range(of: "RiskyWords.find("))
        XCTAssertLessThan(gate.lowerBound, flatten.lowerBound)

        let swap = try source(from: "private func swapRisky(", until: "private func updateSwapKey(")
        let guardBeforeUndo = try XCTUnwrap(swap.range(of: "Self.canRetypeEnding(r.typed), Self.canRetypeEnding(r.swapped)"))
        let undo = try XCTUnwrap(swap.range(of: "Insert.undoLast()"))
        XCTAssertLessThan(guardBeforeUndo.lowerBound, undo.lowerBound)
    }

    private func source(from start: String, until end: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/RedpenVoice/main.swift"), encoding: .utf8)
        let begin = try XCTUnwrap(source.range(of: start))
        let stop = try XCTUnwrap(source.range(of: end, range: begin.upperBound..<source.endIndex))
        return String(source[begin.lowerBound..<stop.lowerBound])
    }
}
