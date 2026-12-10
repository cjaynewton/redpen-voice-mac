import Foundation
import XCTest
import VoiceCore
@testable import RedpenVoice

final class ClickPasteFocusLockTests: XCTestCase {
    private func source(_ file: String = "main") throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Sources/RedpenVoice/\(file).swift"), encoding: .utf8)
    }

    private func section(_ source: String, from start: String, to end: String) throws -> Substring {
        let begin = try XCTUnwrap(source.range(of: start))
        let stop = try XCTUnwrap(source.range(of: end, range: begin.upperBound..<source.endIndex))
        return source[begin.lowerBound..<stop.lowerBound]
    }

    func testWaitingPromptHasOneShowAndAnExpiryIndependentOfTheWords() throws {
        let app = try source()
        let arm = try section(app, from: "private func holdForClick(", to: "private func checkWaiting(")
        let check = try section(app, from: "private func checkWaiting(", to: "private func stopWaiting(")
        let prompt = try section(app, from: "private func askWhereWordsGo(", to: "private func answerWaiting(")
        XCTAssertEqual(arm.components(separatedBy: "askWhereWordsGo()").count, 2)
        XCTAssertFalse(check.contains("askWhereWordsGo()"))
        XCTAssertTrue(prompt.contains("DictationEnding.waitPromptSeconds"))
        XCTAssertFalse(prompt.contains("stopWaiting()"))
        XCTAssertTrue(try source("HUD").contains("bar: waiting prompt hidden, words stay armed for click"))
        XCTAssertTrue(arm.contains("DictationEnding.waitSeconds"))
    }

    @MainActor func testWaitingPromptExpiresWithoutAnswering() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "voice-wait-test-\(UUID().uuidString)"))
        let hud = HUD(defaults: defaults, observesEvents: false)
        let hid = expectation(description: "the waiting prompt returned to rest")
        var answer: Bool?
        hud.onRested = { hid.fulfill() }
        hud.ask(DictationEnding.waitQuestion, yes: "Copy", no: "Throw away", for: 0.025) { answer = $0 }
        XCTAssertTrue(hud.isAsking)
        await fulfillment(of: [hid], timeout: 1)
        XCTAssertFalse(hud.isAsking)
        XCTAssertNil(answer)
    }

    func testClickAndPasteLastUseTheSameWait() throws {
        let app = try source()
        let watches = try section(app, from: "clickWatch = NSEvent", to: "private func watchSetupMic(")
        let paste = try section(app, from: "private func pasteLastNow(", to: "static func canRetypeEnding(")
        let check = try section(app, from: "private func checkWaiting(", to: "private func stopWaiting(")
        XCTAssertTrue(watches.contains("scheduleWaitingClickCheck"))
        XCTAssertTrue(paste.contains("holdForClick(e.text"))
        XCTAssertTrue(paste.contains("requireFreshClick: true"))
        XCTAssertLessThan(try XCTUnwrap(check.range(of: "landOverEarlyWords")).lowerBound,
                          try XCTUnwrap(check.range(of: "Insert.paste")).lowerBound)
        XCTAssertTrue(check.contains("long || preferPaste ||"))
        XCTAssertTrue(app.contains("else if !longPaste.posted {"))
    }

    func testWaitCancellationKeepsWordsAndNeverConsumesAnExternalEscape() throws {
        let app = try source()
        let escape = try section(app, from: "private func escapePressed(", to: "private func removeDrafts(")
        let cancel = try section(app, from: "private func cancelWaiting(", to: "private func askWhereWordsGo(")
        let stop = try section(app, from: "private func stopWaiting(", to: "private func cancelWaiting(")
        let keys = try section(source("HoldKey"), from: "func start()", to: "func restart()")
        let hud = try source("HUD")
        XCTAssertTrue(escape.contains("hud.escapeOverWaitingPrompt()"))
        XCTAssertTrue(hud.contains("panel.frame.contains(NSEvent.mouseLocation) else { return false }"))
        XCTAssertTrue(escape.contains("waitingEscapePresses.press(at: time, repeated: repeated) { cancelWaiting() }"))
        XCTAssertTrue(hud.contains("if self.isAsking { self.onWaitingEscape() }"))
        XCTAssertTrue(app.contains("hud.onWaitingEscape = { [weak self] in self?.cancelWaiting() }"))
        XCTAssertTrue(app.contains("if waitingText != nil { stopWaiting(); Log.note(\"insert: new press"))
        XCTAssertTrue(cancel.contains("stopWaiting()"))
        XCTAssertTrue(stop.contains("waitingWords = nil"))
        XCTAssertFalse(stop.contains("history"))
        XCTAssertTrue(keys.contains("handler: keys"))  // NSEvent global monitoring cannot intercept the external key.
    }

    func testUnreadableAXAcceptanceIsNeverAProvenRefusal() throws {
        let insert = try source("Insert")
        let unreadable = try section(insert, from: "guard let before, range != nil", to: "var sentEdit:")
        XCTAssertTrue(unreadable.contains("typedSome || acceptedAX"))
        XCTAssertTrue(unreadable.contains("finishLeftNothing = !finishUncertain"))
    }

    func testAllLiveEditsRequireTheCapturedStartBox() throws {
        let app = try source()
        let draft = try section(app, from: "private func typeDraft(", to: "private func check(")
        let piece = try section(app, from: "private func piece(", to: "private func screenWords(")
        let replace = try section(app, from: "private func replace(", to: "private var finishingDrafting")
        let resume = try section(app, from: "private func resumeAfterClick(", to: "private func draft(")
        XCTAssertTrue(draft.contains("d.box = (start.pid, start.element)"))
        XCTAssertFalse(draft.contains("Insert.focusedElement()"))
        XCTAssertTrue(draft.contains("while: { await self.liveDraftQuiet("))
        XCTAssertTrue(piece.contains("guard let b = startBox"))
        XCTAssertTrue(piece.contains("self.livePieceAtStart(live, b)"))
        XCTAssertTrue(replace.contains("await self.liveDraftQuiet("))
        XCTAssertTrue(resume.contains("!d.leftStartBox"))
        XCTAssertTrue(resume.contains("draftAtStart(d)"))
        let guardWhileTyping = try section(app, from: "private func liveDraftQuiet(", to: "private func draftSafe(")
        XCTAssertEqual(guardWhileTyping.components(separatedBy: "draftAtStart(d)").count, 3)
        let focus = try section(app, from: "private func isFocusedOnStartBox(", to: "private func isAt(")
        for proof in ["frontmostApplication", "kAXFocusedWindowAttribute", "CFEqual(element, start.element)",
                      "DictationEnding.sameConversation"] {
            XCTAssertTrue(focus.contains(proof), proof)
        }
    }

    func testActivationNotificationLocksDraftsAndPiecesByPID() throws {
        let app = try source()
        XCTAssertTrue(app.contains("NSWorkspace.didActivateApplicationNotification"))
        let activate = try section(app, from: "private func liveAppActivated(", to: "private func watchSetupMic(")
        XCTAssertTrue(activate.contains("pid != start.pid"))
        XCTAssertTrue(activate.contains("lockDraftFocus"))
        XCTAssertTrue(activate.contains("lockPieceFocus"))
    }

    func testFreshClickHelperAndWaitingWiring() throws {
        let app = try source()
        let check = try section(app, from: "private func checkWaiting(", to: "private func stopWaiting(")
        XCTAssertTrue(check.contains("DictationEnding.freshClick("))
        XCTAssertTrue(check.contains("clickedSince: click != nil"))
        XCTAssertEqual(DictationEnding.waitClickSeconds, 3)
        XCTAssertEqual(DictationEnding.freshClick(12, armedAt: 10, now: 12.5, keyDownAgo: 5.0), 12)
        XCTAssertNil(DictationEnding.freshClick(12, armedAt: 10, now: 42.0, keyDownAgo: 35.0))
        XCTAssertNil(DictationEnding.freshClick(12, armedAt: 10, now: 12.6, keyDownAgo: 0.2))
        XCTAssertEqual(DictationEnding.freshClick(12, armedAt: 10, now: 12.2, keyDownAgo: 0.3), 12)
        XCTAssertNil(DictationEnding.freshClick(9.9, armedAt: 10, now: 10.2, keyDownAgo: 5.0))
        XCTAssertEqual(DictationEnding.freshClick(12, armedAt: 10, now: 15.0, keyDownAgo: 5.0), 12)
        XCTAssertNil(DictationEnding.freshClick(12, armedAt: 10, now: 15.01, keyDownAgo: 5.01))
        XCTAssertEqual(DictationEnding.freshClick(20, armedAt: 10, now: 20.2, keyDownAgo: 7.8), 20)
    }

    func testEveryWaitCallRequiresFreshClick() throws {
        let app = try source()
        let lines = app.components(separatedBy: .newlines)
        var calls = 0
        for (i, line) in lines.enumerated() where line.contains("holdForClick(") && !line.contains("private func holdForClick(") {
            calls += 1
            let window = lines[i..<min(lines.count, i + 3)].joined(separator: " ")
            XCTAssertFalse(window.contains("requireFreshClick: false"), "holdForClick call at line \(i + 1) passed false")
            XCTAssertFalse(window.contains("focus.kind"), "holdForClick call at line \(i + 1) depended on focus.kind")
            XCTAssertTrue(window.contains("requireFreshClick: true"), "holdForClick call at line \(i + 1) must require a fresh click")
        }
        XCTAssertGreaterThanOrEqual(calls, 5)
    }
}
