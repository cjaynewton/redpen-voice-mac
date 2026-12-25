import Foundation

/// Whisper writes something even when nobody spoke: a sound label ("*Loud sound*", "[Music]") or one of the
/// phrases it learned from video endings ("Thank you."). Neither should be typed into your message.
public enum Silence {
    /// Phrases Whisper is known to invent from silence and noise. Dropped only when the audio was quiet, so a real
    /// "Thank you." said out loud still goes through.
    static let invented: Set<String> = [
        "thank", "thank you", "thank you so much", "thanks", "thanks for watching", "thank you for watching",
        "thank you very much", "bye", "you", "so", "okay", "oh", "subtitles by the amara.org community",
    ]

    /// Loudest sample below this means no one spoke near the mic. Talking at a normal distance peaks around 0.3 to 0.6.
    public static let quietPeak: Float = 0.08

    public static func clean(_ text: String, peak: Float) -> String {
        // Only documented noise descriptions are removable. Bracketed speech and numbers are meaningful.
        let modifier = #"(?:soft|loud|faint|distant|background|upbeat|quiet)"#
        let action = #"(?:laugh(?:s|ter|ing)?|cough(?:s|ing)?|sigh(?:s|ing)?|clap(?:s|ping)?|click(?:s|ing)?|beep(?:s|ing)?|ring(?:s|ing)?|breath(?:s|ing)?)"#
        let sound = #"(?:music(?: playing)?|applause|silence|inaudible|blank_audio|sound[s]?|noise[s]?|typing|keyboard(?: click(?:s|ing)?| typing)?|clear(?:s|ing)? throat|"# + action + ")"
        let label = "(?:" + modifier + #"\s+)*"# + sound
        let pattern = #"(?i)(?:\*\s*"# + label + #"\s*\*|\[\s*"# + label + #"\s*\]|\(\s*"# + label + #"\s*\))"#
        var out = speakerDashes(text).replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        out = out.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        if out.allSatisfy({ $0.isPunctuation || $0.isWhitespace }) { return "" }
        let bare = out.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        if peak < quietPeak, invented.contains(bare) { return "" }
        return out
    }

    /// Whisper learned from subtitles, where a dash marks a new speaker, so it now and then starts the text or a
    /// sentence with "- ". In a chat box that reads as a bullet nobody asked for (D-2840: 35 of 2,043 dictations
    /// from Nov 23 to Dec 11 started with one). Only a dash standing alone at the very start, or right after a
    /// sentence's end mark, goes. Hyphens inside words and dashes between words stay.
    public static func speakerDashes(_ text: String) -> String {
        let dash = #"[-\x{2013}\x{2014}]+"#
        var out = text.replacingOccurrences(of: #"^\s*"# + dash + #"\s+(?=\S)"#, with: "", options: .regularExpression)
        out = out.replacingOccurrences(of: #"([.!?\x{2026}])\s+"# + dash + #"\s+(?=\S)"#, with: "$1 ", options: .regularExpression)
        return out
    }
}
