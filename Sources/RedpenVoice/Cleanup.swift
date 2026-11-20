import Foundation
import FoundationModels
import NaturalLanguage
import VoiceCore

/// The optional rewrite uses Apple's on-device model for tidying and rules for formatting.
enum Cleanup {
    static var isAvailable: Bool {
        if case .available = SystemLanguageModel.default.availability { return true }
        return false
    }

    static let instructions = """
    You tidy dictated speech into written text. Remove filler words (um, uh, like, you know), false starts, and \
    words repeated by accident. Keep the speaker's own words, order and meaning; do not improve style, do not add \
    anything, do not summarize, do not answer questions in the text. Add sentence punctuation and capitals. \
    Keep spoken counting and self-correction phrases intact for a later formatting step. \
    Reply with the tidied text only, without list formatting or paragraph breaks.
    """

    static func run(_ raw: String) async -> String? {
        if let shaped = await tidiedShape(raw) { return await paragraphs(shaped) }
        guard let shaped = rulesFallback(raw) else { return nil }
        return await paragraphs(shaped)
    }

    // A rejected model response is discarded in full. Start from the original dictation.
    static func rulesFallback(_ raw: String) -> String? {
        let shaped = TextShape.apply(Fillers.strip(raw))
        guard Meaning.formatChanged(raw, shaped) == nil else {
            Log.note("cleanup: rules fallback rejected")
            return nil
        }
        Log.note("cleanup: rules fallback")
        return shaped
    }

    private static func tidiedShape(_ raw: String) async -> String? {
        let wordCount = raw.split(whereSeparator: \.isWhitespace).count
        guard wordCount >= 3 else { Log.note("cleanup: too short"); return nil }
        guard isAvailable else { Log.note("cleanup: model unavailable"); return nil }
        let session = LanguageModelSession(instructions: instructions)
        guard let out = try? await session.respond(to: raw, options: GenerationOptions(temperature: 0)).content else {
            Log.note("cleanup: model refused")
            return nil
        }
        let tidy = out.trimmingCharacters(in: .whitespacesAndNewlines)
        let tidyCount = tidy.split(whereSeparator: \.isWhitespace).count
        // Half the words gone or half again added means it rewrote, not tidied.
        guard Double(tidyCount) >= Double(wordCount) * 0.5, Double(tidyCount) <= Double(wordCount) * 1.3 else {
            Log.note("cleanup: rejected word count")
            return nil
        }
        // Validate before shaping as well so a rule cannot hide model-added words.
        guard !Meaning.containsListPrefix(tidy) else { Log.note("cleanup: rejected model list"); return nil }
        let prose = tidy.split(whereSeparator: \.isNewline).joined(separator: " ")
        if let reason = Meaning.formatChanged(raw, prose) {
            Log.note("cleanup: rejected tidy (\(reason))")
            return nil
        }
        let shaped = TextShape.apply(prose)
        if let reason = Meaning.formatChanged(raw, shaped) {
            Log.note("cleanup: rejected shape (\(reason))")
            return nil
        }
        return shaped
    }

    @Generable
    fileprivate struct ParagraphPlan {
        @Guide(description: "Ascending sentence numbers after which to place a blank line. Empty if no break is needed.")
        var breakAfter: [Int]
    }

    static func paragraphs(_ prose: String) async -> String {
        guard prose.split(whereSeparator: \.isWhitespace).count > 120,
              !prose.contains(where: \.isNewline), !Meaning.containsListPrefix(prose), isAvailable else { return prose }
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = prose
        let sentences = tokenizer.tokens(for: prose.startIndex..<prose.endIndex)
        guard sentences.count > 1 else { return prose }
        let prompt = sentences.enumerated().map { index, sentence in
            "\(index + 1). \(prose[sentence].trimmingCharacters(in: .whitespaces))"
        }.joined(separator: "\n")
        let session = LanguageModelSession(instructions: """
            Each numbered line is a sentence from one block of prose. Choose which sentences should be followed \
            by a blank line at a change of subject. Group related sentences, including a claim with its explanation. \
            For a few minutes of speech, aim for a few substantial paragraphs. Avoid one-sentence blocks \
            unless they clearly stand alone. Return only sentence numbers, in ascending order. \
            Leave out the final sentence number. Use an empty list if the prose should remain one paragraph.
            """)
        guard let plan = try? await session.respond(to: prompt, generating: ParagraphPlan.self,
                                                    options: GenerationOptions(temperature: 0)).content else {
            Log.note("cleanup: paragraph-rejected")
            return prose
        }

        var proposal = ""
        var start = prose.startIndex
        for number in plan.breakAfter {
            guard (1..<sentences.count).contains(number),
                  let last = prose[sentences[number - 1]].lastIndex(where: { !$0.isWhitespace }) else {
                Log.note("cleanup: paragraph-rejected")
                return prose
            }
            let end = prose.index(after: last)
            let next = sentences[number].lowerBound
            guard start < end, end < next, prose[end..<next].allSatisfy(\.isWhitespace) else {
                Log.note("cleanup: paragraph-rejected")
                return prose
            }
            proposal += prose[start..<end] + "\n\n"
            start = next
        }
        proposal += prose[start...]
        guard Meaning.acceptsParagraphBreaks(prose, proposal) else {
            Log.note("cleanup: paragraph-rejected")
            return prose
        }
        return proposal
    }
}
