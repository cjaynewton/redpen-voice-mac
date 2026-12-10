import Foundation
import XCTest
@testable import VoiceCore
@testable import RedpenVoice

// These wiring checks exercise the delivery edges we cannot drive without taking control
// of a real user's keyboard, application windows or microphone. Pure rules have behavioral tests.
final class BugHuntTests: XCTestCase {
    private static let testLog = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private static var previousLog: String?

    override class func setUp() {
        super.setUp()
        previousLog = ProcessInfo.processInfo.environment["REDPEN_VOICE_TEST_LOG"]
        setenv("REDPEN_VOICE_TEST_LOG", testLog.path, 1)
    }

    override class func tearDown() {
        try? FileManager.default.removeItem(at: testLog)
        if let previousLog { setenv("REDPEN_VOICE_TEST_LOG", previousLog, 1) }
        else { unsetenv("REDPEN_VOICE_TEST_LOG") }
        super.tearDown()
    }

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
        let quit = try source("main", from: "private var hasUnfinishedDictation:", until: "private func replyIfQuitDone(")
        for owner in ["pendingStart != nil", "session != nil", "writing > 0"] { XCTAssertTrue(quit.contains(owner), owner) }
        let end = try source("main", from: "self.writing -= 1", until: "if !retryTap")
        XCTAssertTrue(end.contains("self.replyIfQuitDone()"))
        for (start, stop) in [("private func cancel(reason:", "let pending ="), ("private func discard()", "if let capture")] {
            let cancel = try source("main", from: start, until: stop)
            XCTAssertTrue(cancel.contains("defer { replyIfQuitDone() }"))
        }
    }

    func testMeetingStopsOnlyOnceTerminationIsCommitted() throws {
        let deciding = try source("main", from: "func applicationShouldTerminate(", until: "private var updateWatch")
        let committed = try source("main", from: "func applicationWillTerminate(", until: "private var writing")
        for sideEffect in ["liveWords.stop()", "m.stop()", "meeting = nil"] {
            XCTAssertFalse(deciding.contains(sideEffect), "A cancelled quit must preserve an active meeting")
            XCTAssertTrue(committed.contains(sideEffect), "A completed quit must close the recording")
        }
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

extension BugHuntTests {
    func testMicLevelIsReadAndClearedUnderRecorderLock() throws {
        let callback = try source("Recorder", from: "func captureOutput(", until: "func begin(")
        XCTAssertFalse(callback.contains("if let level { level("))
        let stop = try source("Recorder", from: "func end()", until: "func ")
        XCTAssertFalse(stop.contains("lock.unlock()\n        level = nil"))
    }

    func testHeldReturnSwallowsHardwareRepeatsAfterRelease() {
        var key = EnterSend()
        key.arm(now: 1)
        XCTAssertEqual(key.keyDown(code: 36, flags: 0, own: false, repeated: false, now: 1), .hold(id: 1))
        XCTAssertEqual(key.release(id: 1), 36)
        XCTAssertEqual(key.keyDown(code: 36, flags: 0, own: false, repeated: true, now: 2), .swallow)
        XCTAssertEqual(key.keyUp(code: 36, own: false), .swallow)
    }

    func testTypingNeverSplitsSurrogates() throws {
        let type = try source("Insert", from: "static func type(_ text:", until: "return await still()")
        XCTAssertFalse(type.contains("Array(text.utf16).chunks"))
        for emoji in ["😀", "👩🏽‍💻", "👨‍👩‍👧‍👦"] {
            let text = String(repeating: "a", count: 19) + emoji + "z"
            let chunks = Insert.typingChunks(text)
            XCTAssertTrue(chunks.allSatisfy { !$0.isEmpty && $0.count <= 20 })
            XCTAssertEqual(chunks.map { String(decoding: $0, as: UTF16.self) }.joined(), text)
        }
    }

    func testQuotedSentenceKeepsNextCapital() {
        XCTAssertEqual(Fit.text("Then go.", before: "She said “Yes.” ", after: nil, keep: []), "Then go.")
        XCTAssertEqual(Fit.text("Then go.", before: "She said “yes” ", after: nil, keep: []), "then go.")
    }

    func testLongClickPasteAndMeetingWriteFailureAreCounted() {
        let r = WordsLanded.read([
            "insert: cursor not in a text box (AXGroup), waiting for a click",
            "dictation 130s, 5 words, into test, inserted false",
            "insert: long talk pasted after a click into AXTextArea, true",
            "meeting: recording stopped saving, 3",
        ].map { "2026-11-20T11:22:33Z " + $0 }.joined(separator: "\n"))
        XCTAssertEqual(r.dictations.first?.outcome, .landed)
        XCTAssertTrue(r.events.contains { $0.name == "meeting: audio write failed" })
    }

    func testBarSummaryRefreshesOnlyItsOwnPage() throws {
        let action = try source("main", from: "private func betterSummary(", until: "private func notesWriter(")
        XCTAssertTrue(action.contains("afterCall.reload(file)"))
    }

    func testLoggingSerializesAppendAndRotation() throws {
        let log = try source("Log", from: "static func note(", until: "if written")
        XCTAssertTrue(log.contains("lock.lock()"))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        DispatchQueue.concurrentPerform(iterations: 250) { Log.append("event-\($0)", to: file) }
        let rows = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(rows.count, 250)
        XCTAssertEqual(Set(rows.compactMap { $0.split(separator: " ").last.map(String.init) }),
                       Set((0..<250).map { "event-\($0)" }))
    }

    func testResumedMeetingReadsSavedSpeechForOffer() async throws {
        let saved = try source("MeetingNotes", from: "if let saved = manifest.notesFile, fm.fileExists", until: "let total = max(1")
        XCTAssertTrue(saved.contains("Meeting.said"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let work = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        let file = root.appendingPathComponent("saved.md")
        let original = "# Meeting\n\n## Summary\n\n" + Meeting.summaryLabel + "\n\n## Transcript\n\n[00:01] Me: Example.\n[00:04] Others: Answer."
        try Data(original.utf8).write(to: file)
        var manifest = MeetingManifest(started: Date())
        manifest.notesFile = file.path
        try MeetingNotes.save(manifest, in: work)
        var config = Config()
        config.meetingsFolder = root.path
        config.keepMeetingAudio = false
        let result = try await MeetingNotes.write(work, engine: Transcriber(), config: config, names: Names(text: ""),
                                                  writer: { XCTFail("Saved summary requested a writer"); return .apple },
                                                  progress: { _, _ in })
        XCTAssertEqual(result.meLines, 1)
        XCTAssertEqual(result.othersLines, 1)
        XCTAssertNotEqual(result.summary, "skipped")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), original)
    }

    func testRetryChecksClaudeAvailability() throws {
        let retry = try source("main", from: "private func writeNotesAgain(", until: "private func getBetterNotes(")
        XCTAssertTrue(retry.contains("BetterSummary.path(\"claude\")"))
    }

    func testTemporaryMediaCleanupOnFailure() throws {
        let file = try source("main", from: "let audio = try await FileAudio.readable", until: "NSWorkspace.shared.open(out)")
        XCTAssertTrue(file.contains("defer"))
        let export = try source("FileAudio", from: "let out =", until: "return out")
        XCTAssertTrue(export.contains("removeItem"))
    }
}

extension BugHuntTests {
    func testWriterTimeoutKeepsSlotUntilWorkerExits() {
        let entered = DispatchSemaphore(value: 0), unblock = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        defer { unblock.signal() }
        let first = LocalNotes.run(.gemma, limit: 0.1) {
            entered.signal()
            _ = unblock.wait(timeout: .now() + 3)
            finished.signal()
            throw CancellationError()
        }
        XCTAssertFalse(first.ok)
        XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
        let next = LocalNotes.run(.gemma, limit: 1) {
            XCTFail("A retry started while the timed-out worker still owned the model")
            throw CancellationError()
        }
        XCTAssertTrue(next.text.contains("already"))
        unblock.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 1), .success)
        let deadline = Date().addingTimeInterval(1)
        var admitted = false
        repeat {
            let retry = LocalNotes.run(.gemma, limit: 1) {
                .init(text: "done", promptTokens: 0, tokens: 0, loadSeconds: 0,
                      writeSeconds: 0, promptSeconds: 0, answerSeconds: 0)
            }
            admitted = retry.ok
            if !admitted { Thread.sleep(forTimeInterval: 0.005) }
        } while !admitted && Date() < deadline
        XCTAssertTrue(admitted, "The completed worker must release its slot for the next summary")
    }
}
