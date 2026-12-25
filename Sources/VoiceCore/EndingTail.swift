import Foundation

/// Decides what to do with the audio left at the end of a Whisper session.
public struct EndingTail {
    public enum Action: String {
        case skip, whisper, keep
    }

    public enum Recheck: String {
        case none, confirmed, dropped, error
    }

    private static let fillerLimit = 3 * Chunker.rate / 2
    // Even very quiet words can decode. Only treat effectively digital silence as skippable.
    private static let silencePeak: Float = 0.0001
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
    private var recheck: Recheck = .none
    private var paddedSamples = 0

    public init(_ audio: [Float], from cut: Int) {
        hasCheckedCut = cut > 0
        sampleCount = audio.count - cut
        let levels = Self.levels(in: audio[cut...])
        peak = levels.peak
        loudestFrameRMS = levels.rms
        hasSpeech = levels.unclear || peak >= Double(Self.silencePeak)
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

    public mutating func recordRecheck(_ outcome: Recheck) {
        recheck = outcome
        if outcome == .confirmed || outcome == .error { keep() }
    }

    public mutating func recordPadding(_ samples: Int) { paddedSamples = samples }

    /// Set the release's quiet threshold from the whole recording, then check the last quarter second at each poll.
    public struct ReleaseQuiet {
        private let threshold: Double
        private let firstSpeechEnd: Int?

        public init(reference: [Float]) {
            let levels = Chunker.levels(reference, from: 0)
            let quiet = levels.isEmpty ? Float.infinity : Chunker.quietLevel(levels)
            threshold = Double(quiet)
            firstSpeechEnd = levels.firstIndex { $0 > quiet }.map { ($0 + 1) * Chunker.frame }
        }

        public func isQuiet(_ audio: [Float]) -> Bool {
            let tailSamples = Chunker.rate / 4
            guard audio.count > Chunker.rate / 2,
                  let firstSpeechEnd, firstSpeechEnd <= audio.count - tailSamples else { return false }
            let tail = EndingTail.levels(in: audio.suffix(tailSamples))
            return !tail.unclear && tail.rms <= threshold
        }
    }

    public var logLine: String {
        let seconds = String(format: "%.3f", Double(sampleCount) / Double(Chunker.rate))
        let level = String(format: "peak=%.6f rms=%.6f", peak, loudestFrameRMS)
        let recheckSeconds = recheck == .none ? "0.000" : seconds
        let padSeconds = String(format: "%.3f", Double(paddedSamples) / Double(Chunker.rate))
        return "ending tail check: speech=\(hasSpeech ? 1 : 0) tail_s=\(seconds) \(level) fast_words=\(fastWords) filler=\(filler ? 1 : 0) action=\(action.rawValue) recheck=\(recheck.rawValue) recheck_s=\(recheckSeconds) pad_s=\(padSeconds)"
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
