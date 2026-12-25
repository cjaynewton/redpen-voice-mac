import AVFoundation
import CoreML
import FluidAudio
import WhisperKit
import XCTest
import VoiceCore
@testable import RedpenVoice

/// Optional replay over local benchmark WAVs and pre-downloaded models. Output is numerical only.
final class SmoothSpeedReplayTests: XCTestCase {
    @MainActor
    func testOfflineEndingCounts() async throws {
        guard let folder = ProcessInfo.processInfo.environment["REDPEN_SPEED_REPLAY"] else {
            throw XCTSkip("Requires local benchmark audio and model directories")
        }
        let root = URL(fileURLWithPath: folder, isDirectory: true)
        let whisperFolder = root.appendingPathComponent("whisper", isDirectory: true)
        guard FileManager.default.fileExists(atPath: whisperFolder.appendingPathComponent("tokenizer.json").path) else {
            XCTFail("Offline Whisper tokenizer is missing")
            return
        }
        let compute = ModelComputeOptions(audioEncoderCompute: .cpuAndGPU, textDecoderCompute: .cpuAndGPU)
        let whisper = try await WhisperKit(WhisperKitConfig(model: Transcriber.whisperModel, modelFolder: whisperFolder.path,
            tokenizerFolder: whisperFolder, computeOptions: compute, verbose: false, logLevel: .none, prewarm: false,
            load: true, download: false))
        let parakeet = AsrManager(config: .default)
        let parakeetCompute = MLModelConfiguration()
        parakeetCompute.computeUnits = .cpuAndGPU
        try await parakeet.loadModels(AsrModels.loadLocal(from: root.appendingPathComponent("parakeet"), version: .v2,
                                                        configuration: parakeetCompute))
        let longFiles = try lines(root.appendingPathComponent("long.txt"))
        let softFiles = try lines(root.appendingPathComponent("soft.txt"))
        XCTAssertGreaterThanOrEqual(longFiles.count, 3)
        XCTAssertEqual(softFiles.count, 6)

        var differentEndings = 0, differentWords = 0
        for (index, path) in longFiles.enumerated() {
            let audio = try AudioProcessor.loadAudioAsFloatArray(fromPath: path)
            let head = Array(audio.prefix(25 * Chunker.rate + 8_000))
            let chunker = Chunker(minSeconds: 20)
            let cut = try XCTUnwrap(chunker.cut(head, from: 0), "Replay has no checked cut")
            let end = min(audio.count, cut + 7 * Chunker.rate)
            XCTAssertGreaterThan(FastFinish.speechSeconds(Array(audio.prefix(end))), 20)
            XCTAssertGreaterThan(end, head.count)
            let remainder = Array(audio[head.count..<end])
            let baseline = try await longReplay(whisper, parakeet: nil, head: head, remaining: remainder, chunker: chunker)
            let fast = try await longReplay(whisper, parakeet: parakeet, head: head, remaining: remainder, chunker: chunker)
            XCTAssertEqual(baseline.route, 0)
            XCTAssertEqual(fast.route, 1)
            XCTAssertTrue(baseline.head == fast.head, "Checked prefix differs")
            let changed = Corrections.wordsChanged(baseline.tail, fast.tail)
            differentEndings += baseline.tail == fast.tail ? 0 : 1
            differentWords += changed
            print("S2 clip=\(index + 1) baseline_words=\(words(baseline.text)) fast_words=\(words(fast.text)) baseline_tail_words=\(words(baseline.tail)) fast_tail_words=\(words(fast.tail)) ending_diff=\(baseline.tail == fast.tail ? 0 : 1) word_diff=\(changed)")
        }
        print("S2 clips=\(longFiles.count) ending_diffs=\(differentEndings) word_diffs=\(differentWords)")

        let releaseLeads = [100, 300]
        let baselineMs = 500
        var matchingCounts = 0
        for (index, line) in softFiles.enumerated() {
            let fields = line.split(separator: "\t", maxSplits: 1)
            let lastSpeechFrame = try XCTUnwrap(fields.first.flatMap { Int($0) })
            let path = String(try XCTUnwrap(fields.dropFirst().first))
            let audio = try AudioProcessor.loadAudioAsFloatArray(fromPath: path)
            XCTAssertGreaterThan(lastSpeechFrame, Chunker.rate)
            XCTAssertLessThanOrEqual(lastSpeechFrame, audio.count)
            for lead in releaseLeads {
                let release = lastSpeechFrame - lead * Chunker.rate / 1_000
                let padding = (baselineMs - lead) * Chunker.rate / 1_000
                let clip = Array(audio.prefix(lastSpeechFrame)) + [Float](repeating: 0, count: padding)
                for noisy in [false, true] {
                    let captured = noisy ? withRoomNoise(clip) : clip
                    let baseline = try await Transcriber.whisperText(whisper, captured)
                    let adaptive = try await releaseReplay(whisper, captured, release: release)
                    let baselineWords = words(baseline), adaptiveWords = words(adaptive.text)
                    let sameCount = baselineWords == adaptiveWords
                    matchingCounts += sameCount ? 1 : 0
                    print("S3 clip=\(index + 1) noise=\(noisy ? 1 : 0) lead_ms=\(lead)"
                          + " baseline_words=\(baselineWords) adaptive_words=\(adaptiveWords)"
                          + " baseline_ms=\(baselineMs) adaptive_ms=\(adaptive.ms)")
                    XCTAssertGreaterThan(baselineWords, 0)
                    XCTAssertTrue(sameCount, "Word count changed on clip \(index + 1), noise \(noisy ? 1 : 0), lead \(lead) ms")
                }
            }
        }
        print("S3 comparisons=\(softFiles.count * releaseLeads.count * 2) matching_counts=\(matchingCounts)")
    }

    private func lines(_ url: URL) throws -> [String] {
        try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
    }

    private func words(_ text: String) -> Int { text.split(whereSeparator: \.isWhitespace).count }

    @MainActor
    private func longReplay(_ whisper: WhisperKit, parakeet: AsrManager?, head: [Float], remaining: [Float],
                            chunker: Chunker) async throws -> (head: [String], tail: String, text: String, route: Int) {
        let session = Transcriber.Session(whisper: whisper)
        defer { session.cancel() }
        session.fastFinisher = parakeet
        session.mediaSettled()
        let prefixChecked = expectation(description: "Whisper committed the prefix")
        session.onPiece = { _ in prefixChecked.fulfill() }
        try push(head[...], to: session)
        session.stream(chunker)
        await fulfillment(of: [prefixChecked], timeout: 20)
        let checked = session.written
        XCTAssertEqual(checked.count, 1)
        try push(remaining[...], to: session)
        let text = try await session.finish()
        let log = try String(contentsOf: Log.url, encoding: .utf8)
        let finish = try XCTUnwrap(log.split(whereSeparator: \.isNewline).last { $0.contains("ending finish: engine=") })
        let route = try XCTUnwrap(finish.components(separatedBy: "engine=").last?.split(separator: " ").first.flatMap { Int($0) })
        return (checked, session.lastTail, text, route)
    }

    private func releaseReplay(_ whisper: WhisperKit, _ audio: [Float], release: Int) async throws -> (text: String, ms: Int) {
        let session = Transcriber.Session(whisper: whisper)
        defer { session.cancel() }
        session.mediaSettled()
        try push(audio[..<release], to: session)
        let recording = Task {
            let clock = ContinuousClock(), start = clock.now
            for index in stride(from: release, to: audio.count, by: 800) {
                try await clock.sleep(until: start + .milliseconds((index - release) / 16 + 50))
                try self.push(audio[index..<min(index + 800, audio.count)], to: session)
            }
        }
        let started = ProcessInfo.processInfo.systemUptime
        await session.waitForReleaseTail()
        let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1_000)
        recording.cancel()
        _ = try? await recording.value
        let text = try await session.finish()
        return (text, ms)
    }

    private func push(_ audio: ArraySlice<Float>, to session: Transcriber.Session) throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let frames = AVAudioFrameCount(audio.count)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        audio.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: audio.count) }
        session.push(buffer)
    }

    private func withRoomNoise(_ audio: [Float]) -> [Float] {
        // Deterministic low-level fan hum and broadband floor, mixed with the recorded speech.
        var state: UInt32 = 1963
        return audio.enumerated().map { index, sample in
            state = 1_664_525 &* state &+ 1_013_904_223
            let noise = Float(Double(state) / Double(UInt32.max) * 2 - 1)
            return sample + 0.0025 * noise + 0.002 * sin(Float(index) * (2 * .pi * 120 / 16_000))
        }
    }
}
