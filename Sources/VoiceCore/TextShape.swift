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
    private static let greetingAbbreviation =
        #"(?i:mr|mrs|ms|mx|dr|prof|rev|fr|sr|br|st|capt|lt|sgt|maj|col|gen|cmdr|pres|gov|sen|rep|hon|supt|atty|jr)\."# +
        #"|(?:\p{Lu}\.)+"#
    private static let greetingName = "(?:(?:" + greetingAbbreviation + #")[ \t]+)*(?!(?:"# +
        greetingAbbreviation + #"))\p{Lu}[\p{L}’'\p{M}-]*"#
    private static let greetingPattern = regex(
        #"^(?i:hi|hey|hello|dear),?[ \t]+"# + greetingName +
        #"(?:[ \t]+"# + greetingName + #"){0,2}(?:[!,:?]|\.(?!\.))(?=\s|$)"#
    )
    private static let ordinal = "(?:" + ordinals.joined(separator: "|") + ")"
    private static let explicitMarker = regex(
        #"\b(?:number[ \t]+("# + cardinal + #")(?![\p{L}\p{N}’'/-]|[.,:][0-9]|[ \t]+(?:hundred|thousand|million|billion)\b)|("# +
        ordinal + #")(?:[ \t]+one)?(?=[ \t]*[,:;])|(?:(?:and|to)[ \t]+)?the[ \t]+("# +
        ordinal + #")[ \t]+(?:one|"# + listNoun + #")\b(?:([ \t]+is[ \t]+that)\b|(?=[ \t]*[,:;])))[ \t]*([.,:;])?"#,
        caseInsensitive: true
    )
    private static let explicitIntroduction = regex(
        #"(?:^|(?<=[.!?])[ \t]+)(?:(?:(?:here are|i have|we have|i want to cover|we want to cover)[ \t]+)?("# +
        cardinal + #")[ \t]+"# + listNoun + #"s(?:[ \t]+(?:to|about|regarding|for)[ \t]+[^.!?:;\n]+)?[.:]|"# +
        #"(?:plan|checklist|action items|next steps|questions|instructions|shopping list|to-do list)[ \t]*:)"#,
        caseInsensitive: true
    )
    private static let instructionVerbs = "add|ask|bring|buy|call|check|choose|close|collect|confirm|do|email|empty|find|finish|gather|get|go|keep|leave|make|melt|move|open|order|pack|pick|print|read|remove|review|run|save|send|set|ship|start|stop|take|test|use|verify|write"
    private static let explicitCommand = regex(
        #"^(?:(?:and|then|please)[ \t]+)*(?:"# + instructionVerbs + #"|attach|copy|meet|oil|remember|tell|wash)[ \t]+[\p{L}\p{N}]"#,
        caseInsensitive: true
    )
    private static let explicitQuestion = regex(
        #"^(?:how|what|when|where|which|who|whom|whose|why|am|are|is|was|were|can|could|will|would|do|does|did|have|has|had|may|might|must|shall|should)\b"#,
        caseInsensitive: true
    )
    private static let rankQuestion = regex(
        #"^(?:(?:what|which)[ \t]+(?:place|position|rank|ranking|seed|spot)\b|(?:how|where)\b.*\b(?:rank|place|finish|end up|come in)(?:[ \t]+in\b[^?]*)?[ \t]*\?$)"#,
        caseInsensitive: true
    )
    // A verb-shaped word can be a noun at the start of an unpunctuated rank.
    private static let explicitNominalPredicate = regex(
        #"^\p{L}+[ \t]+(?!(?:a|an|the|this|that|these|those|my|your|our|their|his|her|its|it|me|us|him|them|whether|if)\b)(?:[\p{L}\p{N}’-]+[ \t]+){0,3}(?:is|are|was|were|has|have|had|does|did|will|would|can|could|may|might|must|should|seems?|looks?|means?|needs?)\b"#,
        caseInsensitive: true
    )
    // "That" can also point to a noun. An overt subject provides evidence it introduces a clause.
    private static let explicitClauseSubject = regex(
        #"^(?:i|we|you|he|she|it|they|there|a|an|the|this|that|these|those|my|your|his|her|its|our|their)[ \t]+\p{L}"#,
        caseInsensitive: true
    )
    private static let explicitConditionalRequest = regex(
        #"^and\b(?=[^.!?]*\b(?:if|when|once|unless|after|before)\b)[^.!?]*\b(?:i|we|you)(?:[ \t]+(?:(?:can|could|should|must|will|would)[ \t]+|(?:need|want|have|would like)[ \t]+to[ \t]+)|['’]d[ \t]+like[ \t]+to[ \t]+)\p{L}"#,
        caseInsensitive: true
    )
    private static let embeddedQuestion = regex(
        #"\b(?:how|what|which|where)\b[^.!?;\n]*?\b(?:i|we|you|he|she|it|they|there)\b(?:['’](?:m|re|s|ve|ll|d)\b|[\h,\p{Pd}]+\p{L})"#,
        caseInsensitive: true
    )
    private static let embeddedRankQuestion = regex(
        #"\b(?:(?:what|which)[ \t]+(?:place|position|rank|ranking|seed|spot)\b|(?:how|where)\b[^.!?;]*\b(?:rank(?:s|ed)?|plac(?:e|es|ed)|finish(?:es|ed)?|end(?:ed)? up|(?:came|come) in)(?:[ \t]+in\b[^.!?;]*)?[.!?]?$)"#,
        caseInsensitive: true
    )
    // Decimal and clock punctuation can occur inside a declaration.
    private static let declaration = regex(
        #"(?<![\p{L}\p{N}.,:/+−-])\b("# + cardinal + #")[ \t]+("# + listNoun + #"s)\b"# +
        #"(?:[^.!?;:\n]|[.:](?=[0-9])|(?<=\b[ap])\.(?=m\.)|(?<=\b[ap]\.m)\.)*?"# +
        #"(?:(?<!\b[ap]\.m)\.(?=\s|$)|(?<=\b[ap]\.m)\.(?=[ \t]*(?-i:\p{Lu})|\n|$)|:(?![0-9])|\n)"#,
        caseInsensitive: true
    )
    // Periods on titles, initials and dotted abbreviations can look like the end of
    // an item. Leave an implicit list in prose when its division relies on that guess.
    private static let ambiguousPeriod = regex(
        #"\b(?i:mr|mrs|ms|dr|prof|sr|jr|st|vs|etc|inc|ltd|dept|mt|capt|gen|rev|sen|rep|gov|ave|blvd|e\.g|i\.e|[a-z]|(?:[a-z]\.)+[a-z])\.[ \t]+(?=\p{Lu})"#
    )
    private static let declarationBoundary = #"(?:^|[.!?:;\n])[ \t]*"#
    private static let declarationLead = regex(
        declarationBoundary +
        #"(?:(?:(?:i|we)[ \t]+(?:have(?:[ \t]+got)?|(?:want|need|have)[ \t]+to[ \t]+(?:make|cover))|(?:i|we)['’]ve[ \t]+got|(?:here|there)[ \t]+are)[ \t]+)?$"#,
        caseInsensitive: true
    )
    private static let announcementTail = regex(
        #"^[ \t]*(?:(?:to|about|regarding|for|at|before|after|on)[ \t]+[^\n]+)?[.:\n]$"#,
        caseInsensitive: true
    )
    private static let numberAbbreviation = regex(#"\bno\.[ \t]+[0-9]"#, caseInsensitive: true)
    private static let clarificationLead = regex(
        #"\b(?:i|we)[ \t]+(?:want|need|would like|have)[ \t]+(?:you[ \t]+)?to[ \t]+"# +
        #"(?:(?:ask|clarify|check|confirm|know|understand|verify|make sure)[ \t]+|[^.!?;:\n]+\?[ \t]+(?:[\p{L}’']+[ \t]+){0,3})$"#,
        caseInsensitive: true
    )
    private static let confirmation = regex(#"^yes[ \t,]+or[ \t,]+no[.!?]*$"#, caseInsensitive: true)
    private static let confirmRequest = regex(#"^please[ \t]+confirm[.!]$"#, caseInsensitive: true)
    private static let questionLead = regex(
        #"^(?:am|are|can|could|did|do|does|had|has|have|is|may|must|shall|should|was|were|will|would|how|what|when|where|which|who|why)\b"#,
        caseInsensitive: true
    )
    private static let statementFrame = regex(
        #"^(i|we|you|he|she|it|they|this|that|there)(['’](?:m|re|s|ve|ll|d)|[ \t]+[\p{L}]+(?:['’]t)?)[ \t]+(?=\S)"#,
        caseInsensitive: true
    )
    private static let listInstruction = regex(
        #"^(?:(?:please|let['’]s)[ \t]+)?(?:"# + instructionVerbs + #"|fix)[ \t]+\S"#,
        caseInsensitive: true
    )
    private static let spokenCardinalMarker = regex(
        #"^"# + cardinal + #"[ \t]*[,;:][ \t]+\S"#, caseInsensitive: true
    )
    private static let singleWordItem = regex(#"^\p{L}[\p{L}\p{M}'’-]*[.!]?$"#)
    private static let bulletPrefix = regex(#"(?m)^[ \t]*(?:[-*+•][ \t]+)+"#)
    private static let printedItem = regex(#"^([1-9][0-9]*)\.[ \t]+\S"#)
    private static let sentenceBreak = regex(#"[.!?]+(?=\s|$)"#)
    private static let itemPunctuation = #"(?:[;\n]+|,[ \t]+(?:and[ \t]+(?![ \t]|then\b)|(?![ \t]|(?:and|but|for|nor|or|so|yet)\b)))"#
    private static let punctuatedItems = regex(itemPunctuation, caseInsensitive: true)
    private static let coordinatedItems = regex(itemPunctuation + #"|[ \t]+and[ \t]+(?![ \t]|then\b)"#, caseInsensitive: true)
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
    private static let sequenceTransition = regex(#"\band[ \t]+then[ \t]+"#, caseInsensitive: true)
    private static let contrastTransition = regex(#"(?=\bbut[ \t]+(?:i|we|you)\b)"#, caseInsensitive: true)
    private static let contrastRequest = regex(
        #"^but[ \t]+(?:i|we|you)[ \t]+(?:can|could|may|must|should|will|would|need|want|have[ \t]+to)\b"#,
        caseInsensitive: true
    )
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
            let proposed = announcement + replacement + String(text[range.upperBound...])
            guard let firstDeclaration = matches(declaration, in: proposed).first,
                  firstDeclaration.range.location == announcement.utf16.count,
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
            let named = capture(0, from: $0, in: text).lowercased()
            guard named.hasPrefix("to the ") || isClauseStart($0, in: text) else { return false }
            if !capture(1, from: $0, in: text).isEmpty, capture(5, from: $0, in: text).isEmpty,
               let range = Range($0.range, in: text) {
                let following = trimmed(String(text[range.upperBound...]))
                return isExplicitInstruction(following) || !matches(requestStart, in: following).isEmpty
            }
            return true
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
        let introduction = explicitIntroductionEnd(in: prefix, items: markers.count)
        let introduced = introduction == prefix.endIndex
        let copular = markers.filter { !capture(4, from: $0, in: text).isEmpty }
        if !copular.isEmpty {
            // A series of bare "the first thing is that …" statements can be prose.
            // Leave the whole block alone if stripping "that" could change its meaning.
            guard introduced || copular.count < markers.count,
                  copular.allSatisfy({ marker in
                      guard capture(5, from: marker, in: text).isEmpty,
                            let range = Range(marker.range, in: text) else { return false }
                      let following = trimmed(String(text[range.upperBound...]))
                      return !matches(explicitClauseSubject, in: following).isEmpty
                  }) else { return text }
        }
        let adjacent = trimmed(String(text[firstRange.upperBound..<secondRange.lowerBound])).isEmpty
        let suffix = markers.last.flatMap { Range($0.range, in: text) }.map {
            trimmed(String(text[$0.upperBound...])).isEmpty
        } == true
        var items: [String] = []
        var trailing = ""
        var introducedSuffix = false
        if adjacent || suffix {
            guard isCompletedNumberMarker(first, in: text), matches(ambiguousPeriod, in: prefix).isEmpty,
                  prefix.last.map({ ",:.!?;".contains($0) }) == true else { return nil }
            let heading = introduction.map { trimmed(String(prefix[..<$0])) } ?? ""
            let beforeMarker = introduction.map { trimmed(String(prefix[$0...])) } ?? prefix
            let preceding = splitLastSentence(beforeMarker)
            var context = preceding.prefix
            var firstItem = preceding.sentence
            var requestWithReason = false
            // A reason that follows a conjunction-led instruction stays with that instruction.
            if !matches(reasonStart, in: firstItem).isEmpty {
                let previous = splitLastSentence(context)
                if !matches(followUpStart, in: previous.sentence).isEmpty {
                    context = previous.prefix
                    firstItem = previous.sentence + " " + firstItem
                    requestWithReason = adjacent && hasEmbeddedRequest(in: previous.sentence)
                }
            }
            introducedSuffix = introduction != nil
            guard introducedSuffix || requestWithReason || isExplicitInstruction(firstItem) else { return nil }
            prefix = [heading, context].filter { !$0.isEmpty }.joined(separator: " ")
            items.append(firstItem)
        } else {
            guard prefix.isEmpty || prefix.last.map({ ",:.!?;".contains($0) }) == true else { return nil }
            if !introduced, let separator = prefix.last, ",:".contains(separator) {
                let following = trimmed(String(text[firstRange.upperBound..<secondRange.lowerBound]))
                let instructionAfterColon = separator == ":" && !isCompletedNumberMarker(first, in: text) &&
                    isExplicitInstruction(following)
                guard instructionAfterColon ||
                      hasRepeatedNumberPrefixes(markers, in: text, minimumItems: separator == ":" ? 2 : 3)
                else { return nil }
            }
        }

        if suffix && !adjacent {
            var start = firstRange.upperBound
            for marker in markers.dropFirst() {
                guard isCompletedNumberMarker(marker, in: text),
                      let range = Range(marker.range, in: text) else { return nil }
                let item = trimmed(String(text[start..<range.lowerBound]))
                guard item.last.map({ ",:.!?;".contains($0) }) == true,
                      introducedSuffix || isExplicitInstruction(item) else { return nil }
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
            let marker = markers[index]
            let named = capture(0, from: marker, in: text).lowercased()
            if !introduced, !capture(3, from: marker, in: text).isEmpty,
               capture(4, from: marker, in: text).isEmpty, !named.hasPrefix("to the "),
               !isExplicitInstruction(item) { return nil }
            if item.isEmpty, named.hasPrefix("to the "), let previous = items.last {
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

    private static func explicitIntroductionEnd(in text: String, items: Int) -> String.Index? {
        matches(explicitIntroduction, in: text).last(where: { match in
            let number = capture(1, from: match, in: text)
            return number.isEmpty || count(number) == items
        }).flatMap { Range($0.range, in: text)?.upperBound }
    }

    private static func isCompletedNumberMarker(_ marker: NSTextCheckingResult, in text: String) -> Bool {
        let punctuation = capture(5, from: marker, in: text)
        return !capture(1, from: marker, in: text).isEmpty && (punctuation == "." || punctuation == ";")
    }

    private static func hasRepeatedNumberPrefixes(_ markers: [NSTextCheckingResult], in text: String,
                                                  minimumItems: Int) -> Bool {
        guard markers.count >= minimumItems, let first = markers.first,
              isDelimitedNumberPrefix(first, in: text),
              markers.filter({ isDelimitedNumberPrefix($0, in: text) }).count >= 2 else { return false }
        return markers.dropFirst().allSatisfy { marker in
            guard let range = Range(marker.range, in: text),
                  trimmed(String(text[..<range.lowerBound])).last.map({ ".!?;".contains($0) }) == true
            else { return false }
            return isDelimitedNumberPrefix(marker, in: text) || !capture(4, from: marker, in: text).isEmpty
        }
    }

    private static func isDelimitedNumberPrefix(_ marker: NSTextCheckingResult, in text: String) -> Bool {
        !capture(1, from: marker, in: text).isEmpty && [",", ":", ";"].contains(capture(5, from: marker, in: text))
    }

    private static func hasEmbeddedRequest(in text: String) -> Bool {
        matches(embeddedRankQuestion, in: text).isEmpty &&
            (!matches(explicitConditionalRequest, in: text).isEmpty || !matches(embeddedQuestion, in: text).isEmpty)
    }

    private static func isExplicitInstruction(_ text: String) -> Bool {
        guard let first = split(after: sentenceBreak, in: text).first else { return false }
        if first.last == "?", !matches(explicitQuestion, in: first).isEmpty {
            return matches(rankQuestion, in: first).isEmpty
        }
        return !matches(explicitCommand, in: first).isEmpty && matches(explicitNominalPredicate, in: first).isEmpty
    }

    private static func declaredList(in text: String, restartedAt: Int? = nil) -> String? {
        guard printedMarkers(in: text).isEmpty, matches(ambiguousPeriod, in: text).isEmpty,
              matches(numberAbbreviation, in: text).isEmpty else { return nil }
        for match in matches(declaration, in: text) {
            guard restartedAt == nil || restartedAt == match.range.location,
                  let expected = count(capture(1, from: match, in: text)), expected >= 2,
                  let range = Range(match.range, in: text),
                  let nounRange = Range(match.range(at: 2), in: text) else { continue }
            let prefix = trimmed(String(text[..<range.upperBound]))
            let body = trimmed(String(text[range.upperBound...]))
            let sentences = split(after: sentenceBreak, in: body)
            let titleTail = String(text[nounRange.upperBound..<range.upperBound])
            let lead = String(text[..<range.lowerBound])
            let noun = capture(2, from: match, in: text).lowercased()
            let announced = restartedAt != nil || (!matches(declarationLead, in: lead).isEmpty &&
                !matches(announcementTail, in: titleTail).isEmpty)
            if expected == 2, let paired = pairedQuestions(prefix: prefix, lead: lead, noun: noun,
                                                            announced: announced, sentences: sentences) {
                return paired
            }
            guard announced, !sentences.isEmpty,
                  !sentences.allSatisfy({ !matches(spokenCardinalMarker, in: $0).isEmpty }) else { continue }
            let hasColon = prefix.last == ":"
            if sentences.count == expected,
               hasColon || sentences.allSatisfy(isIndependentItem) ||
               parallelStatements(sentences, noun: noun, restarted: restartedAt != nil) {
                return render(prefix: prefix, items: sentences)
            }

            if sentences.count < expected {
                for separator in [punctuatedItems, coordinatedItems] {
                    let splits = sentences.map { split(on: separator, in: $0) }
                    let qualifying = splits.indices.filter { sentences.count - 1 + splits[$0].count == expected }
                    guard qualifying.count == 1, let index = qualifying.first else { continue }
                    var items = sentences
                    items.replaceSubrange(index...index, with: splits[index])
                    if hasColon || items.allSatisfy(isIndependentItem) ||
                        items.allSatisfy({ !matches(singleWordItem, in: $0).isEmpty }) ||
                        parallelStatements(items, noun: noun, restarted: restartedAt != nil) {
                        return render(prefix: prefix, items: items)
                    }
                }
            }

            // A spoken sequence can group context and follow-up sentences with each request.
            guard expected == 2 else { continue }
            let parts = split(on: sequenceTransition, in: body)
            guard parts.count == 2 else { continue }
            // With a generic count, “and then” inside one request only describes its sequence.
            let startsNewSentence = parts[0].last.map { ".!?".contains($0) } == true
            guard startsNewSentence || noun == "questions" || noun == "steps" else { continue }
            if parts.allSatisfy({
                split(after: sentenceBreak, in: $0).contains {
                    isIndependentItem($0) || !matches(requestStart, in: $0).isEmpty
                }
            }) {
                return render(prefix: prefix, items: parts)
            }
        }

        // Some declarative items become unambiguous only when the speaker restarts the count.
        // Keep that evidence local to the declaration it actually introduced.
        guard restartedAt == nil else { return nil }
        for restart in matches(countedCorrection, in: text) {
            guard let range = Range(restart.range, in: text),
                  !matches(countedSlot, in: splitLastSentence(String(text[..<range.lowerBound])).sentence).isEmpty
            else { continue }
            let replacement = capture(1, from: restart, in: text) + " " + capture(2, from: restart, in: text)
            var repaired = text
            repaired.replaceSubrange(range, with: replacement)
            if let list = declaredList(in: repaired, restartedAt: restart.range.location) { return list }
        }
        return nil
    }

    private static func isIndependentItem(_ text: String) -> Bool {
        (text.last == "?" && !matches(questionLead, in: text).isEmpty) ||
            !matches(listInstruction, in: text).isEmpty
    }

    private static func parallelStatements(_ sentences: [String], noun: String, restarted: Bool) -> Bool {
        guard restarted || noun == "reasons" else { return false }
        let frames = sentences.compactMap { sentence in
            matches(statementFrame, in: sentence).first.map {
                capture(0, from: $0, in: sentence).lowercased().replacingOccurrences(of: "’", with: "'")
            }
        }
        guard let first = frames.first, frames.count == sentences.count,
              frames.dropFirst().first == first else { return false }
        return restarted || frames.allSatisfy { $0 == first }
    }

    private static func pairedQuestions(prefix: String, lead: String, noun: String,
                                        announced: Bool, sentences: [String]) -> String? {
        guard ["questions", "things"].contains(noun), sentences.count == 2,
              sentences[0].last == "?" else { return nil }
        let closing = sentences[1]
        let clarifying = !matches(clarificationLead, in: lead).isEmpty && !matches(confirmation, in: closing).isEmpty
        let announcedQuestions = announced && noun == "questions" &&
            (!matches(confirmation, in: closing).isEmpty || !matches(confirmRequest, in: closing).isEmpty)
        guard clarifying || announcedQuestions else { return nil }

        let parts = split(on: contrastTransition, in: sentences[0])
        guard parts.count == 2,
              clarifying || (!matches(questionLead, in: parts[0]).isEmpty &&
                            !matches(contrastRequest, in: parts[1]).isEmpty),
              let list = render(prefix: prefix, items: parts) else { return nil }
        return list + "\n\n" + closing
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
