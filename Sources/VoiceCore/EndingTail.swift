import Foundation

/// Decides what to do with the audio left at the end of a Whisper session.
public struct EndingTail {
    public enum Action: String {
        case skip, whisper, keep
    }

    private static let fillerLimit = 3 * Chunker.rate / 2
    private static let fillers: Set<String> = ["yeah", "yes", "yep", "okay", "ok", "mm", "mm-hmm", "uh-huh"]
    private static let fillerEdges = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)
    private let sampleCount: Int
    public let hasSpeech: Bool
    public private(set) var action: Action
    private var fastWords = 0
    private var filler = false

    public init(_ audio: [Float], from cut: Int) {
        sampleCount = audio.count - cut
        hasSpeech = Self.speech(in: audio, from: cut)
        // A session with no checked cut still uses its ordinary whole-dictation path.
        action = cut > 0 && !hasSpeech ? .skip : .whisper
    }

    public mutating func keepFast(_ text: String) -> Bool {
        fastWords = text.split(whereSeparator: \.isWhitespace).filter { word in
            word.contains { $0.isLetter || $0.isNumber }
        }.count
        let bare = text.lowercased().trimmingCharacters(in: Self.fillerEdges)
            .replacingOccurrences(of: #"[\p{Pd}−]"#, with: "-", options: .regularExpression)
        filler = fastWords == 1 && Self.fillers.contains(bare)
        // The reported false words were on 0.534–1.071 s of leftover audio.
        guard !filler || sampleCount > Self.fillerLimit else { return false }
        action = .keep
        return true
    }

    public mutating func reuseChecked() { action = .keep }

    public var logLine: String {
        let seconds = String(format: "%.3f", Double(sampleCount) / Double(Chunker.rate))
        return "ending tail check: speech=\(hasSpeech ? 1 : 0) tail_s=\(seconds) fast_words=\(fastWords) filler=\(filler ? 1 : 0) action=\(action.rawValue)"
    }

    private static func speech(in audio: [Float], from cut: Int) -> Bool {
        if audio.count >= Chunker.frame, Chunker.hasSpeech(audio, from: cut, reference: 0) { return true }
        // Chunker ignores an incomplete final frame. Hear it against the same reference at release.
        let remainder = (audio.count - cut) % Chunker.frame
        guard remainder > 0 else { return false }
        let levels = Chunker.levels(audio, from: 0)
        let quiet: Float = levels.isEmpty ? 0.003 : Chunker.quietLevel(levels)
        let power = audio.suffix(remainder).reduce(Float(0)) { $0 + $1 * $1 }
        return (power / Float(remainder)).squareRoot() > quiet
    }
}
