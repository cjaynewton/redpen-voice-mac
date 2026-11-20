import Foundation

/// Guards "Tidy it up" (D-817): a tidy that adds or drops a "not", or changes a number, changed what you meant, so
/// the raw words go in instead. A word count alone let a dropped "not" through.
public enum Meaning {
    static let negations: Set<String> = ["not", "never", "no", "without", "none", "nobody", "nothing", "nor", "neither", "nowhere", "cannot"]
    static let numberWords: [String: String] = [
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6", "seven": "7", "eight": "8",
        "nine": "9", "ten": "10", "eleven": "11", "twelve": "12", "thirteen": "13", "fourteen": "14", "fifteen": "15",
        "sixteen": "16", "seventeen": "17", "eighteen": "18", "nineteen": "19", "twenty": "20", "thirty": "30", "forty": "40",
        "fifty": "50", "sixty": "60", "seventy": "70", "eighty": "80", "ninety": "90", "hundred": "100", "thousand": "1000",
        "million": "1000000", "billion": "1000000000", "half": "0.5", "first": "1st", "second": "2nd", "third": "3rd",
    ]

    static func words(_ s: String) -> [String] {
        let text = s.lowercased().replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "−", with: "-")
        let keep: (Character) -> Bool = { $0.isLetter || $0.isNumber || $0 == "'" || $0 == "." || $0 == "," || $0 == "-" }
        var out: [String] = []
        for raw in text.split(whereSeparator: { !keep($0) }) {
            let t = String(raw).trimmingCharacters(in: CharacterSet(charactersIn: ".,'"))
            // A leading minus before a digit stays ("-5"); any other hyphen splits ("twenty-one" is "twenty", "one").
            if t.hasPrefix("-"), t.dropFirst().first?.isNumber == true { out.append(t); continue }
            let parts = t.split(separator: "-").map(String.init).filter { !$0.isEmpty }
            // All digits ("2026-10-11", "555-1234"): one number, kept whole so its order counts.
            if parts.count > 1, parts.allSatisfy({ $0.allSatisfy { $0.isNumber || $0 == "." || $0 == "," } }) { out.append(t); continue }
            out += parts
        }
        return out
    }

    /// How many negations: the words above plus every "n't" ("don't", "isn't", "won't").
    static func negationCount(_ s: String) -> Int {
        words(s).filter { negations.contains($0) || $0.hasSuffix("n't") }.count
    }

    /// The numbers said, as digits where a word names one, sorted, so "5" and "five" count the same.
    static func numbers(_ s: String) -> [String] {
        words(s).compactMap { w -> String? in
            let digits = w.replacingOccurrences(of: ",", with: "")
            // A minus sign counts: "-5" and "5" are different numbers.
            if digits.first?.isNumber == true || (digits.hasPrefix("-") && digits.dropFirst().first?.isNumber == true) { return digits }
            return numberWords[w.trimmingCharacters(in: CharacterSet(charactersIn: "-"))]
        }.sorted()
    }

    /// Why the tidy changed the meaning ("negation" or "number"), or nil when it kept it.
    public static func changed(_ raw: String, _ tidy: String) -> String? {
        if negationCount(raw) != negationCount(tidy) { return "negation" }
        if numbers(raw) != numbers(tidy) { return "number" }
        return nil
    }

    /// Checks a rewrite against the rules applied to the original utterance. Numbered
    /// prefixes remain in the alignment once TextShape has verified their provenance.
    public static func formatChanged(_ raw: String, _ output: String) -> String? {
        guard !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "empty output" }
        guard let pair = TextShape.validationPair(raw: raw, candidate: output) else { return "unlicensed structure" }
        let prefixes = listPrefixes(in: output)
        guard prefixes == listPrefixes(in: pair.source) else { return "unlicensed structure" }
        let candidate = formatTokens(pair.candidate)
        let reason = alignmentFailure(formatTokens(pair.source), candidate)
        if reason == nil { return nil }
        // A plain tidy may still include the original correction phrase.
        if prefixes.isEmpty, alignmentFailure(formatTokens(raw), candidate) == nil { return nil }
        return reason
    }

    private static let listPrefix = try! NSRegularExpression(
        pattern: #"(?m)^\h*(?:\p{N}+[.)]|\(\p{N}+\)|[-*+•▪◦‣–])\h+"#
    )

    /// Detects written list prefixes before rules are applied to a model's prose.
    public static func containsListPrefix(_ text: String) -> Bool {
        listPrefix.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func listPrefixes(in text: String) -> [String] {
        listPrefix.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range, in: text).map { text[$0].trimmingCharacters(in: .whitespaces) }
        }
    }

    private struct FormatToken {
        let value: String
        let protection: String?
        var repeatedNo = false
    }

    private static let formatWord = try! NSRegularExpression(
        pattern: #"(?i)\p{N}+(?::\p{N}{2})?\h*(?:[ap]\.m\.|[ap]m\b)|[+\-−]?\p{N}[\p{L}\p{M}\p{N}]*(?:[.,:/\-−]\p{N}[\p{L}\p{M}\p{N}]*)*|\p{L}[\p{L}\p{M}\p{N}]*(?:['’][\p{L}\p{M}\p{N}]+)*|[%‰$£€¥]"#
    )
    private static let groupedDigits = try! NSRegularExpression(pattern: #"^[+\-]?\p{N}{1,3}(?:,\p{N}{3})+(?:\.\p{N}+)?$"#)
    private static let days: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday", "today", "tomorrow", "yesterday"
    ]
    private static let numberModifiers: Set<String> = [
        "minus", "negative", "point", "percent", "%", "‰", "$", "£", "€", "¥",
        "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth", "trillion"
    ]

    private static func formatTokens(_ text: String) -> [FormatToken] {
        var tokens: [FormatToken] = []
        var previousEnd = text.startIndex
        for match in formatWord.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            let word = text[range].lowercased()
                .replacingOccurrences(of: "’", with: "'")
                .replacingOccurrences(of: "−", with: "-")
            let separator = text[previousEnd..<range.lowerBound]
            let repeatedNo = word == "no" && tokens.last?.value == "no"
                && separator.allSatisfy { $0 == "," || ($0.isWhitespace && !$0.isNewline) }
            previousEnd = range.upperBound
            if negations.contains(word) || word.hasSuffix("n't") {
                tokens.append(FormatToken(value: word, protection: "negation", repeatedNo: repeatedNo))
            } else if let digit = numberWords[word] {
                tokens.append(FormatToken(value: digit, protection: "number"))
            } else if word.contains(where: \.isNumber) || numberModifiers.contains(word) {
                var value = word
                if word.hasSuffix("a.m.") || word.hasSuffix("p.m.") {
                    value = word.dropLast(4).filter { !$0.isWhitespace } + (word.hasSuffix("a.m.") ? "am" : "pm")
                } else if word.hasSuffix("am") || word.hasSuffix("pm") {
                    value = word.filter { !$0.isWhitespace }
                } else if groupedDigits.firstMatch(in: word, range: NSRange(word.startIndex..., in: word)) != nil {
                    value = word.replacingOccurrences(of: ",", with: "")
                }
                tokens.append(FormatToken(value: value, protection: "number"))
            } else {
                tokens.append(FormatToken(value: word, protection: days.contains(word) ? "day" : nil))
            }
        }
        return tokens
    }

    private static func alignmentFailure(_ source: [FormatToken], _ candidate: [FormatToken]) -> String? {
        guard !candidate.isEmpty else { return "empty output" }
        var next = 0
        for token in source {
            // A second "no" can be omitted, or matched to the second "no" in the same run.
            // It cannot satisfy a later, unrelated "no" after another word.
            if next < candidate.count, token.value == candidate[next].value,
               !token.repeatedNo || candidate[next].repeatedNo {
                next += 1
            } else if !token.repeatedNo, let protection = token.protection {
                return protection
            }
        }
        return next == candidate.count ? nil : "added or reordered word"
    }

    /// Allows blank lines at sentence ends in a single prose block. Every other byte,
    /// including punctuation and all existing whitespace, must match the shaped text.
    public static func acceptsParagraphBreaks(_ text: String, _ proposal: String) -> Bool {
        if text.utf8.elementsEqual(proposal.utf8) { return true }
        guard !text.contains(where: \.isNewline), !containsListPrefix(proposal) else { return false }
        let original = text.split(whereSeparator: \.isWhitespace)
        let proposed = proposal.split(whereSeparator: \.isWhitespace)
        guard !original.isEmpty, original.count == proposed.count else { return false }
        var sourceEnd = text.startIndex
        var proposalEnd = proposal.startIndex
        var afterSentence = false
        for (source, candidate) in zip(original, proposed) {
            guard source.utf8.elementsEqual(candidate.utf8) else { return false }
            let oldSpace = text[sourceEnd..<source.startIndex]
            let newSpace = proposal[proposalEnd..<candidate.startIndex]
            guard oldSpace.utf8.elementsEqual(newSpace.utf8) || (afterSentence && newSpace == "\n\n") else { return false }
            sourceEnd = source.endIndex
            proposalEnd = candidate.endIndex
            let last = source.last { !"\"'”’)]".contains($0) }
            afterSentence = last.map { ".?!".contains($0) } ?? false
        }
        return text[sourceEnd...].utf8.elementsEqual(proposal[proposalEnd...].utf8)
    }
}
