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
    private static let quantity = #"(?:[-−]?(?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]+)(?:\.[0-9]+)?|zero|"# +
        cardinals.joined(separator: "|") +
        "|thirty|forty|fifty|sixty|seventy|eighty|ninety)"
    private static let meridiem = #"(?:[ap]\.m\.|[ap]m\b)"#
    private static let numericHour = #"(?:[01]?[0-9]|2[0-3])"#
    private static let meridiemHour = #"(?:1[0-2]|0?[1-9])"#
    private static let clockHour = "(?:" + meridiemHour + "|" + cardinals.prefix(12).joined(separator: "|") + ")"
    private static let timeValue = "(?:" + meridiemHour + #":[0-5][0-9][ \t]*"# + meridiem + "|" +
        numericHour + ":[0-5][0-9]|" +
        clockHour + "[ \t]*" + meridiem + ")"
    private static let value = "(?:" + weekday + "|" + timeValue + "|" + quantity + ")" +
        #"(?![\p{L}\p{N}’'/+−-]|[.,:]\d)"#
    private static let restartCue = #"(?:no[ \t]*,?[ \t]+wait|scratch[ \t]+that)"#
    private static let cue = "(?:" + restartCue +
        #"(?:[ \t]*[.,;:][ \t]*(?:actually|sorry))?|actually|i[ \t]+mean|sorry|or[ \t]+rather)"#
    private static let correctionJoin = #"[ \t]*(?:[,;:][ \t]*)?\b"# + cue + #"[ \t]*[,;:]?[ \t]+"#
    private static let correctionStep = regex(correctionJoin + "(" + value + ")", caseInsensitive: true)
    private static let correction = regex(
        #"(?<![\p{L}\p{N}’'./,+$€£−-])("# + value + ")((?:" + correctionJoin + value + ")+)",
        caseInsensitive: true
    )
    private static let listNoun = "(?:thing|item|point|question|step|reason)"
    private static let fillerSound = "(?:" + Fillers.sounds.sorted().joined(separator: "|") + ")"
    private static let countedCorrection = regex(
        #"\b"# + cardinal + #"(?:[ \t]+(?:"# + listNoun + #"s|books))?"# +
        #"(?:[ \t]*,?[ \t]+"# + fillerSound + #")*[ \t]*[,;:]?[ \t]+"# +
        restartCue + #"\b[ \t]*[.,;:]?[ \t]*(?:actually[ \t]*,?[ \t]+)?("# +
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
    // Decimal and clock punctuation can occur inside a declaration.
    private static let declaration = regex(
        #"\b("# + cardinal + #")[ \t]+("# + listNoun + #"s)\b"# +
        #"(?:[^.!?;:\n]|[.:](?=[0-9])|(?<=\b[ap])\.(?=m\.)|(?<=\b[ap]\.m)\.)*?"# +
        #"(?:(?<!\b[ap]\.m)\.(?=\s|$)|(?<=\b[ap]\.m)\.(?=[ \t]*(?-i:\p{Lu})|\n|$)|:(?![0-9])|\n)"#,
        caseInsensitive: true
    )
    // Periods on titles, initials and dotted abbreviations can look like the end of
    // an item. Leave an implicit list in prose when its division relies on that guess.
    private static let ambiguousPeriod = regex(
        #"\b(?i:mr|mrs|ms|dr|prof|sr|jr|st|vs|etc|inc|ltd|dept|mt|capt|gen|rev|sen|rep|gov|ave|blvd|e\.g|i\.e|[a-z]|(?:[a-z]\.)+[a-z])\.[ \t]+(?=\p{Lu})"#
    )
    private static let itemAction = regex(
        #"^(?:add|ask|bring|buy|call|check|choose|close|collect|confirm|do|email|finish|find|gather|get|go|keep|leave|make|melt|open|order|pack|pick|please|print|read|review|run|save|send|set|ship|start|stop|take|test|use|verify|write|i|we|you)\b"#,
        caseInsensitive: true
    )
    private static let pairedRequestLead = regex(
        #"\b(?:i|we)[ \t]+(?:want|need|would like|have)[ \t]+to\b[^.!?;:]*(?:\?[ \t]+(?:[\p{L}’']+[ \t]+)?)?$"#,
        caseInsensitive: true
    )
    private static let announcementTail = regex(
        #"^[ \t]*(?:[.:\n]|(?:to|about|regarding|for)[ \t]+)"#, caseInsensitive: true
    )
    private static let presentedCount = regex(
        #"(?:^|[.!?:;,\n])[ \t]*(?:here|there)[ \t]+are[ \t]+$"#, caseInsensitive: true
    )
    private static let inventoryTail = regex(
        #"^[ \t]+(?:left|remaining|available|in stock|on hand)\b"#, caseInsensitive: true
    )
    private static let declarationLead = regex(
        #"(?:^|[.!?:;,\n])[ \t]*(?:(?:i|we)[ \t]+(?:have(?:[ \t]+got)?|(?:want|need|have)[ \t]+to[ \t]+(?:make|cover))|(?:i|we)['’]ve[ \t]+got|(?:here|there)[ \t]+are)[ \t]+$"#,
        caseInsensitive: true
    )
    private static let bulletPrefix = regex(#"(?m)^[ \t]*(?:[-*+•][ \t]+)+"#)
    private static let printedItem = regex(#"^([1-9][0-9]*)\.[ \t]+\S"#)
    private static let sentenceBreak = regex(#"[.!?]+(?=\s|$)"#)
    private static let itemSeparator = regex(#"(?:[;\n]+|,[ \t]+(?:and[ \t]+)?|[ \t]+and[ \t]+)"#, caseInsensitive: true)
    private static let weekdayValue = regex("^" + weekday + "$", caseInsensitive: true)
    private static let clockValue = regex("^" + timeValue + "$", caseInsensitive: true)
    private static let hourValue = regex("^(?:" + clockHour + "|" + numericHour + ")$", caseInsensitive: true)
    private static let meridiemEnd = regex(meridiem + "$", caseInsensitive: true)
    private static let correctionSentenceBreak = regex(#"(?<!\b[ap]\.m)[.!?]+(?=\s|$)|\n"#, caseInsensitive: true)
    private static let scheduleVerb = "(?:meet|call|start|arrive|leave|send|ship|deliver|pick up|drop off)"
    private static let directiveLead = #"^[ \t]*(?:(?:please|let['’]s)[ \t]+)?"#
    private static let scheduleLead = "(?:" + directiveLead + scheduleVerb +
        #"|^[ \t]*(?:(?:can|could|shall)[ \t]+(?:we|you)[ \t]+|(?:i|we)[ \t]+will[ \t]+)"# + scheduleVerb +
        #"|^[ \t]*(?:(?:the|our)[ \t]+)?(?:meeting|appointment|call|pickup|delivery)[ \t]+(?:is|starts|begins))"#
    private static let daySlot = regex(
        scheduleLead + #"[ \t]+(?:on[ \t]+)?$"#, caseInsensitive: true
    )
    private static let timeSlot = regex(
        scheduleLead + #"[ \t]+at[ \t]+$"#, caseInsensitive: true
    )
    private static let quantitySlot = regex(
        directiveLead + #"(?:use|set|bring|ship|send|take|add|remove|order|pack|collect|choose)[ \t]+$"#,
        caseInsensitive: true
    )
    private static let countedSlot = regex(
        #"^[ \t]*(?:(?:(?:i|we)[ \t]+have(?:[ \t]+got)?|(?:i|we)['’]ve[ \t]+got|(?:here|there)[ \t]+are)[ \t]+)?$"#,
        caseInsensitive: true
    )
    private static let correctionBoundary = #"[ \t]*(?:[.!?](?=\s|$)|\n|$)"#
    private static let courtesy = #"(?:[ \t]*,[ \t]*|[ \t]+)(?:please|thanks|thank[ \t]+you)"#
    private static let correctionEnd = regex("^(?:" + courtesy + ")?" + correctionBoundary, caseInsensitive: true)
    private static let scheduleClosing = #"(?:[ \t]+instead)?(?:"# + courtesy + ")?" + correctionBoundary
    private static let scheduleEnd = regex("^" + scheduleClosing, caseInsensitive: true)
    private static let weekdayEnd = regex(
        #"^[ \t]+on[ \t]+"# + weekday + scheduleClosing, caseInsensitive: true
    )
    // The period in a dotted meridiem can double as the sentence boundary.
    private static let afterClockSentence = regex(#"^[ \t]+(?:Bring|Meet|Call|Send|Use)[ \t]+\p{L}"#)
    private static let transition = regex(#"\band[ \t]+then[ \t]+|(?=\bbut[ \t]+(?:i|we|you)\b)"#, caseInsensitive: true)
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
        func sentenceLead(before index: String.Index) -> String {
            let boundary = matches(correctionSentenceBreak, in: text).reversed()
                .compactMap { Range($0.range, in: text) }
                .first { $0.upperBound <= index }
            return String(text[(boundary?.upperBound ?? text.startIndex)..<index])
        }

        // Validate the entire chain before replacing any of its values.
        for match in matches(correction, in: text).reversed() {
            guard let range = Range(match.range, in: text) else { continue }
            let old = capture(1, from: match, in: text)
            let steps = capture(2, from: match, in: text)
            let values = [old] + matches(correctionStep, in: steps).map { capture(1, from: $0, in: steps) }
            guard let new = values.last, old.caseInsensitiveCompare(new) != .orderedSame else { continue }
            let lead = sentenceLead(before: range.lowerBound)
            let suffix = String(text[range.upperBound...])
            let hasTimeSlot = !matches(timeSlot, in: lead).isEmpty
            let hasDaySlot = !matches(daySlot, in: lead).isEmpty &&
                values.allSatisfy { !matches(weekdayValue, in: $0).isEmpty }
            if hasTimeSlot {
                guard values.allSatisfy({
                    !matches(clockValue, in: $0).isEmpty || !matches(hourValue, in: $0).isEmpty
                }) else { continue }
                let meridiems = values.map { !matches(meridiemEnd, in: $0).isEmpty }
                guard !zip(meridiems, meridiems.dropFirst()).contains(where: { $0 && !$1 }) else { continue }
            } else if !hasDaySlot {
                guard !matches(quantitySlot, in: lead).isEmpty, values.allSatisfy({
                    matches(weekdayValue, in: $0).isEmpty && matches(clockValue, in: $0).isEmpty
                }) else { continue }
            }
            let end = hasTimeSlot || hasDaySlot ? scheduleEnd : correctionEnd
            guard !matches(end, in: suffix).isEmpty ||
                  (hasTimeSlot && !matches(weekdayEnd, in: suffix).isEmpty) ||
                  (hasTimeSlot && new.last == "." && !matches(afterClockSentence, in: suffix).isEmpty)
            else { continue }
            text.replaceSubrange(range, with: new)
        }

        // A counted restart needs a list announcement before it and a renderable list after it.
        for match in matches(countedCorrection, in: text).reversed() {
            guard let range = Range(match.range, in: text) else { continue }
            let lead = String(sentenceLead(before: range.lowerBound).drop(while: \.isWhitespace))
            let greeting = matches(greetingPattern, in: lead).first.flatMap { Range($0.range, in: lead) }
            let announcement = greeting.map { String(lead[$0.upperBound...]) } ?? lead
            guard !matches(countedSlot, in: announcement).isEmpty else { continue }
            let replacement = capture(1, from: match, in: text) + " " + capture(2, from: match, in: text)
            let proposed = lead + replacement + String(text[range.upperBound...])
            guard let firstDeclaration = matches(declaration, in: proposed).first,
                  firstDeclaration.range.location == lead.utf16.count,
                  let declarationRange = Range(firstDeclaration.range, in: proposed),
                  let formatted = declaredList(in: proposed),
                  formatted.hasPrefix(trimmed(String(proposed[..<declarationRange.upperBound])) + "\n\n1. ")
            else { continue }
            text.replaceSubrange(range, with: replacement)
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
            if named.hasPrefix("the "), !named.contains(" is that"), !named.contains(" one") { return false }
            if named.hasPrefix("number "), named.last.map({ !".,;:!?".contains($0) }) == true,
               let range = Range($0.range, in: text) {
                let following = trimmed(String(text[range.upperBound...]))
                guard !matches(itemAction, in: following).isEmpty else { return false }
            }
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
            // Only an explicit, completed "number N." can label a preceding item.
            // Bare adjacent ordinals can instead be nouns in the sentence about to follow.
            let label = capture(0, from: first, in: text).lowercased()
            guard label.hasPrefix("number "), label.last.map({ ".;!?".contains($0) }) == true,
                  matches(ambiguousPeriod, in: prefix).isEmpty else { return nil }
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
        guard printedMarkers(in: text).isEmpty, matches(ambiguousPeriod, in: text).isEmpty else { return nil }
        for match in matches(declaration, in: text) {
            guard let expected = count(capture(1, from: match, in: text)), expected >= 2,
                  let range = Range(match.range, in: text) else { continue }
            let prefix = trimmed(String(text[..<range.upperBound]))
            let body = trimmed(String(text[range.upperBound...]))
            let sentences = split(after: sentenceBreak, in: body)
            guard let nounRange = Range(match.range(at: 2), in: text) else { continue }
            let titleTail = String(text[nounRange.upperBound..<range.upperBound])
            let lead = String(text[..<range.lowerBound])
            let announced = matches(inventoryTail, in: titleTail).isEmpty && (isClauseStart(match, in: text) ||
                !matches(presentedCount, in: lead).isEmpty ||
                (!matches(declarationLead, in: lead).isEmpty && !matches(announcementTail, in: titleTail).isEmpty))
            let asksForTwo = ["questions", "things"].contains(capture(2, from: match, in: text).lowercased()) &&
                !matches(pairedRequestLead, in: String(text[..<range.lowerBound])).isEmpty
            if expected == 2, announced || asksForTwo, let first = sentences.first, first.last == "?" {
                let clauses = split(on: transition, in: first)
                if clauses.count == 2, let list = render(prefix: prefix, items: clauses) {
                    let rest = sentences.dropFirst().joined(separator: " ")
                    return rest.isEmpty ? list : list + "\n\n" + rest
                }
            }
            // A reported quantity ("we shipped two items") does not introduce a list.
            guard announced else { continue }
            if sentences.count == expected {
                // Possessing points can describe a score. Without a colon or spoken ordinals,
                // require questions or instructions before treating the sentences as those points.
                if capture(2, from: match, in: text).lowercased() == "points", prefix.last != ":",
                   !isClauseStart(match, in: text), !sentences.allSatisfy({
                       $0.last == "?" || !matches(itemAction, in: $0).isEmpty
                   }) { continue }
                return render(prefix: prefix, items: sentences)
            }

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
