import XCTest
import VoiceCore
@testable import RedpenVoice

final class SmoothSpeedTests: XCTestCase {
    func testSecondEnterMidInsertKeepsWordsAndNewestPressOwnsBar() {
        var owner = DictationDelivery()
        owner.begin(); owner.confirm()
        let finishing = owner.current
        var enter = EnterSend()
        enter.arm(now: 10)
        XCTAssertEqual(enter.keyDown(code: 36, flags: 0, own: false, repeated: false, now: 10), .hold(id: 1))
        XCTAssertEqual(enter.keyUp(code: 36, own: false), .swallow)
        let edit = EditBoundary()
        XCTAssertTrue(edit.begin())
        XCTAssertEqual(enter.keyDown(code: 36, flags: 0, own: false, repeated: false, now: 10.2), .sendNow(id: 1))
        var sent = false
        edit.sendWhenSafe { sent = enter.release(id: 1) == 36 }
        XCTAssertFalse(sent)
        edit.end()
        XCTAssertTrue(sent)
        XCTAssertNil(enter.release(id: 1))
        XCTAssertTrue(WordsLand.settlesEarlyEnter(ownsBar: owner.current == finishing, enterSent: sent, cancelled: false))
        XCTAssertEqual(WordsLand.decide(focus: .text, sendSeen: sent, typed: "first draft", sameBox: true,
                                       boxText: "", checked: "checked result"), .hold)
        owner.begin(); owner.confirm()
        XCTAssertFalse(WordsLand.settlesEarlyEnter(ownsBar: owner.current == finishing, enterSent: sent, cancelled: false))
        XCTAssertFalse(WordsLand.settlesEarlyEnter(ownsBar: true, enterSent: sent, cancelled: true))
        XCTAssertFalse(WordsLand.settlesEarlyEnter(ownsBar: true, enterSent: false, cancelled: false))
    }

    func testQuarterSecondIncludesPartialFrameAndNeedsPriorSpeech() {
        let speech = [Float](repeating: 0.16, count: 16_000)
        let quiet = [Float](repeating: 0.002, count: 4_000)
        let release = EndingTail.ReleaseQuiet(reference: speech)
        XCTAssertTrue(release.isQuiet(speech + quiet))
        XCTAssertFalse(EndingTail.ReleaseQuiet(reference: quiet + quiet).isQuiet(quiet + quiet + quiet))
        XCTAssertFalse(release.isQuiet(speech + quiet + [Float](repeating: 0.04, count: 90)))
        XCTAssertFalse(release.isQuiet(speech + quiet + [.nan]))

        let trailing = [Float](repeating: 0.01, count: Chunker.rate / 2)
        let loudThenSoft = [Float](repeating: 0.02, count: 36 * Chunker.rate)
            + [Float](repeating: 0.2, count: 2 * Chunker.rate)
            + trailing.prefix(Chunker.rate / 5)
        XCTAssertFalse(EndingTail.ReleaseQuiet(reference: loudThenSoft)
            .isQuiet(loudThenSoft + trailing.dropFirst(Chunker.rate / 5).prefix(Chunker.rate / 10)),
            "The loud section must not hide the trailing signal")

        let oldSpeech = speech + [Float](repeating: 0, count: 9 * Chunker.rate)
        XCTAssertTrue(EndingTail.ReleaseQuiet(reference: oldSpeech).isQuiet(oldSpeech + quiet),
                      "A long quiet pause still has prior speech")
    }

    func testFastFinishAllowsShortTalksAndShortUncheckedEndings() {
        XCTAssertTrue(FastFinish.usesFast(enabled: true, available: true,
                                          uncheckedSamples: 12 * Chunker.rate, speechSeconds: 12))
        XCTAssertTrue(FastFinish.usesFast(enabled: true, available: true,
                                          uncheckedSamples: 20 * Chunker.rate, speechSeconds: 20))
        XCTAssertFalse(FastFinish.usesFast(enabled: true, available: true,
                                           uncheckedSamples: 201 * Chunker.rate / 10, speechSeconds: 20.1))
        XCTAssertTrue(FastFinish.usesFast(enabled: true, available: true,
                                          uncheckedSamples: 8 * Chunker.rate, speechSeconds: 24))
        XCTAssertFalse(FastFinish.usesFast(enabled: true, available: true,
                                           uncheckedSamples: 9 * Chunker.rate, speechSeconds: 24))
    }

    func testNoFreshReleaseAudioUsesTheFullTail() async {
        let session = Transcriber.Session()
        defer { session.cancel() }
        let clock = ContinuousClock(), started = clock.now
        await session.waitForReleaseTail()
        XCTAssertGreaterThanOrEqual(started.duration(to: clock.now), .milliseconds(500))
    }

    @MainActor
    func testBackToBackKeyCanBeginWithOrderedSavesPending() async {
        let queue = EndingBookkeeping()
        var keys = TalkKeyState()
        XCTAssertEqual(keys.event(key: 63, down: true, at: 1), .begin)
        XCTAssertEqual(keys.event(key: 63, down: false, at: 2), .end)
        let firstStarted = expectation(description: "first save has started")
        let firstCanFinish = AsyncStream<Void>.makeStream()
        var saved: [Int] = []
        let first = queue.enqueue {
            firstStarted.fulfill()
            for await _ in firstCanFinish.stream {}
            saved.append(1)
        } onFinished: {}
        await fulfillment(of: [firstStarted], timeout: 2)
        XCTAssertTrue(queue.pending)
        XCTAssertEqual(keys.event(key: 63, down: true, canBegin: true, at: 2.6), .begin)
        XCTAssertEqual(keys.event(key: 63, down: false, at: 3.2), .end)
        let second = queue.enqueue { saved.append(2) } onFinished: {}
        XCTAssertTrue(saved.isEmpty)
        firstCanFinish.continuation.finish()
        await first.value
        await second.value
        XCTAssertEqual(saved, [1, 2])
        XCTAssertFalse(queue.pending)
    }

    @MainActor
    func testQuitDuringAnEndingWaitsForTheSavedResultExactlyOnce() async {
        let queue = EndingBookkeeping()
        var quit = DictationQuit.idle
        var replies = 0
        var saved = false
        XCTAssertEqual(quit.request(unfinished: true), .finishFirst)
        let ready = DispatchTime.now() + .milliseconds(40)
        let task = queue.enqueue(after: ready) {
            XCTAssertGreaterThanOrEqual(DispatchTime.now(), ready)
            saved = true
        } onFinished: {
            if quit.workChanged(unfinished: queue.pending) { replies += 1 }
        }
        XCTAssertFalse(quit.workChanged(unfinished: queue.pending))
        XCTAssertFalse(saved)
        XCTAssertEqual(replies, 0)
        await task.value
        XCTAssertTrue(saved)
        XCTAssertEqual(replies, 1)
        XCTAssertFalse(quit.workChanged(unfinished: false))
    }

    func testQueuedHistoryAndCountsRespectTheirSeparateClearChoices() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let history = History(url: dir.appendingPathComponent("history.jsonl"))
        let stats = StatsStore(url: dir.appendingPathComponent("stats.json"))
        let entry = Entry(raw: "synthetic fixture", seconds: 1, app: "Test", inserted: true)
        Dictations.record(entry, keep: "none", history: history, stats: stats, engine: "whisper")
        XCTAssertTrue(history.all().isEmpty)
        XCTAssertEqual(stats.days.first?.dictations, 1)
        XCTAssertTrue(stats.reset())
        Dictations.record(entry, keep: "all", history: history, stats: stats, engine: "whisper", countStats: false)
        XCTAssertEqual(history.all().count, 1)
        XCTAssertTrue(stats.days.isEmpty)
    }
}
