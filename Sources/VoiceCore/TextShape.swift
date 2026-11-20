import Foundation

/// Shapes literal cues in dictated English. Ambiguous divisions stay in prose.
public enum TextShape {
    public static func apply(_ text: String) -> String {
        let prepared = greeting(in: removeLoneBullet(from: spacing(corrected(text))))
        let blocks = prepared.components(separatedBy: "\n\n")
        return spacing(blocks.map { explicitList(in: $0) ?? declaredList(in: $0) ?? $0 }
            .joined(separator: "\n\n"))
    }

    /// Independently reconstructs permitted edits from the dictation. Keep the numbered prefixes
    /// in the comparison so the caller can check their order relative to the speaker's words.
    static func validationPair(raw: String, candidate: String) -> (source: String, candidate: String)? {
        let candidateMarkers = printedMarkers(in: candidate)
        guard !candidateMarkers.isEmpty else { return (removeLoneBullet(from: corrected(raw)), candidate) }
        let source = apply(raw)
        guard printedMarkers(in: source) == candidateMarkers else { return nil }
        return (source, candidate)
    }

    private static let cardinals = [
        "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty"
    ]
    private static let ordinals = [
        "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth"
    ]
    private static let cardinal = "(?:" + cardinals.joined(separator: "|") + "|[0-9]+)"
    private static let weekday = "(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday)"
    private static let quantity = #"(?:[-−]?[0-9]+(?:(?:[:,.])[0-9]+)*|zero|"# +
        cardinals.joined(separator: "|") +
        "|thirty|forty|fifty|sixty|seventy|eighty|ninety)"
    private static let clockOrNumber = quantity + #"(?:[ \t]*(?:[ap]\.m\.|[ap]m\b))?"#
    private static let cue = #"(?:(?:no[ \t]*,?[ \t]+wait|scratch[ \t]+that)(?:[ \t]*[.,;:][ \t]*(?:actually|sorry))?|actually|i[ \t]+mean|sorry|or[ \t]+rather)"#
    private static let correction = regex(
        #"(?<![\p{L}\p{N}’'./,+$€£−-])("# + weekday + "|" + clockOrNumber +
        #")[ \t]*(?:[,;:][ \t]*)?\b"# + cue + #"[ \t]*[,;:]?[ \t]+("# + weekday + "|" + clockOrNumber +
        #")(?![\p{L}\p{N}’'/+-]|[.,:]\d|[ \t]+(?:hundred|thousand|million|billion|and\s+a\s+half|(?:"# +
        cardinals.joined(separator: "|") + #")\b))"#,
        caseInsensitive: true
    )
    private static let listNoun = "(?:thing|item|point|question|step|reason)"
    private static let countedCorrection = regex(
        #"(\b(?:"# + cardinal + #"))(?:[ \t]+([\p{L}]+))?[ \t]*[,;:]?[ \t]+(?:no[ \t]*,?[ \t]+wait|scratch[ \t]+that)\b[ \t]*[.,;:]?[ \t]*(?:actually[ \t]*,?[ \t]+)?("# +
        cardinal + #")[ \t]+("# + listNoun + #"s)\b"#, caseInsensitive: true
    )
    private static let greetingPattern = regex(
        #"^(?i:hi|hey|hello|dear)(?:,)?[ \t]+(\p{Lu}[\p{L}’'\p{M}-]*(?:[ \t]+\p{Lu}[\p{L}’'\p{M}-]*){0,2})([!,:?]|\.(?!\.))(?=\s|$)"#
    )
    private static let ordinal = "(?:" + ordinals.joined(separator: "|") + ")"
    private static let explicitMarker = regex(
        #"\b(?:number[ \t]+("# + cardinal + #")(?![\p{L}\p{N}’'/-]|[.,:][0-9]|[ \t]+(?:hundred|thousand|million|billion)\b)|("# +
        ordinal + #")(?:[ \t]+one)?(?=[ \t]*[,:;])|(?:(?:and|to)[ \t]+)?the[ \t]+("# +
        ordinal + #")[ \t]+(?:one|"# + listNoun + #")\b(?:(?:[ \t]+is[ \t]+that)\b|(?=[ \t]*[,:;])))[ \t]*[.,:;]?"#,
        caseInsensitive: true
    )
    // Decimal and clock punctuation can occur inside a declaration. A meridiem
    // can also end the declaration, so prefer the first complete boundary.
    private static let declaration = regex(
        #"\b("# + cardinal + #")[ \t]+("# + listNoun + #"s)\b"# +
        #"(?:[^.!?;:\n]|[.:](?=[0-9])|(?<=\b[ap])\.(?=m\.)|(?<=\b[ap]\.m)\.)*?"# +
        #"(?:(?<!\b[ap]\.m)\.(?=\s|$)|(?<=\b[ap]\.m)\.(?=[ \t]*(?-i:\p{Lu})|\n|$)|:(?![0-9])|\n)"#,
        caseInsensitive: true
    )
    private static let declarationLead = regex(
        #"(?:^|[.!?:;,\n])[ \t]*(?:(?:i|we)[ \t]+(?:have(?:[ \t]+got)?|(?:want|need|have)[ \t]+to[ \t]+(?:make|cover))|(?:i|we)['’]ve[ \t]+got|(?:here|there)[ \t]+are)[ \t]+$"#,
        caseInsensitive: true
    )
    private static let bulletPrefix = regex(#"(?m)^[ \t]*(?:[-*+•][ \t]+)+"#)
    private static let printedItem = regex(#"^([1-9][0-9]*)\.[ \t]+\S"#)
    private static let sentenceBreak = regex(#"[.!?]+(?=\s|$)"#)
    private static let itemSeparator = regex(#"(?:[;\n]+|,[ \t]+(?:and[ \t]+)?|[ \t]+and[ \t]+)"#, caseInsensitive: true)
    private static let compoundNumberPrefix = regex(
        #"(?:(?<![\p{L}\p{N}])(?:"# + quantity + #"|hundred|thousand|million|billion|minus|negative|point)|[+−/$£€¥])[ \t]+$"#,
        caseInsensitive: true
    )
    private static let weekdayValue = regex("^" + weekday + "$", caseInsensitive: true)
    private static let ambiguousCorrectionPrefix = regex(
        #"\b(?:out[ \t]+of|when[ \t]+(?:i|we)[ \t]+say)[ \t]+$"#, caseInsensitive: true
    )
    private static let meridiemEnd = regex(#"[ap]\.?m\.?$"#, caseInsensitive: true)
    private static let weekdayAttachment = regex(#"^[ \t]+on[ \t]+"# + weekday + #"\b"#, caseInsensitive: true)
    private static let timeLead = regex(#"\bat[ \t]+$"#, caseInsensitive: true)
    private static let correctionEnd = regex(#"^[ \t]*(?:[.!?,;:\n]|$)"#)
    private static let afterClockSentence = regex(#"^[ \t]+\p{Lu}"#)
    private static let transition = regex(#"\b(?:and[ \t]+then|but(?=[ \t]+(?:i|we|you)\b))[ \t]+"#, caseInsensitive: true)
    private static let reasonStart = regex(#"^so[ \t]+"#, caseInsensitive: true)
    private static let followUpStart = regex(#"^and[ \t]+"#, caseInsensitive: true)
    private static let requestStart = regex(
        #"^(?:(?:i|we)[ \t]+(?:need|want|would like)|(?:can|could|would)[ \t]+you|please)\b"#,
        caseInsensitive: true
    )
    private static let contextStart = regex(#"^(?:i|we)[ \t]+(?:do|did)[ \t]+"#, caseInsensitive: true)
    private static let trimSet = CharacterSet.whitespacesAndNewlines
    private static let trailingSeparator = trimSet.union(CharacterSet(charactersIn: ",;:"))

    private static func corrected(_ text: String) -> String {
        var text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        // Resolve chained corrections right to left so a surviving value can replace the first one.
        while let match = matches(correction, in: text).last(where: { match in
            let old = capture(1, from: match, in: text)
            let new = capture(2, from: match, in: text)
            guard let range = Range(match.range, in: text),
                  old.caseInsensitiveCompare(new) != .orderedSame else { return false }
            let prefix = String(text[..<range.lowerBound])
            let suffix = String(text[range.upperBound...])
            let clause = prefix.lastIndex(where: { ".!?;,\n".contains($0) }).map {
                String(prefix[prefix.index(after: $0)...])
            } ?? prefix
            let newHasMeridiem = !matches(meridiemEnd, in: new).isEmpty
            // Require a complete replacement value. Text continuing directly
            // after it could be the start of another clause.
            guard matches(compoundNumberPrefix, in: prefix).isEmpty,
                  matches(weekdayValue, in: old).isEmpty == matches(weekdayValue, in: new).isEmpty,
                  Meaning.negationCount(clause) == 0,
                  matches(ambiguousCorrectionPrefix, in: prefix).isEmpty,
                  newHasMeridiem || matches(meridiemEnd, in: old).isEmpty else { return false }
            // A named day can complete a corrected appointment time.
            let timeOnDay = (newHasMeridiem || !matches(timeLead, in: prefix).isEmpty)
                && !matches(weekdayAttachment, in: suffix).isEmpty
            return timeOnDay || !matches(correctionEnd, in: suffix).isEmpty ||
                (newHasMeridiem && new.last == "." && !matches(afterClockSentence, in: suffix).isEmpty)
        }), let range = Range(match.range, in: text) {
            text.replaceSubrange(range, with: capture(2, from: match, in: text))
        }
        // An abandoned count and noun can be discarded only with an explicit restart into a list.
        for match in matches(countedCorrection, in: text).reversed() {
            guard let range = Range(match.range, in: text) else { continue }
            let oldNoun = capture(2, from: match, in: text)
            let newNoun = capture(4, from: match, in: text)
            guard !isProtectedWord(oldNoun) else { continue }
            let replacement = capture(3, from: match, in: text) + " " + newNoun
            var proposed = text
            proposed.replaceSubrange(range, with: replacement)
            guard declaredList(in: proposed) != nil else { continue }
            text = proposed
        }
        return text
    }

    private static func removeLoneBullet(from text: String) -> String {
        let bullets = matches(bulletPrefix, in: text)
        guard bullets.count == 1, let match = bullets.first,
              let range = Range(match.range, in: text), range.lowerBound == text.startIndex
        else { return text }
        return String(text[range.upperBound...])
    }

    private static func greeting(in text: String) -> String {
        guard let match = matches(greetingPattern, in: text).first,
              let range = Range(match.range, in: text) else { return text }
        let rest = trimmed(String(text[range.upperBound...]))
        guard !rest.isEmpty else { return text }
        return String(text[range]) + "\n\n" + rest
    }

    private static func explicitList(in text: String) -> String? {
        guard printedMarkers(in: text).isEmpty else { return nil }
        let markers = matches(explicitMarker, in: text).filter {
            // A comma can introduce an after-item marker. Mid-clause numbers
            // can instead be attributes, such as "room number two".
            let named = capture(0, from: $0, in: text).lowercased()
            return named.hasPrefix("to the ") || isClauseStart($0, in: text)
        }
        let numbers = markers.map { match -> Int? in
            let cardinal = capture(1, from: match, in: text)
            if !cardinal.isEmpty { return count(cardinal) }
            let bare = capture(2, from: match, in: text)
            let word = bare.isEmpty ? capture(3, from: match, in: text) : bare
            return ordinals.firstIndex(of: word.lowercased()).map { $0 + 1 }
        }
        guard numbers.count >= 2, numbers.enumerated().allSatisfy({ $0.element == $0.offset + 1 }),
              let first = markers.first, let firstRange = Range(first.range, in: text),
              let secondRange = Range(markers[1].range, in: text) else { return nil }

        var prefix = trimmed(String(text[..<firstRange.lowerBound]))
        let adjacent = trimmed(String(text[firstRange.upperBound..<secondRange.lowerBound])).isEmpty
        let suffix = markers.last.flatMap { Range($0.range, in: text) }.map {
            trimmed(String(text[$0.upperBound...])).isEmpty
        } == true
        var items: [String] = []
        var trailing = ""
        if adjacent || suffix {
            guard prefix.last.map({ ",:.!?;".contains($0) }) == true else { return nil }
            let preceding = splitLastSentence(prefix)
            prefix = preceding.prefix
            var firstItem = preceding.sentence
            // A reason that follows a conjunction-led instruction stays with that instruction.
            if !matches(reasonStart, in: firstItem).isEmpty {
                let previous = splitLastSentence(prefix)
                if !matches(followUpStart, in: previous.sentence).isEmpty {
                    prefix = previous.prefix
                    firstItem = previous.sentence + " " + firstItem
                }
            }
            items.append(firstItem)
        } else {
            guard prefix.isEmpty || prefix.last.map({ ",:.!?;".contains($0) }) == true else { return nil }
        }

        if suffix && !adjacent {
            var start = firstRange.upperBound
            for marker in markers.dropFirst() {
                guard let range = Range(marker.range, in: text) else { return nil }
                let item = trimmed(String(text[start..<range.lowerBound]))
                guard item.last.map({ ",:.!?;".contains($0) }) == true else { return nil }
                items.append(item)
                start = range.upperBound
            }
            return render(prefix: prefix, items: items)
        }

        for index in (adjacent ? 1 : 0)..<markers.count {
            guard let current = Range(markers[index].range, in: text) else { return nil }
            let end: String.Index
            if index + 1 < markers.count {
                guard let next = Range(markers[index + 1].range, in: text) else { return nil }
                end = next.lowerBound
            } else {
                end = text.endIndex
            }
            let item = trimmed(String(text[current.upperBound..<end]))
            if item.isEmpty, capture(0, from: markers[index], in: text).lowercased().hasPrefix("to the "),
               let previous = items.last {
                let split = splitLastSentence(previous)
                guard !split.prefix.isEmpty else { return nil }
                items[items.count - 1] = split.prefix
                items.append(split.sentence)
            } else if index == markers.count - 1, items.first?.last == "?" {
                let extent = requestAndContext(in: item)
                items.append(extent.request)
                trailing = extent.context
            } else {
                items.append(item)
            }
        }
        if !adjacent, !suffix, capture(0, from: first, in: text).lowercased().hasPrefix("to the ") {
            let answer = splitLastSentence(prefix)
            if ["yes", "no"].contains(answer.sentence.lowercased().trimmingCharacters(in: .punctuationCharacters)) {
                prefix = answer.prefix
                items[0] = answer.sentence + " " + items[0]
            }
        }
        guard let list = render(prefix: prefix, items: items) else { return nil }
        return trailing.isEmpty ? list : list + "\n\n" + trailing
    }

    private static func declaredList(in text: String) -> String? {
        guard printedMarkers(in: text).isEmpty else { return nil }
        for match in matches(declaration, in: text) {
            guard let expected = count(capture(1, from: match, in: text)), expected >= 2,
                  let range = Range(match.range, in: text) else { continue }
            let prefix = trimmed(String(text[..<range.upperBound]))
            let body = trimmed(String(text[range.upperBound...]))
            let sentences = split(after: sentenceBreak, in: body)
            let announced = isClauseStart(match, in: text) ||
                !matches(declarationLead, in: String(text[..<range.lowerBound])).isEmpty
            let asksForTwo = ["questions", "things"].contains(capture(2, from: match, in: text).lowercased())
            if expected == 2, announced || asksForTwo, let first = sentences.first, first.last == "?" {
                let clauses = split(on: transition, in: first)
                if clauses.count == 2, let list = render(prefix: prefix, items: clauses) {
                    let rest = sentences.dropFirst().joined(separator: " ")
                    return rest.isEmpty ? list : list + "\n\n" + rest
                }
            }
            // A reported quantity ("we shipped two items") does not introduce a list.
            guard announced else { continue }
            if sentences.count == expected { return render(prefix: prefix, items: sentences) }

            // A single sentence can enumerate items. A multi-sentence enumeration
            // needs one unambiguous extra split to make the declared count.
            let extraSplits = sentences.indices.map { split(on: itemSeparator, in: sentences[$0]) }
            let qualifying = extraSplits.indices.filter { sentences.count - 1 + extraSplits[$0].count == expected }
            if qualifying.count == 1, let index = qualifying.first {
                var items = sentences
                items.replaceSubrange(index...index, with: extraSplits[index])
                return render(prefix: prefix, items: items)
            }

            // After a two-item announcement, one overt transition can separate
            // two multi-sentence items, or two parallel clauses in one sentence.
            guard expected == 2 else { continue }
            let parts = split(on: transition, in: body)
            guard parts.count == 2 else { continue }
            return render(prefix: prefix, items: parts)
        }
        return nil
    }

    private static func render(prefix: String, items: [String]) -> String? {
        let items = items.map { $0.trimmingCharacters(in: trailingSeparator) }
        guard items.allSatisfy({ !$0.isEmpty && $0.contains(where: { $0.isLetter || $0.isNumber }) }) else { return nil }
        let numbered = items.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        return prefix.isEmpty ? numbered : prefix + "\n\n" + numbered
    }

    private static func spacing(_ text: String) -> String {
        var blocks: [[String]] = []
        var separated = true
        for line in text.components(separatedBy: "\n").map(trimmed) {
            guard !line.isEmpty else { separated = true; continue }
            let isItem = !matches(printedItem, in: line).isEmpty
            if let last = blocks.last?.last,
               isItem == !matches(printedItem, in: last).isEmpty, isItem || !separated {
                blocks[blocks.count - 1].append(line)
            } else {
                blocks.append([line])
            }
            separated = false
        }
        return blocks.map { block in
            let loose = block.first.map { !matches(printedItem, in: $0).isEmpty } == true &&
                block.contains { $0.count > 90 }
            return block.joined(separator: loose ? "\n\n" : "\n")
        }.joined(separator: "\n\n")
    }

    private static func printedMarkers(in text: String) -> [String] {
        text.components(separatedBy: .newlines).compactMap { line in
            let line = trimmed(line)
            return matches(printedItem, in: line).first.map { capture(1, from: $0, in: line) }
        }
    }

    private static func splitLastSentence(_ text: String) -> (prefix: String, sentence: String) {
        let breaks = matches(sentenceBreak, in: text).compactMap { Range($0.range, in: text) }
        guard let boundary = breaks.last(where: { $0.upperBound < text.endIndex }) else { return ("", text) }
        return (trimmed(String(text[..<boundary.upperBound])), trimmed(String(text[boundary.upperBound...])))
    }

    private static func requestAndContext(in text: String) -> (request: String, context: String) {
        let sentences = split(after: sentenceBreak, in: text)
        if sentences.count > 1, sentences.last?.lowercased() == "yes or no?" {
            return (sentences.dropLast().joined(separator: " "), sentences.last!)
        }
        guard let request = sentences.firstIndex(where: { !matches(requestStart, in: $0).isEmpty }),
              let context = sentences.indices.dropFirst(request + 1)
                .first(where: { !matches(contextStart, in: sentences[$0]).isEmpty })
        else { return (text, "") }
        return (sentences[..<context].joined(separator: " "), sentences[context...].joined(separator: " "))
    }

    private static func isClauseStart(_ match: NSTextCheckingResult, in text: String) -> Bool {
        guard let range = Range(match.range, in: text) else { return false }
        let prefix = trimmed(String(text[..<range.lowerBound]))
        return prefix.isEmpty || prefix.last.map { ".!?:;,".contains($0) } == true
    }

    private static func split(after expression: NSRegularExpression, in text: String) -> [String] {
        split(at: matches(expression, in: text).compactMap { Range($0.range, in: text) }.map {
            $0.upperBound..<$0.upperBound
        }, in: text)
    }

    private static func split(on expression: NSRegularExpression, in text: String) -> [String] {
        split(at: matches(expression, in: text).compactMap { Range($0.range, in: text) }, in: text)
    }

    private static func split(at ranges: [Range<String.Index>], in text: String) -> [String] {
        var start = text.startIndex
        var parts: [String] = []
        for range in ranges {
            parts.append(trimmed(String(text[start..<range.lowerBound])))
            start = range.upperBound
        }
        let tail = trimmed(String(text[start...]))
        if !tail.isEmpty { parts.append(tail) }
        return parts
    }

    private static func isProtectedWord(_ value: String) -> Bool {
        let word = value.lowercased()
        return Meaning.numberWords[word] != nil || Meaning.negations.contains(word) ||
            !matches(weekdayValue, in: word).isEmpty ||
            ["today", "tomorrow", "yesterday", "point", "percent", "minus", "negative"].contains(word)
    }

    private static func count(_ value: String) -> Int? {
        Int(value) ?? cardinals.firstIndex(of: value.lowercased()).map { $0 + 1 }
    }

    private static func trimmed(_ value: String) -> String { value.trimmingCharacters(in: trimSet) }

    private static func regex(_ pattern: String, caseInsensitive: Bool = false) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
    }

    private static func matches(_ expression: NSRegularExpression, in text: String) -> [NSTextCheckingResult] {
        expression.matches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func capture(_ index: Int, from match: NSTextCheckingResult, in text: String) -> String {
        Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
    }
}
