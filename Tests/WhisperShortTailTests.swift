import AVFoundation
import FluidAudio
import WhisperKit
import XCTest
@testable import RedpenVoice
import VoiceCore

final class WhisperShortTailTests: XCTestCase {
    // The stub mirrors WhisperKit's window cutoff and lets every call inspect exactly what Voice supplied.
    private final class WhisperStub: WhisperKit {
        var inputs: [[Float]] = []
        var replies: ([Float], DecodingOptions) -> String = { _, _ in "Done." }

        override func transcribe(
            audioArray: [Float], decodeOptions: DecodingOptions? = nil,
            callback: TranscriptionCallback? = nil, segmentCallback: SegmentDiscoveryCallback? = nil
        ) async throws -> [TranscriptionResult] {
            let options = decodeOptions ?? DecodingOptions()
            inputs.append(audioArray)
            let cutoff = Int(options.windowClipTime * Float(Chunker.rate))
            let text = audioArray.count > cutoff ? replies(audioArray, options) : ""
            return [TranscriptionResult(text: text, segments: [], language: "en", timings: .init())]
        }
    }

    private func stub() async throws -> WhisperStub {
        try await WhisperStub(WhisperKitConfig(verbose: false, load: false, download: false))
    }

    func testLongTalkKeepsSixTenthsSecondTail() async throws {
        try await checkLongTalk(tailCount: 9_600)
    }

    func testLongTalkKeepsNinetyFiveHundredthsSecondTail() async throws {
        try await checkLongTalk(tailCount: 15_200)
    }

    private func checkLongTalk(tailCount: Int) async throws {
        let whisper = try await stub()
        let session = Transcriber.Session(whisper: whisper)
        defer { session.cancel() }
        session.fastFinisher = AsrManager()
        session.mediaSettled()
        let chunker = Chunker(minSeconds: 21, maxSeconds: 21.03)
        let head = [Float](repeating: 0.3, count: 21 * Chunker.rate + 480)
        let cut = try XCTUnwrap(chunker.cut(head, from: 0))
        let tail = [Float](repeating: 0.2, count: tailCount - (head.count - cut))
        XCTAssertGreaterThan(FastFinish.speechSeconds(head + tail), FastFinish.limit)
        whisper.replies = { audio, _ in audio.count == cut ? "First piece." : "Last words." }

        let checked = expectation(description: "Whisper wrote the first piece")
        session.onPiece = { _ in checked.fulfill() }
        try push(head, to: session)
        session.stream(chunker)
        await fulfillment(of: [checked], timeout: 5)

        try push(tail, to: session)
        let text = try await session.finish()
        XCTAssertEqual(text, "First piece. Last words.", "tail samples: \(tailCount)")
        XCTAssertEqual(whisper.inputs.count, 2)
        let sentTail = try XCTUnwrap(whisper.inputs.last)
        XCTAssertEqual(sentTail.count, 20_000)
        XCTAssertTrue(Array(sentTail.prefix(tailCount)) == Array(head[cut...]) + tail)
        XCTAssertTrue(sentTail.dropFirst(tailCount).allSatisfy { $0 == 0 })
    }

    func testSpeechFreeShortTailStillUsesSilenceCleanup() async throws {
        let whisper = try await stub()
        whisper.replies = { _, _ in "Thank you." }
        let noise = [Float](repeating: 0.001, count: 9_600)
        let text = try await Transcriber.whisperText(whisper, noise)
        XCTAssertEqual(text, "")
        // Without a decode this would also be empty, but the cleanup path would never have run.
        XCTAssertEqual(whisper.inputs.map(\.count), [20_000])
    }

    func testThresholdLeavesLongerAudioUntouched() async throws {
        let whisper = try await stub()
        let at = [Float](repeating: 0.2, count: Chunker.rate)
        let over = at + [0.3]
        let atText = try await Transcriber.whisperText(whisper, at)
        let overText = try await Transcriber.whisperText(whisper, over)
        XCTAssertEqual(atText, "Done.")
        XCTAssertEqual(overText, "Done.")
        XCTAssertEqual(whisper.inputs.map(\.count), [20_000, Chunker.rate + 1])
        XCTAssertTrue(whisper.inputs.last == over)
    }

    func testNoSpeechRetryUsesTheSamePaddedAudio() async throws {
        let whisper = try await stub()
        whisper.replies = { _, options in options.noSpeechThreshold == nil ? "Last words." : "" }
        let text = try await Transcriber.whisperText(whisper, [Float](repeating: 0.2, count: 9_600))
        XCTAssertEqual(text, "Last words.")
        XCTAssertEqual(whisper.inputs.map(\.count), [20_000, 20_000])
        XCTAssertTrue(whisper.inputs.first == whisper.inputs.last)
    }

    private func push(_ audio: [Float], to session: Transcriber.Session) throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(Chunker.rate),
                                                channels: 1, interleaved: false))
        let count = AVAudioFrameCount(audio.count)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count))
        buffer.frameLength = count
        audio.withUnsafeBufferPointer { samples in
            buffer.floatChannelData![0].update(from: samples.baseAddress!, count: samples.count)
        }
        session.push(buffer)
    }
}
