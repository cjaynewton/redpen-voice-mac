import Foundation
import XCTest
@testable import VoiceCore
@testable import RedpenVoice

// These wiring checks exercise the delivery edges we cannot drive without taking control
// of a real user's keyboard, application windows or microphone. Pure rules have behavioral tests.
final class BugHuntTests: XCTestCase {
    private func source(_ name: String, from start: String, until end: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appendingPathComponent("Sources/RedpenVoice").appendingPathComponent(name + ".swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        let begin = try XCTUnwrap(text.range(of: start))
        let stop = try XCTUnwrap(text.range(of: end, range: begin.upperBound..<text.endIndex))
        return String(text[begin.lowerBound..<stop.lowerBound])
    }

    func testFailedShortEndingDropsEnter() throws {
        let finish = try source("main", from: "private func finishEnter(", until: "private func enterDropped(")
        XCTAssertFalse(finish.contains("if w.long, !wordsIn"))
        var enter = EnterSend()
        enter.arm(now: 1)
        XCTAssertEqual(enter.keyDown(code: 36, flags: 0, own: false, repeated: false, now: 1), .hold(id: 1))
        XCTAssertTrue(enter.dropAtDeadline(id: 1, now: 6.1))
        XCTAssertNil(enter.release(id: 1))
    }

    func testUndoRequiresOriginalLocation() throws {
        let undo = try source("Insert", from: "static func undoLast(", until: "static func backspace(")
        XCTAssertFalse(undo.contains("guard !typedSince else"))
        XCTAssertTrue(undo.contains("l.element"))
        XCTAssertTrue(undo.contains("l.context"))
    }

    func testSummaryUsesOfferedFile() throws {
        let handler = try source("main", from: "private func betterSummary(", until: "private func notesWriter(")
        XCTAssertFalse(handler.contains("= lastNotes"))
        XCTAssertTrue(handler.contains("file: URL"))
    }

    func testUnitsAndNamesSurviveFillerRemoval() {
        XCTAssertEqual(Fillers.strip("Um, I went to the ER with Dr. Er for a 5 mm cut."), "I went to the ER with Dr. Er for a 5 mm cut.")
    }

    func testWritingHoldGetsFeedbackAndCanRetry() {
        var key = TalkKeyState()
        let action = key.event(key: 63, down: true, canBegin: false, at: 1)
        XCTAssertNil(action)
        XCTAssertEqual(key.confirmHold(hardwareDown: true, at: 2), .blocked)
        XCTAssertFalse(key.active)
        _ = key.event(key: 63, down: false, at: 5)
        XCTAssertEqual(key.event(key: 63, down: true, at: 5.1), .begin)
    }

    func testQuitWaitsForWriting() throws {
        let quit = try source("main", from: "func applicationShouldTerminate(", until: "private var quitting")
        XCTAssertTrue(quit.contains("writing > 0"))
        let end = try source("main", from: "self.writing -= 1", until: "if !retryTap")
        XCTAssertTrue(end.contains("self.writing == 0"))
    }

    func testTrackReadErrorsPropagate() throws {
        let read = try source("MeetingNotes", from: "static func transcribe(", until: "static func exportAudio(")
        XCTAssertFalse(read.contains("try? FileHandle"))
        XCTAssertFalse(read.contains("try? h.seekToEnd()"))
        XCTAssertFalse(read.contains("guard !chunk.isEmpty else { break }"))
    }

    func testMissingTrackThrowsAndEmptyTrackIsSilence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let track = root.appendingPathComponent("synthetic.pcm")
        let engine = Transcriber(), config = Config()
        do {
            _ = try await MeetingNotes.transcribe(track, offset: 0, engine: engine, config: config) { _ in }
            XCTFail("Missing audio was counted as silence")
        } catch {}
        try Data().write(to: track)
        let silent = try await MeetingNotes.transcribe(track, offset: 0, engine: engine, config: config) { _ in }
        XCTAssertTrue(silent.lines.isEmpty)
        try Data([1]).write(to: track)
        do {
            _ = try await MeetingNotes.transcribe(track, offset: 0, engine: engine, config: config) { _ in }
            XCTFail("Truncated audio was counted as silence")
        } catch {}
    }

    func testFileImportCannotReplaceExistingText() throws {
        let save = try source("main", from: "private func transcribeAFile(", until: "private func showLast(")
        XCTAssertFalse(save.contains("text.write(to: out, atomically: true"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("call transcript.txt")
        try Data("my edits".utf8).write(to: old)
        let next = try MeetingFiles.saveNewTranscript("new", preferred: old)
        XCTAssertNotEqual(old, next)
        XCTAssertEqual(try String(contentsOf: old, encoding: .utf8), "my edits")
        XCTAssertEqual(try String(contentsOf: next, encoding: .utf8), "new")
    }
}

extension BugHuntTests {
    func testUncertainDeliveryDoesNotInviteAPaste() {
        XCTAssertFalse(WordsLand.checkNote.contains("⌃⌥V"))
        let uncertain = Entry(raw: "test", seconds: 1, app: "test", inserted: nil)
        XCTAssertNil(try JSONDecoder().decode(Entry.self, from: JSONEncoder().encode(uncertain)).inserted)
        for value in [true, false] {
            let legacy = Entry(raw: "test", seconds: 1, app: "test", inserted: value)
            XCTAssertEqual(try JSONDecoder().decode(Entry.self, from: JSONEncoder().encode(legacy)).inserted, value)
        }
        let report = WordsLanded.read("2026-11-20T11:22:33Z dictation 1s, 1 words, into test, inserted uncertain")
        XCTAssertEqual(report.dictations.first?.why, "delivery unconfirmed")
    }

    func testClosingSettingsStopsPickingAKey() throws {
        let settings = try source("SettingsWindow", from: "final class SettingsWindow", until: "struct SettingsView")
        XCTAssertTrue(settings.contains("windowWillClose"))
        XCTAssertTrue(settings.contains("model.stopListening()"))
    }

    func testFileTimeoutUsesEngineRecoveryAndFailsTheImport() throws {
        let file = try source("Transcriber", from: "func transcribeFile(", until: "if config.engine == \"whisper\"")
        XCTAssertFalse(file.contains("let s = Session(live:"))
        XCTAssertTrue(file.contains("s.endingLost"))
    }

    func testSoundLabelsLeaveBracketedSpeechAndPhoneNumbers() {
        let said = "Call (416) 555-0199 [see note] *today*."
        XCTAssertEqual(Silence.clean("[Music] " + said, peak: 0.5), said)
    }

    func testMicTestCannotDisplacePendingActiveOrFinishingSpeech() throws {
        let start = try source("main", from: "private func toggleTestRecording(", until: "let stamp =")
        for owner in ["pendingStart", "session", "writing"] { XCTAssertTrue(start.contains(owner), owner) }
    }

    func testRewriteRoutesWhisperDraftsToTheBar() throws {
        let route = try source("main", from: "onBar = config.whileTalking", until: "s.onDraft =")
        XCTAssertTrue(route.contains("rewrite"))
    }

    func testOnlyCurrentEngineLoadCanPublishReadyOrFailed() throws {
        for (start, end) in [("func prepare(_ config", "private func prepareParakeet"),
                             ("private func prepareParakeet", "private func prepareLive"),
                             ("private func prepareWhisper", "static var computeOptions")] {
            let load = try source("Transcriber", from: start, until: end)
            XCTAssertTrue(load.contains("generation == mine"), start)
        }
    }
}
