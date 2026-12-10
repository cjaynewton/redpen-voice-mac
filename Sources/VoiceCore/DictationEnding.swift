import Foundation

/// Where a finished dictation's words go (D-965, Oct 30 2026). The text box the cursor is in when it finishes takes
/// them, whichever app (D-1297), unless Voice saw some of them sent (D-998, narrowed to a send it saw by D-1603). Not
/// in a text box (a web page, a video, a control): nothing is typed there, and the words wait for the next click into
/// one. This replaced sending the words back to the box you started in.
public enum DictationEnding {
    public enum Plan: Equatable, Sendable {
        /// Still in the box Voice typed into, and it reads exactly as Voice left it: the ending goes in there
        /// (drafts swapped for the checked text, or the rest after the pieces already typed).
        case inPlace
        /// Moved away, and the first box reads exactly as Voice left it: Voice's words come back out of it, and the
        /// whole checked dictation goes where you are.
        case takeBackThenDeliver
        /// The whole checked dictation goes where you are. Any early words in a changed or unconfirmed first box
        /// stay there, because taking them back is unsafe (D-1297).
        case deliver
        /// Words of this dictation were sent, and Voice saw the send (D-998, narrowed by D-1603). Nothing more
        /// is typed anywhere, so a sent message never repeats in the next chat. Paste last has the checked text.
        case keep
    }

    /// `typedInStartBox`: words of this dictation were typed into the box you started in while you talked.
    /// `startBoxAsLeft`: that box still reads exactly as Voice left it (same window and conversation, the text Voice
    /// expects, no key of yours typed in it). A key or click elsewhere doesn't change it; an edit or a send does.
    /// `inStartBox`: it is the focused box in the app in front now.
    public static func plan(typedInStartBox: Bool, startBoxAsLeft: Bool, inStartBox: Bool, sent: Bool = false) -> Plan {
        guard typedInStartBox else { return .deliver }
        guard !sent else { return .keep }
        guard startBoxAsLeft else { return .deliver }
        return inStartBox ? .inPlace : .takeBackThenDeliver
    }

    /// An insertion Voice attempted but did not confirm. This is separate from confirmed draft runs.
    public struct LateDraft {
        public let before: String
        public let range: NSRange
        public let text: String
        public let exactPostedPrefix: Bool
        public init(before: String, range: NSRange, text: String, postedUTF16: Int? = nil) {
            self.before = before; self.range = range
            exactPostedPrefix = postedUTF16 != nil
            if let count = postedUTF16 {
                let units = Array(text.utf16.prefix(max(0, count)))
                let prefix = String(decoding: units, as: UTF16.self)
                // A split surrogate or invalid count cannot become proof of an insertion.
                self.text = count > 0 && count <= text.utf16.count && prefix.utf16.elementsEqual(units) ? prefix : ""
            } else { self.text = text }
        }
    }

    /// Adopt the complete attempted AX insertion or exactly the recorded posted-key prefix, at its recorded place.
    /// Surrounding text and the draft's contents are literal matches. Only the inserted joining whitespace may
    /// vary. The returned text is the editor's actual inserted suffix, so replacement never deletes by a guess.
    public static func reconcileLateDraft(_ draft: LateDraft, confirmedDrafts: String, start: BoxPrint, now: BoxPrint,
                                          actual: String?, cursor: NSRange?, sameElement: Bool, sameWindow: Bool,
                                          userEdited: Bool, inStartBox: Bool, observedSend: Bool = false, allowUnfocused: Bool = false) -> (box: BoxPrint, text: String)? {
        // Compare UTF-16 literally too: normalization of letters outside the join isn't a whitespace change.
        func exact(_ a: String, _ b: String) -> Bool { a.utf16.elementsEqual(b.utf16) }
        guard (inStartBox || allowUnfocused), sameElement, sameWindow, !userEdited,
              let actual,
              !wasSent(start: start, now: now, value: actual, observedSend: observedSend),
              BoxMatch.same(start: start, now: now, nowText: start.text, sameElement: sameElement,
                            sameWindow: sameWindow),
              start.text.map({ exact($0, draft.before) }) == true, draft.range.length == 0, draft.range.location >= 0,
              draft.range.location <= draft.before.utf16.count else { return nil }
        let before = draft.before as NSString, value = actual as NSString
        let prefix = before.substring(to: draft.range.location)
        let suffix = before.substring(from: draft.range.location)
        let added = value.length - before.length
        guard added > 0, exact(value.substring(to: draft.range.location), prefix),
              exact(value.substring(from: draft.range.location + added), suffix) else { return nil }
        let inserted = value.substring(with: NSRange(location: draft.range.location, length: added))
        if draft.exactPostedPrefix {
            guard !draft.text.isEmpty, exact(inserted, draft.text) else { return nil }
        } else {
            let words = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty, exact(inserted.trimmingCharacters(in: .whitespacesAndNewlines), words) else { return nil }
        }
        // Whitespace may collapse or grow at a join, but a required word boundary cannot disappear.
        if !prefix.isEmpty, prefix.last?.isWhitespace != true, draft.text.first?.isWhitespace == true,
           inserted.first?.isWhitespace != true { return nil }
        if !suffix.isEmpty, suffix.first?.isWhitespace != true, draft.text.last?.isWhitespace == true,
           inserted.last?.isWhitespace != true { return nil }
        let end = NSRange(location: draft.range.location + added, length: 0)
        guard (!inStartBox && allowUnfocused) || cursor == end,
              DraftReplacement(expectedBox: actual, actual: actual, cursor: end,
                               draft: confirmedDrafts + inserted, replacement: "") != nil else { return nil }
        var box = start
        guard box.recordEdit(before: draft.before, range: draft.range, replacement: inserted),
              box.text.map({ exact($0, actual) }) == true else { return nil }
        return (box, inserted)
    }

    /// The wide test, for Voice's own typing INTO the first box only: resuming drafts there after a click, adopting a
    /// late draft there, taking words back out of it. It never decides whether the finished words land (D-1603):
    /// that is `sendSeen`. Besides a send Voice saw it counts another conversation in a reused composer, an emptied
    /// box and a box that is gone, because typing drafts into any of those would be typing into the wrong message.
    /// With a URL, a window-title change alone is not a chat switch. A box that is still there but unreadable
    /// (Voice's own fix unconfirmed) is not a send.
    public static func wasSent(start: BoxPrint, now: BoxPrint, value: String?, observedSend: Bool = false, boxGone: Bool = false) -> Bool {
        observedSend || start.url != now.url || (start.url == nil && start.title != now.title) || (value == nil && boxGone) || looksSent(value)
    }

    /// Whether a send holds the finished words back (D-1603, Nov 12 2026, narrowing D-1601, D-998 and D-1297): only
    /// one Voice saw, Enter or a held Enter going into the box this dictation's words were in (`observedSend`). What
    /// the box looks like is never a send: another conversation in the same box, a different title or address, a box
    /// that is gone, or the same conversation reading empty are inferences. They are taken here so a logged failure
    /// can be replayed with its facts, and they change nothing: the whole dictation goes where the cursor is.
    public static func sendSeen(start: BoxPrint, now: BoxPrint, value: String?, observedSend: Bool = false) -> Bool {
        observedSend
    }

    /// The same web address, or with no address the same window title.
    public static func sameConversation(start: BoxPrint, now: BoxPrint) -> Bool {
        sameConversation(start: start, title: now.title, url: now.url)
    }

    public static func sameConversation(start: BoxPrint, title: String?, url: String?) -> Bool {
        start.url == url && (start.url != nil || start.title == title)
    }

    /// A dictation whose start box couldn't be checked, with words typed early (D-1603, widening D-1565). It used to
    /// be kept for Paste last every time. Now only Enter seen going out while you talked keeps it. A box that reads
    /// empty is not a send seen. Otherwise the words land where the cursor is.
    public static func holdsUncheckedStart(typedEarly: Bool, enterSeen: Bool) -> Bool {
        typedEarly && enterSeen
    }

    public static let earlyWordsNote = "A few early words stayed on the other screen."

    /// The first box reads as sent: empty, or the one stray character some apps leave. An inference, used only by
    /// `wasSent` to keep Voice's own draft typing out of such a box. It never holds the finished words (D-1603).
    public static func looksSent(_ value: String?) -> Bool {
        guard let value else { return false }
        return value.trimmingCharacters(in: .whitespacesAndNewlines).count <= 1
    }

    /// The bar after a `.keep` ending (a send Voice saw). Sent with every word in: nothing to say, the checks only
    /// fixed spelling. Sent short of any word: say so, because the message went out without it. Quiet needs the same
    /// last word and no more words than were typed, so a dropped repeat ("I I think") can't hide a missing last word.
    public static let sentShortNote = "Sent before the last words. ⌃⌥V has them all"
    public static let changedNote = "Not typed again. ⌃⌥V has the checked words"
    /// Nothing of yours changed the box: Voice's own last fix couldn't be confirmed, so the checked words are very
    /// likely already there. Pointing at ⌃⌥V then pasted them a second time (Oct 31 2026, a box one character off).
    public static let unconfirmedNote = "Couldn't confirm the last fix. Check the box"
    public static func keptNote(sent: Bool, voiceUnsure: Bool = false, typed: String, checked: String) -> String? {
        if !sent, voiceUnsure { return unconfirmedNote }
        guard sent else { return changedNote }
        let words: (String) -> [String] = { t in
            t.split(whereSeparator: { $0.isWhitespace }).map { $0.lowercased().filter { $0.isLetter || $0.isNumber } }.filter { !$0.isEmpty }
        }
        let t = words(typed), c = words(checked)
        return c.count <= t.count && c.last == t.last ? nil : sentShortNote
    }

    /// Words waiting for a click wait this long. A new dictation ends the wait sooner; Paste last keeps them.
    public static let waitSeconds: TimeInterval = 600

    /// Show the prompt once. The words stay armed after the prompt goes away.
    public static let waitPromptSeconds: TimeInterval = 8
    public static let waitQuestion = "Click where your words go"
    public static let copyButton = "Copy"
    public static let throwAwayButton = "Throw away"
    public static let copiedNote = "Copied"
    public static let thrownAwayNote = "Not typed. ⌃⌥V still has them"

    /// Straight after a dictation: anything but a page, a control or Voice's own window takes the words now.
    public static func typesNow(kind: FocusKind, ownWindow: Bool) -> Bool { !ownWindow && kind != .notText }

    /// While words wait, a place that never takes them: Voice's own windows, a page or a control, and in a browser
    /// anything short of a real text box (a failed read on a page must never release the words).
    public static func waitRefuses(kind: FocusKind, inBrowser: Bool, ownWindow: Bool) -> Bool {
        ownWindow || kind == .notText || (kind == .unknown && inBrowser)
    }

    /// After a refusal or explicit Paste last, even a real text box needs a fresh click. A place AX cannot name
    /// always needs that click and a stable focus read, and never qualifies in a browser.
    public static func readyForWaitingWords(kind: FocusKind, inBrowser: Bool, ownWindow: Bool,
                                            requireFreshClick: Bool, clickedSince: Bool, settled: Bool) -> Bool {
        guard !requireFreshClick || clickedSince,
              !waitRefuses(kind: kind, inBrowser: inBrowser, ownWindow: ownWindow) else { return false }
        return kind == .text || (clickedSince && settled)
    }

    /// A click releases waiting words only while it is fresh: made after arming, still recent, no key pressed since.
    public static let waitClickSeconds: TimeInterval = 3
    public static func freshClick(_ clickAt: Double?, armedAt: Double, now: Double, keyDownAgo: Double) -> Double? {
        guard let clickAt, clickAt > armedAt,
              now - clickAt <= waitClickSeconds,
              now - keyDownAgo <= clickAt else { return nil }
        return clickAt
    }
}
