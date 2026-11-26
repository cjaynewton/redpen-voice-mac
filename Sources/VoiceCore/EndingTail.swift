import Foundation

/// Decides what to do with the audio left at the end of a Whisper session.
public struct EndingTail {
    public enum Action: String {
        case skip, whisper, keep
    }

    private static let fillerLimit = 3 * Chunker.rate / 2
    // Treat anything near these low, absolute floors as possible speech. Earlier audio can be much louder.
    private static let silencePeak = 0.003
    private static let silenceRMS = 0.0015
    private static let fillers: Set<String> = ["yeah", "yes", "yep", "okay", "ok", "mm", "mm-hmm", "uh-huh"]
    private static let fillerEdges = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)
    private let hasCheckedCut: Bool
    private let sampleCount: Int
    private let peak: Double
    private let loudestFrameRMS: Double
    public let hasSpeech: Bool
    public private(set) var action: Action
    private var fastWords = 0
    private var filler = false

    public init(_ audio: [Float], from cut: Int) {
        hasCheckedCut = cut > 0
        sampleCount = audio.count - cut
        let levels = Self.levels(in: audio[cut...])
        peak = levels.peak
        loudestFrameRMS = levels.rms
        hasSpeech = levels.unclear || peak >= Self.silencePeak || loudestFrameRMS >= Self.silenceRMS
        // A session with no checked cut still uses its ordinary whole-dictation path.
        action = hasCheckedCut && !hasSpeech ? .skip : .whisper
    }

    public mutating func keepFast(_ text: String) -> Bool {
        fastWords = text.split(whereSeparator: \.isWhitespace).filter { word in
            word.contains { $0.isLetter || $0.isNumber }
        }.count
        let bare = text.lowercased().trimmingCharacters(in: Self.fillerEdges)
            .replacingOccurrences(of: #"[\p{Pd}−]"#, with: "-", options: .regularExpression)
        filler = fastWords == 1 && Self.fillers.contains(bare)
        // The reported false words were on 0.534–1.071 s of leftover audio.
        guard !hasCheckedCut || !filler || sampleCount > Self.fillerLimit else { return false }
        keep()
        return true
    }

    public mutating func keep() { action = .keep }

    public var logLine: String {
        let seconds = String(format: "%.3f", Double(sampleCount) / Double(Chunker.rate))
        let level = String(format: "peak=%.6f rms=%.6f", peak, loudestFrameRMS)
        return "ending tail check: speech=\(hasSpeech ? 1 : 0) tail_s=\(seconds) \(level) fast_words=\(fastWords) filler=\(filler ? 1 : 0) action=\(action.rawValue)"
    }

    private static func levels(in tail: ArraySlice<Float>) -> (peak: Double, rms: Double, unclear: Bool) {
        var peak = 0.0, loudestPower = 0.0
        var unclear = false
        for start in stride(from: tail.startIndex, to: tail.endIndex, by: Chunker.frame) {
            let end = min(start + Chunker.frame, tail.endIndex)
            var power = 0.0
            for sample in tail[start..<end] {
                guard sample.isFinite else { unclear = true; continue }
                let amplitude = abs(Double(sample))
                peak = max(peak, amplitude)
                power += amplitude * amplitude
            }
            // The last frame can be shorter than 30 ms. Its peak can matter even if its RMS is low.
            loudestPower = max(loudestPower, power / Double(end - start))
        }
        return (peak, loudestPower.squareRoot(), unclear)
    }
}
