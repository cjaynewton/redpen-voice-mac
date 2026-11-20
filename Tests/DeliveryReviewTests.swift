import Foundation
import XCTest
@testable import VoiceCore

final class DeliveryReviewTests: XCTestCase {
    /// This is the complete on-disk shape read by the installed 0.12.2 build.
    private struct InstalledEntry: Codable {
        var date: Date
        var raw: String
        var cleaned: String?
        var seconds: Double
        var app: String
        var inserted: Bool
    }

    func testInstalledHistoryReaderKeepsEveryEntryOnRollback() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let history = History(url: url)
        let outcomes: [Bool?] = [true, nil, false]
        for (index, outcome) in outcomes.enumerated() {
            history.append(Entry(raw: "synthetic \(index)", seconds: 1, app: "test", inserted: outcome))
        }
        XCTAssertEqual(history.all().map(\.inserted), outcomes)
        let decoder = JSONDecoder()
        let lines = try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline)
        let installed = try lines.map { try decoder.decode(InstalledEntry.self, from: Data($0.utf8)) }
        XCTAssertEqual(installed.map(\.raw), ["synthetic 0", "synthetic 1", "synthetic 2"])
        XCTAssertEqual(installed.map(\.inserted), [true, false, false])

        let old = try JSONEncoder().encode(installed[0])
        XCTAssertEqual(try decoder.decode(Entry.self, from: old).inserted, true)
        // An intermediate build omitted the boolean when delivery was uncertain.
        var intermediate = try XCTUnwrap(JSONSerialization.jsonObject(with: old) as? [String: Any])
        intermediate.removeValue(forKey: "inserted")
        let recovered = try decoder.decode(Entry.self, from: JSONSerialization.data(withJSONObject: intermediate))
        XCTAssertNil(recovered.inserted)
        XCTAssertNoThrow(try decoder.decode(InstalledEntry.self, from: JSONEncoder().encode(recovered)))
    }

    func testPasteShortcutOfferedOnlyForProvenMissingWholeDictation() {
        for whole in [false, true] {
            for copied in [false, true] {
                let uncertain = WordsLand.recoveryNote(leftNothing: false, whole: whole, copiedRemainder: copied)
                XCTAssertEqual(uncertain, WordsLand.checkNote)
                XCTAssertFalse(uncertain.contains("⌘V"))
                XCTAssertFalse(uncertain.contains("⌃⌥V"))
            }
        }
        XCTAssertTrue(WordsLand.recoveryNote(leftNothing: true, whole: true).contains("⌃⌥V"))
        XCTAssertTrue(WordsLand.recoveryNote(leftNothing: true, whole: false, copiedRemainder: true).contains("⌘V"))
        XCTAssertTrue(WordsLand.recoveryNote(leftNothing: true, whole: false).contains("History"))
    }

    func testWhisperSoundLabelsAndBracketedWords() {
        let labels = ["(coughs)", "(laughs)", "[BLANK_AUDIO]", "[Music playing]", "(keyboard clicking)",
                      "(typing)", "[clears throat]", "(soft music)", "*Loud sound*", "[background noise]"]
        for label in labels {
            XCTAssertEqual(Silence.clean("One \(label) two", peak: 0.5), "One two", label)
        }
        for said in ["(416)", "[see note]", "(page two)", "(music lessons)", "[typing class]", "*beep test*"] {
            XCTAssertEqual(Silence.clean("One \(said) two", peak: 0.5), "One \(said) two", said)
        }
    }
}
