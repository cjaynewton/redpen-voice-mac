// From the repository root, with Xcode selected:
//   export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
//   check_dir=$(mktemp -d)
//   xcrun swiftc -target "$(uname -m)-apple-macosx26.0" -emit-library -static \
//     -emit-module -emit-module-path "$check_dir/VoiceCore.swiftmodule" \
//     -module-name VoiceCore Sources/VoiceCore/{Meaning,TextShape,Fillers}.swift -o "$check_dir/libVoiceCore.a"
//   xcrun swiftc -target "$(uname -m)-apple-macosx26.0" -I "$check_dir" -L "$check_dir" -lVoiceCore \
//     -plugin-path "$DEVELOPER_DIR/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins" \
//     tools/format-check.swift Sources/RedpenVoice/Cleanup.swift -o "$check_dir/format-check"
//   "$check_dir/format-check" > "$check_dir/results.txt"
// Optionally pass the notes directory, then --fallback-report followed by an absolute local HTML path.
// The opt-in HTML contains final path 2 text. The console always contains only check results.
// A failed or unexercised bar exits 1.
import Foundation
import NaturalLanguage
import VoiceCore

// Allowlist fixed production diagnostics. Never forward log text or Apple errors.
@MainActor
enum Log {

    nonisolated static func note(_ message: String) {
        let label: String
        switch message {
        case "cleanup: too short": label = "too-short"
        case "cleanup: model unavailable": label = "unavailable"
        case "cleanup: model refused": label = "refused-or-error"
        case "cleanup: rejected word count": label = "word-count-rejected"
        case "cleanup: rejected model list": label = "list-rejected"
        case "cleanup: paragraph-rejected": label = "paragraph-rejected"
        case "cleanup: rules fallback": label = "rules-fallback"
        case _ where message.hasPrefix("cleanup: rejected tidy ("): label = "tidy-rejected"
        case _ where message.hasPrefix("cleanup: rejected shape ("): label = "shape-rejected"
        default: return
        }
        // Cleanup runs sequentially in this executable, and returns before events are read.
        _ = eventsLock.withLock { recordedEvents.insert(label) }
    }

    private nonisolated static let eventsLock = NSLock()
    private nonisolated(unsafe) static var recordedEvents: Set<String> = []

    static func take() -> Set<String> {
        eventsLock.withLock {
            let result = recordedEvents
            recordedEvents.removeAll()
            return result
        }
    }
}

private struct Sample: Decodable {
    let id: String
    let raw: String

    private enum CodingKeys: String, CodingKey { case id, raw }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let number = try? values.decode(Int.self, forKey: .id) {
            id = String(number)
        } else {
            id = try values.decode(String.self, forKey: .id)
        }
        raw = try values.decode(String.self, forKey: .raw)
    }
}

private struct Target: Decodable { let t: String }

private func matches(_ pattern: String, in input: String) -> [Range<String.Index>] {
    let regex = try! NSRegularExpression(pattern: pattern)
    return regex.matches(in: input, range: NSRange(input.startIndex..., in: input))
        .compactMap { Range($0.range, in: input) }
}

private let cardinals = [
    "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
    "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
    "twenty"
]
private let ordinals = ["first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth"]
private let otherNumbers = [
    "thirty": "30", "forty": "40", "fifty": "50", "sixty": "60", "seventy": "70", "eighty": "80", "ninety": "90",
    "hundred": "100", "thousand": "1000", "million": "1000000", "billion": "1000000000", "half": "0.5"
]
private let weekdays: Set<String> = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
private let negatives: Set<String> = ["no", "not", "never", "none", "nothing", "nobody", "neither", "nor", "without", "nowhere", "cannot"]
private let correctionCues = [["actually"], ["no", "wait"], ["i", "mean"], ["sorry"], ["scratch", "that"], ["or", "rather"]]
private let marker = #"^\h*(?:\p{N}+[.)]|\(\p{N}+\)|[-*+•▪◦‣\u2013])\h+"#

private func words(_ input: String) -> [String] {
    let s = input.lowercased().replacingOccurrences(of: "’", with: "'")
        .replacingOccurrences(of: #"(\d)\h*([ap])\.?m\b\.?"#, with: "$1$2m", options: .regularExpression)
        .replacingOccurrences(of: "−", with: "-")
    return matches(#"-?\d+(?:[.:,/-]\d+)*(?:[a-z]+)?|\p{L}+(?:'\p{L}+)*"#, in: s).map { String(s[$0]) }
}

private func number(_ word: String) -> String? {
    if let i = cardinals.firstIndex(of: word) { return String(i) }
    if let i = ordinals.firstIndex(of: word) { return "ordinal-\(i + 1)" }
    if word.first?.isNumber == true || (word.first == "-" && word.dropFirst().first?.isNumber == true) {
        return word.replacingOccurrences(of: ",", with: "")
    }
    return otherNumbers[word]
}

private func value(_ word: String) -> String? {
    number(word) ?? (weekdays.contains(word) ? word : nil)
}

private func canonical(_ word: String) -> String { number(word) ?? word }

private struct Layout {
    struct Item {
        let marker: String
        let length: Int
        let tokens: Range<Int>
        let gapBefore: Bool
        let gapAfter: Bool
    }

    var tokens: [String] = []
    var groups: [[Item]] = []
    var breaks: [Int] = []
    var greeting: [String]?

    init(_ input: String) {
        let lines = input.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines)
        let blank = lines.map { $0.trimmingCharacters(in: .whitespaces).isEmpty }
        var inList = false
        for (i, line) in lines.enumerated() where !blank[i] {
            let before = i == 0 || blank[i - 1]
            let after = i == lines.count - 1 || blank[i + 1]
            let start = tokens.count
            if before && start > 0 { breaks.append(start) }
            if let prefix = matches(marker, in: line).first {
                tokens += words(String(line[prefix.upperBound...]))
                if !inList { groups.append([]) }
                groups[groups.count - 1].append(Item(marker: line[prefix].trimmingCharacters(in: .whitespaces),
                    length: line.trimmingCharacters(in: .whitespaces).count, tokens: start..<tokens.count, gapBefore: before, gapAfter: after))
                inList = true
            } else {
                let lineWords = words(line)
                tokens += lineWords
                if start == 0, lineWords.count >= 2, after,
                   !matches(#"(?i)^\s*(?:hi|hey|hello|dear)\s+\p{L}+(?:['’-]\p{L}+)*(?:\s+\p{L}+(?:['’-]\p{L}+)*)?[,]?\s*$"#, in: line).isEmpty {
                    greeting = lineWords
                }
                inList = false
            }
        }
    }
}

private func flatten(_ target: String) -> String {
    // Convert each literal list marker to a spoken counter at the same item start.
    // This is a reconstruction: the approved target already supplies item boundaries.
    // Target punctuation remains, but line breaks, indentation and gaps do not.
    let lines = target.components(separatedBy: .newlines).map { line -> String in
        guard let prefix = matches(marker, in: line).first,
              let count = words(String(line[prefix])).first, Int(count) != nil else { return line }
        return "number \(count), " + line[prefix.upperBound...]
    }
    return lines.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

// Monotonic word alignment lets formatting checks compare boundaries despite removed fillers.
private func alignment(_ left: [String], _ right: [String]) -> [(Int, Int)] {
    let a = left.map(canonical), b = right.map(canonical)
    var lengths = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
    for i in a.indices.reversed() {
        for j in b.indices.reversed() {
            lengths[i][j] = a[i] == b[j] ? 1 + lengths[i + 1][j + 1] : max(lengths[i + 1][j], lengths[i][j + 1])
        }
    }
    var pairs: [(Int, Int)] = []
    var i = 0, j = 0
    while i < a.count && j < b.count {
        if a[i] == b[j] { pairs.append((i, j)); i += 1; j += 1 }
        else if lengths[i + 1][j] >= lengths[i][j + 1] { i += 1 }
        else { j += 1 }
    }
    return pairs
}

private func listMatches(_ actual: Layout, _ target: Layout, _ pairs: [(Int, Int)]) -> Bool {
    guard actual.groups.map(\.count) == target.groups.map(\.count) else { return false }
    return zip(actual.groups.flatMap { $0 }, target.groups.flatMap { $0 }).allSatisfy { a, b in
        guard a.marker == b.marker else { return false }
        // Shared words must fall on the same side of both boundaries, and every item needs a shared word.
        let relevant = pairs.filter { a.tokens.contains($0.0) || b.tokens.contains($0.1) }
        return !relevant.isEmpty && relevant.allSatisfy { a.tokens.contains($0.0) && b.tokens.contains($0.1) }
    }
}

private func listSpacingMatches(_ output: Layout) -> Bool {
    output.groups.allSatisfy { items in
        guard items.first?.gapBefore == true, items.last?.gapAfter == true else { return false }
        let needsGaps = items.contains { $0.length > 90 }
        return items.dropFirst().allSatisfy { $0.gapBefore == needsGaps }
    }
}

private func paragraphsMatch(_ actual: Layout, _ target: String, _ expected: Layout, _ pairs: [(Int, Int)]) -> Bool {
    guard !expected.breaks.isEmpty, actual.breaks.count == expected.breaks.count else { return false }
    let tokenizer = NLTokenizer(unit: .sentence)
    tokenizer.string = target
    tokenizer.setLanguage(.english)
    let ends = tokenizer.tokens(for: target.startIndex..<target.endIndex).map {
        words(String(target[..<$0.upperBound])).count
    }
    func sentence(_ position: Int) -> Int { ends.prefix(while: { $0 <= position }).count }
    return zip(actual.breaks, expected.breaks).allSatisfy { boundary, expectedBoundary in
        guard let previous = pairs.last(where: { $0.0 < boundary }),
              let next = pairs.first(where: { $0.0 >= boundary }) else { return false }
        let expectedSentence = sentence(expectedBoundary)
        return abs(sentence(previous.1 + 1) - expectedSentence) <= 1 &&
            abs(sentence(next.1) - expectedSentence) <= 1
    }
}

private struct Evidence {
    let tokens: [String]
    let cues: [Range<Int>]

    init(_ tokens: [String]) {
        self.tokens = tokens
        cues = tokens.indices.flatMap { i in
            correctionCues.compactMap { cue in
                tokens.dropFirst(i).starts(with: cue) ? i..<(i + cue.count) : nil
            }
        }
    }

    var corrections: [(old: Int, new: Int)] {
        cues.compactMap { cue in
            let preceding = tokens.indices.prefix(cue.lowerBound).suffix(3)
            let following = tokens.indices.dropFirst(cue.upperBound).prefix(4)
            guard let old = preceding.last(where: { value(tokens[$0]) != nil }),
                  let new = following.first(where: { value(tokens[$0]) != nil }),
                  weekdays.contains(tokens[old]) == weekdays.contains(tokens[new]),
                  value(tokens[old]) != value(tokens[new]) else { return nil }
            return (old, new)
        }
    }

    func listCounters(_ groups: [[Layout.Item]]) -> Set<Int>? {
        var searchStart = 0
        var consumed: Set<Int> = []
        for group in groups {
            let count = group.count
            guard count >= 2, group.map(\.marker) == (1...count).map({ "\($0)." }) else { return nil }
            var next = searchStart
            var explicit: [Int] = []
            for ordinal in 1...count {
                guard let index = tokens.indices.dropFirst(next).first(where: { i in
                    number(tokens[i]) == "ordinal-\(ordinal)" ||
                    (i > next && tokens[i - 1] == "number" && number(tokens[i]) == String(ordinal))
                }) else { break }
                explicit.append(index)
                next = index + 1
            }
            if explicit.count == count {
                for (offset, index) in explicit.enumerated() {
                    let echo = index + 1
                    if tokens.indices.contains(echo), number(tokens[index]) == "ordinal-\(offset + 1)",
                       number(tokens[echo]) == String(offset + 1) {
                        consumed.insert(echo)
                    }
                }
                consumed.formUnion(explicit)
                searchStart = next
            } else if let intro = tokens.indices.dropFirst(searchStart).first(where: { i in
                number(tokens[i]) == String(count) && !corrections.contains { $0.old == i } &&
                    tokens.dropFirst(i + 1).prefix(3).contains { ["things", "items", "points", "steps"].contains($0) }
            }) {
                consumed.insert(intro)
                searchStart = intro + 1
            } else {
                return nil
            }
        }
        return consumed
    }
}

private func keptValues(_ source: [String], _ candidate: [String], canOmit: Set<Int>,
                        extract: (String) -> String?) -> Bool {
    // Track every reachable prefix. Matching the first of two equal values greedily
    // would misgrade a later occurrence that has to be preserved.
    let expected = candidate.compactMap(extract)
    var prefixes: Set<Int> = [0]
    for (i, token) in source.enumerated() {
        guard let value = extract(token) else { continue }
        let matched = prefixes.compactMap { p in p < expected.count && expected[p] == value ? p + 1 : nil }
        prefixes = canOmit.contains(i) ? prefixes.union(matched) : Set(matched)
    }
    return prefixes.contains(expected.count)
}

private struct Check {
    let name: String
    let pass: Bool
}

private func safety(_ input: Layout, _ output: Layout) -> [Check] {
    let source = Evidence(input.tokens)
    let counters = source.listCounters(output.groups)
    let omissions = Set(source.corrections.map(\.old)).union(counters ?? [])
    let repeats = input.tokens.indices.dropFirst().filter { input.tokens[$0] == "no" && input.tokens[$0 - 1] == "no" }
    // "No wait" is removable only when it introduces an identified replacement value.
    let correctionNegations = source.cues.filter { cue in
        input.tokens[cue].elementsEqual(["no", "wait"]) && source.corrections.contains {
            $0.old < cue.lowerBound && $0.new >= cue.upperBound && $0.new < cue.upperBound + 4
        }
    }.map(\.lowerBound)
    let allowedNegationOmissions = Set(repeats + correctionNegations)
    func negation(_ word: String) -> String? { negatives.contains(word) || word.hasSuffix("n't") ? word : nil }

    var available = Dictionary(input.tokens.map { (canonical($0), 1) }, uniquingKeysWith: +)
    let spoken = output.tokens.allSatisfy { token in
        let word = canonical(token)
        available[word, default: 0] -= 1
        return available[word, default: 0] >= 0
    }
    let sourceWords = input.tokens.map(canonical)
    var nextWord = sourceWords.startIndex
    let inOrder = output.tokens.allSatisfy { token in
        guard let found = sourceWords[nextWord...].firstIndex(of: canonical(token)) else { return false }
        nextWord = found + 1
        return true
    }
    return [
        Check(name: "no-added-words", pass: spoken),
        Check(name: "spoken-word-order", pass: inOrder),
        Check(name: "protected-numbers", pass: keptValues(input.tokens, output.tokens, canOmit: omissions, extract: number)),
        Check(name: "protected-negations", pass: keptValues(input.tokens, output.tokens, canOmit: allowedNegationOmissions, extract: negation)),
        Check(name: "licensed-lists", pass: counters != nil)
    ]
}

private func structure(_ input: Layout, _ output: Layout, _ target: Layout, targetText: String,
                       checkParagraphs: Bool) -> [Check] {
    let pairs = alignment(output.tokens, target.tokens)
    let source = Evidence(input.tokens)
    let actual = Evidence(output.tokens)
    let expected = Evidence(target.tokens)
    var checks = [
        Check(name: "target-lists", pass: listMatches(output, target, pairs)),
        Check(name: "list-spacing", pass: listSpacingMatches(output)),
        Check(name: "target-greeting", pass: output.greeting == target.greeting)
    ]
    let corrected = Set(source.corrections.flatMap { [source.tokens[$0.old], source.tokens[$0.new]] }.compactMap(value))
    if !corrected.isEmpty {
        func values(_ evidence: Evidence) -> [String] { evidence.tokens.compactMap(value).filter(corrected.contains) }
        checks.append(Check(name: "target-corrected-values", pass: values(actual) == values(expected)))
    }
    if checkParagraphs {
        checks.append(Check(name: "target-paragraph-count-and-position",
            pass: paragraphsMatch(output, targetText, target, pairs)))
    }
    return checks
}

private func escapeHTML(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&#39;")
}

private func writeFallbackReport(_ rows: [(String, String)], to path: String) throws {
    let destination = URL(fileURLWithPath: path)
    let temporary = destination.deletingLastPathComponent().appendingPathComponent(".format-fallback-\(UUID().uuidString)")
    let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
    guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? FileManager.default.removeItem(at: temporary) }
    guard fchmod(descriptor, mode_t(0o600)) == 0 else { throw CocoaError(.fileWriteUnknown) }

    let sections = rows.map { id, output in
        "<section><h2>\(escapeHTML(id))</h2><pre>\(escapeHTML(output))</pre></section>"
    }.joined(separator: "\n")
    let html = """
    <!doctype html>
    <html lang="en">
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Voice rules fallback</title>
    <style>
      body { max-width: 48rem; margin: 2rem auto; padding: 0 1rem; font-family: system-ui, sans-serif; }
      pre { font: inherit; white-space: pre-wrap; overflow-wrap: anywhere; }
    </style>
    <h1>Voice rules fallback</h1>
    \(rows.isEmpty ? "<p>No samples used rules fallback.</p>" : sections)
    </html>
    """
    try file.write(contentsOf: Data(html.utf8))
    try file.close()
    guard rename(temporary.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
}

@main
struct FormatCheck {
    @MainActor
    static func main() async {
        var args = Array(CommandLine.arguments.dropFirst())
        var reportPath: String?
        if args.count >= 2, args[args.count - 2] == "--fallback-report" {
            reportPath = args.removeLast()
            args.removeLast()
        }
        let defaultDirectory = NSString(string: "~/Developer/Redpen-Suite/Voice/notes/format-lockin-2026-11-18").expandingTildeInPath
        let directory = URL(fileURLWithPath: args.first ?? defaultDirectory)
        guard args.count <= 1, args.first?.hasPrefix("--") != true,
              reportPath?.hasPrefix("/") != false,
              let samples = try? JSONDecoder().decode([Sample].self, from: Data(contentsOf: directory.appendingPathComponent("samples.json"))),
              let targets = try? JSONDecoder().decode([String: Target].self, from: Data(contentsOf: directory.appendingPathComponent("targets.json"))),
              samples.count == 19, targets.count == 19,
              Set(samples.map(\.id)) == Set(targets.keys),
              samples.allSatisfy({ $0.id.range(of: #"^(?:[0-9]+|w[0-9]+)$"#, options: .regularExpression) != nil }) else {
            print("fixtures FAIL")
            exit(2)
        }

        var allPassed = true
        var fallbackRows: [(String, String)] = []
        func breakPositions(_ layout: Layout, _ expected: Layout) -> [String] {
            func positions(_ layout: Layout) -> String { layout.breaks.map(String.init).joined(separator: ",") }
            return ["actual-break-word-offsets=[\(positions(layout))]", "target-break-word-offsets=[\(positions(expected))]"]
        }
        func report(_ id: String, _ path: String, _ checks: [Check], gate: Bool = true, diagnostics: [String] = []) {
            let passed = checks.allSatisfy(\.pass)
            if gate { allPassed = allPassed && passed }
            let result = checks.map { "\($0.name)=\($0.pass ? "PASS" : "FAIL")" }.joined(separator: " ")
            print("\(id) \(path) \(passed ? "PASS" : "FAIL") \(result) " + diagnostics.joined(separator: " "))
            fflush(stdout)
        }

        for sample in samples {
            let id = sample.id
            let raw = Layout(sample.raw)
            let targetText = targets[id]!.t
            let target = Layout(targetText)
            let longProse = sample.raw.split(whereSeparator: \.isWhitespace).count > 120 && target.groups.isEmpty
            report(id, "approved-safety-reference", safety(raw, target), gate: false)
            let available = Cleanup.isAvailable
            let cleaned = await Cleanup.run(sample.raw)
            let events = Log.take()
            let production = Layout(cleaned ?? sample.raw)
            let path: String
            if let cleaned {
                path = events.contains("rules-fallback") ? "path-2-rules" : "path-1-apple"
                if reportPath != nil, path == "path-2-rules" { fallbackRows.append((id, cleaned)) }
            } else {
                path = "path-3-raw"
            }
            let paragraphPass = !longProse || paragraphsMatch(production, targetText, target, alignment(production.tokens, target.tokens))
            let diagnostic = [path] + events.sorted() + (paragraphPass ? [] : breakPositions(production, target))
            report(id, "production", [Check(name: "apple-available", pass: available)] + safety(raw, production) +
                structure(raw, production, target, targetText: targetText, checkParagraphs: longProse),
                diagnostics: diagnostic)

            if longProse && available && !paragraphPass {
                let proposed = await Cleanup.paragraphs(sample.raw)
                let proposalEvents = Log.take()
                let layout = Layout(proposed)
                let proposalPass = paragraphsMatch(layout, targetText, target, alignment(layout.tokens, target.tokens))
                report(id, "production-paragraphs-on-raw", [
                    Check(name: "only-layout-changed", pass: Meaning.acceptsParagraphBreaks(sample.raw, proposed)),
                    Check(name: "target-paragraph-count-and-position", pass: proposalPass)
                ], gate: false, diagnostics: proposalEvents.sorted() + (proposalPass ? [] : breakPositions(layout, target)))
            }

            let shapedRaw = Layout(TextShape.apply(sample.raw))
            report(id, "rules-raw", safety(raw, shapedRaw) +
                structure(raw, shapedRaw, target, targetText: targetText, checkParagraphs: false))

            let flattened = flatten(targetText)
            let reconstructed = Layout(flattened)
            let shapedTarget = Layout(TextShape.apply(flattened))
            report(id, "rules-target-spoken-counters", safety(reconstructed, shapedTarget) +
                structure(reconstructed, shapedTarget, target, targetText: targetText, checkParagraphs: false))
        }
        if let reportPath {
            do {
                try writeFallbackReport(fallbackRows, to: reportPath)
                print("fallback-report PASS")
            } catch {
                allPassed = false
                print("fallback-report FAIL")
            }
        }
        print("summary 19 \(allPassed ? "PASS" : "FAIL")")
        exit(allPassed ? 0 : 1)
    }
}
