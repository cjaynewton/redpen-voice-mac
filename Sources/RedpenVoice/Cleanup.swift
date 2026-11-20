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

    static func paragraphs(_ prose: String) async -> String {
        let wordCount = prose.split(whereSeparator: \.isWhitespace).count
        guard wordCount > 120,
              !prose.contains(where: \.isNewline), !Meaning.containsListPrefix(prose), isAvailable else { return prose }
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = prose
        let sentences = tokenizer.tokens(for: prose.startIndex..<prose.endIndex)
        guard sentences.count > 1 else { return prose }
        let choices = paragraphChoices(in: prose, sentences: sentences, wordCount: wordCount)
        guard !choices.isEmpty else { return prose }
        let labels = ["A", "B"]
        let properties = choices.enumerated().map { index, region in
            let purpose: String
            if index == 0 { purpose = "Where does the speaker finish the introduction and start developing the point?" }
            else if index == choices.count - 1 { purpose = "Where does the speaker start wrapping up, asking a closing question or giving a next step?" }
            else { purpose = "Where does the speaker turn to the next major aspect of the discussion?" }
            let options = zip(labels, region).map { label, sentence in "\(label) = start at S\(sentence + 1)" }
            return DynamicGenerationSchema.Property(name: "transition\(index + 1)", description: ([purpose] + options).joined(separator: " "),
                schema: .init(type: String.self, guides: [.anyOf(Array(labels.prefix(region.count)) + ["none"])]))
        }
        let root = DynamicGenerationSchema(name: "TopicChanges", properties: properties)
        let prompt = sentences.enumerated().map { index, sentence in
            "[S\(index + 1)] \(prose[sentence].trimmingCharacters(in: .whitespaces))"
        }.joined(separator: "\n")
        let session = LanguageModelSession(instructions: """
            Read this spoken passage and choose where its main paragraphs start. Each response field covers \
            one part of the passage. Select the option for the sentence where the speaker turns to a new point. Keep \
            a question with its answer and an example with its explanation. Choose none when there is no turn.
            """)
        let selected: [Int]
        do {
            let schema = try GenerationSchema(root: root, dependencies: [])
            let plan = try await session.respond(to: prompt, schema: schema, options: GenerationOptions(temperature: 0)).content
            selected = try choices.enumerated().compactMap { index, region in
                let label = try plan.value(String.self, forProperty: "transition\(index + 1)")
                return zip(labels, region).first { $0.0 == label }?.1
            }
        } catch {
            Log.note("cleanup: paragraph-rejected")
            return prose
        }

        var proposal = ""
        var start = prose.startIndex
        for number in selected {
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

    private static func paragraphChoices(in prose: String, sentences: [Range<String.Index>], wordCount: Int) -> [[Int]] {
        // Give the model a bounded choice in each part of the passage. An unconstrained
        // array of sentence numbers sometimes just enumerates the whole dictation.
        let sectionCount = min(sentences.count, wordCount < 240 ? 3 : 4 + (wordCount - 240) / 240)
        let regionCount = sectionCount - 1
        var regions = Array(repeating: [Int](), count: regionCount)
        var offsets = [Int]()
        var previousLength = 0
        var earlierLength = 0
        var wordsSeen = 0
        for (index, range) in sentences.enumerated() {
            offsets.append(wordsSeen)
            let length = prose[range].split(whereSeparator: \.isWhitespace).count
            // Keep consecutive speech fragments with the thought they qualify.
            let continuesSentence = prose[range].trimmingCharacters(in: .whitespaces).lowercased()
                .hasPrefix("because ")
            if max(previousLength, length) >= 10, previousLength + earlierLength >= 10, !continuesSentence,
               min(wordsSeen, wordCount - wordsSeen) >= min(40, wordCount / 8) {
                let region = min(regionCount - 1, wordsSeen * regionCount / wordCount)
                regions[region].append(index)
            }
            wordsSeen += length
            earlierLength = previousLength
            previousLength = length
        }
        // Present the strongest alternatives together. An introduction and a closing can
        // be short; the middle of a spoken explanation usually needs more space.
        return regions.enumerated().compactMap { index, region -> [Int]? in
            guard !region.isEmpty else { return nil }
            let center: Double
            if index == regionCount - 1, regionCount > 1 {
                // Reserve a short closing thought.
                center = 1 - 0.5 / Double(sectionCount)
            } else {
                center = Double(index + 1) / Double(sectionCount)
            }
            let ranked = region.sorted { abs(Double(offsets[$0]) / Double(wordCount) - center)
                                 < abs(Double(offsets[$1]) / Double(wordCount) - center) }
            // A short menu avoids burying a strong transition in dozens of sentence IDs.
            return Array(ranked.prefix(2))
        }
    }
}
