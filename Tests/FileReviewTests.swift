import Foundation
import XCTest
@testable import RedpenVoice
@testable import VoiceCore

final class FileReviewTests: XCTestCase {
    func testUnsupportedExclusiveRenamePreservesCompetingTranscripts() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let preferred = folder.appendingPathComponent("Call.txt")
        try Data("original".utf8).write(to: preferred)

        DispatchQueue.concurrentPerform(iterations: 8) { index in
            do {
                let url = try MeetingFiles.saveNewTranscript("import \(index)", preferred: preferred) { _, _ in ENOTSUP }
                XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "import \(index)")
            } catch {
                XCTFail("Concurrent import failed with \(error)")
            }
        }
        XCTAssertEqual(try String(contentsOf: preferred, encoding: .utf8), "original")
        let saved = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(saved.count, 9)
        XCTAssertEqual(Set(try saved.map { try String(contentsOf: $0, encoding: .utf8) }),
                       Set(["original"] + (0..<8).map { "import \($0)" }))
    }

    func testOddTrackTranscribesAndExportsAllCompleteSamples() async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let track = folder.appendingPathComponent("synthetic.pcm")
        let out = folder.appendingPathComponent("synthetic.m4a")
        let count = 4096
        var bytes = Data(repeating: 0, count: count * 2)
        bytes[bytes.count - 2] = 32  // Below the threshold for starting the speech engine.
        bytes.append(255)
        try bytes.write(to: track)
        var seconds = 0.0
        let result = try await MeetingNotes.transcribe(track, offset: 0, engine: Transcriber(), config: Config()) {
            seconds += $0
        }
        XCTAssertEqual(result.peak, Float(32) / 32768)
        XCTAssertEqual(seconds, Double(count) / Double(MeetingManifest.rate))
        try MeetingNotes.exportAudio(track, to: out)
        XCTAssertGreaterThan(try Data(contentsOf: out).count, 0)
        XCTAssertEqual(try Data(contentsOf: track), bytes)

        try Data([255]).write(to: track)
        XCTAssertThrowsError(try MeetingNotes.exportAudio(track, to: out))
        XCTAssertEqual(try Data(contentsOf: track), Data([255]))
    }
}
