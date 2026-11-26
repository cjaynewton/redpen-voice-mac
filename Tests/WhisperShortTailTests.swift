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
        var windowClipTimes: [Float] = []
        var replies: ([Float], DecodingOptions) -> String = { _, _ in "Done." }

        override func transcribe(
            audioArray: [Float], decodeOptions: DecodingOptions? = nil,
            callback: TranscriptionCallback? = nil, segmentCallback: SegmentDiscoveryCallback? = nil
        ) async throws -> [TranscriptionResult] {
            let options = decodeOptions ?? DecodingOptions()
            inputs.append(audioArray)
            windowClipTimes.append(options.windowClipTime)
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

    func testDigitalSilenceAndLoneImpulseNeverDecode() async throws {
        let whisper = try await stub()
        whisper.replies = { _, _ in "Thank you." }
        var clip = [Float](repeating: 0, count: 9_600)
        let silence = try await Transcriber.whisperText(whisper, clip)
        XCTAssertEqual(silence, "")
        for index in [0, 4_800, 9_599] {
            clip[index] = 0.089
            let text = try await Transcriber.whisperText(whisper, clip)
            XCTAssertEqual(text, "", "impulse at sample \(index)")
            clip[index] = 0
        }
        let oneSample = try await Transcriber.whisperText(whisper, [0.089])
        XCTAssertEqual(oneSample, "")
        XCTAssertTrue(whisper.inputs.isEmpty)
    }

    func testQuietSpeechStillReachesPaddedWhisper() async throws {
        let whisper = try await stub()
        whisper.replies = { _, _ in "Yeah." }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tools/fixtures/ending-yeah.s16le")
        let bytes = try Data(contentsOf: fixture)
        let waveform = stride(from: 0, to: bytes.count, by: 2).map { index in
            Float(Int16(bitPattern: UInt16(bytes[index]) | (UInt16(bytes[index + 1]) << 8)))
        }
        let peak = try XCTUnwrap(waveform.map { abs($0) }.max())
        for level: Float in [0.0002, 0.0029, 0.003, 0.006, 0.035] {
            let audio = waveform.map { $0 * (level / peak) }
            let result = try await Transcriber.whisperText(whisper, audio)
            XCTAssertEqual(result, "Yeah.", "input peak: \(level)")
            let sent = try XCTUnwrap(whisper.inputs.last)
            XCTAssertEqual(sent.count, 20_000)
            XCTAssertTrue(sent.prefix(audio.count).elementsEqual(audio))
            XCTAssertTrue(sent.dropFirst(audio.count).allSatisfy { $0 == 0 })
        }
    }

    func testShortFillerRecheckUsesOriginalAudioAndZeroEndClip() async throws {
        let whisper = try await stub()
        whisper.replies = { _, _ in "Yes." }
        let short = [Float](repeating: 0.2, count: 9_600)
        let heard = try await Transcriber.whisperText(whisper, short, recheckingFiller: true)
        XCTAssertEqual(heard, "Yes.")
        XCTAssertEqual(whisper.windowClipTimes, [0])
        XCTAssertEqual(whisper.inputs.map(\.count), [short.count])
        XCTAssertTrue(whisper.inputs.first == short)
    }

    func testBareThankIsRemovedOnlyAtQuietPeak() {
        XCTAssertEqual(Silence.clean("Thank.", peak: 0.079), "")
        XCTAssertEqual(Silence.clean("Thank.", peak: 0.08), "Thank.")
        XCTAssertEqual(Silence.clean("Thank.", peak: 0.3), "Thank.")
        XCTAssertEqual(Silence.clean("Thank them for the notes.", peak: 0.006), "Thank them for the notes.")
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
