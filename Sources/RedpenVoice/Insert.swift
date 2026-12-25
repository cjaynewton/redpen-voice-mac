import AppKit
import ApplicationServices
import Carbon.HIToolbox
import VoiceCore

/// Puts text where the cursor is, in whatever app is in front, without touching the clipboard.
/// First through Accessibility (replace the selection, which is empty at a plain cursor), checked by reading the
/// cursor back; when an app says yes and does nothing, the text is typed instead, as key events.
enum Insert {
    typealias ExpectedEdit = (element: AXUIElement, before: String, range: NSRange, inserted: String, expected: String)

    /// `joining`: the dictation this text belongs to, when it is typed in pieces, so Take back removes all of it.
    @MainActor static func text(_ text: String, joining: Int? = nil, confirmed: Bool = false,
                                onExpectedEdit: ((ExpectedEdit) -> Void)? = nil, onAXAccepted: (() -> Void)? = nil,
                                while still: () async -> Bool = { true }) async -> Bool {
        typedSome = false; typedCount = 0; typedPadding = 0; unconfirmed = false; lastEdit = nil; draftAttempt = nil; observedInsertion = false
        guard !text.isEmpty else { return true }  // nothing to type; replacing the selection with "" would delete it
        guard EditBoundary.shared.begin() else { return false }
        var posting = true
        func endPosting() { if posting { posting = false; EditBoundary.shared.end() } }
        defer { endPosting() }
        guard !ownWindowInFront else { Log.note("insert: a Redpen Voice window is in front, not typed"); return false }
        dictation = joining
        defer { dictation = nil }
        let sys = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        let hasFocus = AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success
        guard await still(), hasFocus, let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            Log.note("insert: no focused element, not typed")
            return false
        }
        let el = focusedRef as! AXUIElement
        // The short listener wait yields. Its old focus snapshot must still name the current box.
        guard focusedElement().map({ CFEqual($0.0, el) }) == true else { return false }
        wakeElectron(el)
        // A whole dictation fits the sentence it lands in; pieces typed while you talk keep their exact text.
        let fitted = joining == nil ? fit(text, in: el) : text
        let padded = spaced(fitted, before: el)
        typedPadding = padded.utf16.count - fitted.utf16.count
        let oldValue = value(el), oldRange = selectedRange(el)
        let context = pasteContext(el)
        let expected = oldValue.flatMap { value in oldRange.flatMap { range -> String? in
            guard range.location <= value.utf16.count, range.length <= value.utf16.count - range.location else { return nil }
            return (value as NSString).replacingCharacters(in: range, with: padded)
        } }
        // Draft bookkeeping needs readable evidence, rather than a successful event post.
        if confirmed, expected == nil { Log.note("insert: draft target unreadable, not typed"); return false }
        if confirmed, let oldValue, let oldRange {
            draftAttempt = (el, .init(before: oldValue, range: oldRange, text: padded))
            if let expected { onExpectedEdit?((el, oldValue, oldRange, padded, expected)) }
        }
        func recordEdit(_ inserted: String) {
            guard let oldValue, let oldRange, oldRange.location <= oldValue.utf16.count,
                  oldRange.length <= oldValue.utf16.count - oldRange.location else { return }
            lastEdit = (el, oldValue, oldRange, inserted)
        }
        // An app where the Accessibility insert says yes and does nothing (T3 Code): after two misses in a row a
        // live piece skips the attempt, its two reads and its wait, and is typed directly (Nov 13 2026). A whole
        // dictation still tries it: that path has no wait to save.
        let app = focusedElement().map { axApp($0.1) }
        let typeDirectly = confirmed && app.map { axMemory.skips($0) } == true
        if !typeDirectly, let before = oldRange, AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute as CFString, padded as CFString) == .success {
            onAXAccepted?()
            if confirmed, let expected {
                unconfirmed = true  // an accepted AX edit may already be in the box when Escape interrupts the read
                endPosting()
                if await confirm(expected, in: el, while: still, attempts: 2) {
                    if let app { axMemory.landed(app) }
                    unconfirmed = false; recordEdit(padded); remember(padded, in: el, context: context, before: oldValue, range: oldRange); return true
                }
                // An accepted edit can arrive late. Only fall back when neither text nor cursor changed.
                guard value(el) == oldValue, selectedRange(el) == oldRange else {
                    unconfirmed = true; Log.note("insert: draft AX edit not confirmed"); return false
                }
            }
            // Moved by the length of the text: it landed. Otherwise the app said yes and did nothing.
            if !confirmed, let after = selectedRange(el), after.location == before.location + (padded as NSString).length || after.location > before.location {
                if let app { axMemory.landed(app) }
                recordEdit(padded); remember(padded, in: el, context: context, before: oldValue, range: oldRange); return true
            }
            guard await still() else { return false }
            if !posting {
                guard EditBoundary.shared.begin() else { return false }
                posting = true
            }
            Log.note("insert: accessibility accepted but cursor did not move, typing")
            if let app, axMemory.missed(app) {
                Log.note("insert: accessibility insert does nothing in this app (pid \(app.pid)), live pieces are typed directly from now on")
            }
        }
        // Focus can move between the check and here: never type into a page or a video.
        guard Self.canTypeAtFocus else { Log.note("insert: focus left the text box, not typed"); return false }
        let before = joining == nil ? value(el) : nil
        let safe: () async -> Bool = {
            guard await still() else { return false }
            return focusedElement().map { CFEqual($0.0, el) } == true
        }
        let ok = await type(padded, while: safe)
        // Even a cancelled/partial post keeps exactly its posted prefix for guarded discard recovery.
        if confirmed, typedSome, let oldValue, let oldRange {
            draftAttempt = (el, .init(before: oldValue, range: oldRange,
                text: padded, postedUTF16: typedCount))
        }
        endPosting()
        if confirmed, let expected {
            let landed = ok ? await confirm(expected, in: el, while: still) : false
            if landed { unconfirmed = false; recordEdit(padded); remember(padded, in: el, context: context, before: oldValue, range: oldRange) }
            else { unconfirmed = true; Log.note("insert: draft typing not confirmed") }
            return landed
        }
        if ok { recordEdit(padded); remember(padded, in: el, context: context, before: oldValue, range: oldRange) }
        else if typedSome { recordEdit(String(decoding: padded.utf16.prefix(typedCount), as: UTF16.self)) }
        // A whole dictation in a box that says what it holds, and the box hasn't changed a second later: it may not
        // have landed. Never pasted automatically (a busy app can still take the typing late, and then it would be
        // there twice): the caller says so and Control-Option-V pastes it (D-825).
        if ok, let before, !(await landed(in: el, before: before)) {
            unconfirmed = true
            Log.note("insert: typing not seen in the box after a second")
        }
        return ok
    }

    /// Apps where the Accessibility insert has done nothing twice in a row, for this run of Voice.
    static var axMemory = InsertMemory()
    /// The app a box belongs to: its process number and launch time, so a reused number starts clean.
    static func axApp(_ pid: pid_t) -> InsertMemory.App {
        .init(pid: Int(pid), launched: NSRunningApplication(processIdentifier: pid)?.launchDate?.timeIntervalSince1970 ?? 0)
    }

    /// A real click may finish the current chunk stream only at its proven insertion point.
    /// A same-box click that moves the caret or selects the user's words must stop instead.
    @MainActor static func canCompleteDraftAfterClick(in element: AXUIElement) -> Bool {
        guard let attempt = draftAttempt, CFEqual(attempt.element, element),
              let actual = value(element), let cursor = selectedRange(element) else { return false }
        let draft = attempt.draft
        let posted = typedSome ? DictationEnding.LateDraft(before: draft.before, range: draft.range,
            text: draft.text, postedUTF16: typedCount).text : draft.text
        guard !posted.isEmpty, draft.range.length == 0, draft.range.location >= 0,
              draft.range.location <= draft.before.utf16.count,
              cursor == NSRange(location: draft.range.location + posted.utf16.count, length: 0) else { return false }
        let expected = (draft.before as NSString).replacingCharacters(in: draft.range, with: posted)
        return FinishInBox.exact(expected, actual)
    }

    /// Read the complete expected value in the original focused box. Whitespace normalization is harmless;
    /// a changed word, cursor movement alone, or merely posting events cannot confirm a draft.
    @MainActor private static func confirm(_ expected: String, in element: AXUIElement, while still: () async -> Bool,
                                attempts: Int = 20) async -> Bool {
        await EditWait.confirm(attempts: attempts, while: still) {
            // Read-only AX work can itself block inside another app, even without a polling sleep.
            let read = await Task.detached(priority: .userInitiated) { () -> (focused: Bool, value: String?) in
                let focused = focusedElement().map { CFEqual($0.0, element) } == true
                return (focused, value(element))
            }.value
            if let actual = read.value, let attempt = draftAttempt, CFEqual(attempt.element, element),
               !FinishInBox.exact(attempt.draft.before, actual) { observedInsertion = true }
            guard read.focused else { return nil }
            return read.value.map { BoxText.same(expected, $0) } == true
        }
    }

    /// Replace only the known suffix, using the editor's actual length and checking what landed afterward.
    /// `proven`: `exactRange` is what is left of Voice's own unfinished edit (`FinishInBox.unfinished`).
    @MainActor static func replaceDraft(_ draft: String, with replacement: String, expectedBox: String,
                             in element: AXUIElement, exactRange: NSRange? = nil, proven: Bool = false,
                             while still: @escaping () async -> Bool) async -> Bool {
        lastEdit = nil
        guard EditBoundary.shared.begin() else { return false }
        var posting = true
        func endPosting() { if posting { posting = false; EditBoundary.shared.end() } }
        defer { endPosting() }
        guard await still(), let (now, _) = focusedElement(), CFEqual(now, element),
              let value = value(element), let cursor = selectedRange(element),
              let edit = DraftReplacement(expectedBox: expectedBox, actual: value, cursor: cursor,
                                          draft: draft, replacement: replacement, exactRange: exactRange, proven: proven) else { return false }
        let began = ProcessInfo.processInfo.systemUptime
        let count = ((value as NSString).substring(with: edit.range)).count
        let unchanged = edit.landed(value)
        let kept = edit.keptCharacters + (unchanged ? count : 0)
        Log.note("ending replace: kept=\(kept) deleted=\(unchanged ? 0 : count) retyped=\(unchanged ? 0 : edit.replacement.count)")
        StartTrace.note(.replacement, gesture: 0, count: kept, value: unchanged ? 0 : edit.replacement.count)
        if unchanged { return true }
        let safe: () async -> Bool = {
            guard await still() else { return false }
            return focusedElement().map { CFEqual($0.0, element) } == true
        }
        StartTrace.note(.replacementPost, gesture: 0)
        let deleted = await backspace(count, while: safe)
        let retyped = deleted == count ? (edit.replacement.isEmpty ? true : await type(edit.replacement, while: safe)) : false
        Log.note("ending replace post: elapsed_ms=\(Log.ms(ProcessInfo.processInfo.systemUptime - began)) deleted=\(deleted) retyped=\(retyped ? 1 : 0)")
        endPosting() // Return can now send, even if the following AX read takes seconds.
        var confirmed = retyped ? await confirm(edit.expected, in: element, while: still) : false
        // A key you pressed (Enter, say) stops the wait, not the edit. One direct read showing exactly the expected
        // text in the same focused box counts as landed.
        if retyped, !confirmed, focusedElement().map({ CFEqual($0.0, element) }) == true,
           let landedText = Insert.value(element), BoxText.same(edit.expected, landedText) {
            confirmed = true
            Log.note("ending replace confirm: exact box read after the wait stopped")
        }
        Log.note("ending replace confirm: elapsed_ms=\(Log.ms(ProcessInfo.processInfo.systemUptime - began)) confirmed=\(confirmed ? 1 : 0)")
        guard confirmed else {
            forgetLast()
            // Which step failed, in counts only (D-972): the 124 s dictation at 03:54 Oct 31 couldn't be told apart.
            let now: String = Insert.value(element).map { String($0.utf16.count) } ?? "unreadable"
            let want = edit.expected.utf16.count
            Log.note("draft: replacement not confirmed (deleted \(deleted) of \(count), retyped \(retyped), box \(now) of \(want) expected); the box is read before anything more is typed")
            return false
        }
        StartTrace.note(.replacementConfirmed, gesture: 0)
        lastEdit = (element, edit.before, edit.range, edit.replacement)
        forgetLast()
        return true
    }

    /// Move only the caret, then read both caret and box back before permitting a replacement.
    @MainActor static func positionAfter(_ range: NSRange, expected: String, in element: AXUIElement,
                                         while still: () async -> Bool) async -> Bool {
        guard await still(), canTypeAtFocus,
              focusedElement().map({ CFEqual($0.0, element) }) == true,
              value(element).map({ FinishInBox.exact(expected, $0) }) == true else { return false }
        var cursor = CFRange(location: NSMaxRange(range), length: 0)
        guard let value = AXValueCreate(.cfRange, &cursor),
              AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success,
              await still(), focusedElement().map({ CFEqual($0.0, element) }) == true,
              selectedRange(element) == NSRange(location: cursor.location, length: 0),
              Self.value(element).map({ FinishInBox.exact(expected, $0) }) == true else { return false }
        return true
    }

    /// One finishing attempt, followed by one paste only when two reads prove nothing arrived.
    /// Live drafts and uncertain replacements never use this fallback.
    /// D-1603: a box that won't say what it holds still takes the words, typed as keys. An attempt Voice couldn't
    /// confirm counts when one read shows exactly the text it was making. An attempt that stopped before any word
    /// arrived (two reads show the box as it was) runs once more where the cursor now is. Selected words are never
    /// replaced: the cursor goes to the end of the selection first, and the words go in after it.
    private(set) static var finishVerified = false
    private(set) static var finishUncertain = false

    @MainActor static func finishingText(_ words: String, joining: Int? = nil,
                                         while still: @escaping () -> Bool,
                                         retryFrom: (element: AXUIElement, before: String)? = nil) async -> Bool {
        finishVerified = false
        finishUncertain = false
        finishLeftNothing = false
        guard still(), canTypeAtFocus, let (element, pid) = focusedElement() else {
            finishLeftNothing = true
            Log.note("finish typing: not typed (no text box in focus, or a newer dictation)"); return false
        }
        let before = value(element), context = pasteContext(element)
        var range = selectedRange(element)
        let began = ProcessInfo.processInfo.systemUptime
        func sameTarget() -> Bool {
            still() && canTypeAtFocus && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
                && focusedElement().map({ CFEqual($0.0, element) && $0.1 == pid }) == true
                && pasteContext(element) == context
        }
        func quiet() -> Bool {
            let now = ProcessInfo.processInfo.systemUptime
            let elapsed = now - began
            let clicks = OwnWindowClicks.shared.snapshot()
            if clicks.userClickAt.map({ $0 >= began }) == true { return false }
            return [CGEventType.keyDown, .leftMouseDown, .rightMouseDown].allSatisfy {
                let ago = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0)
                if $0 == .keyDown, EnterSendTap.shared.held(at: ProcessInfo.processInfo.systemUptime - ago,
                                                          tolerance: DraftSafety.talkKeyTolerance) { return true }
                if ago >= elapsed { return true }
                return $0 != .keyDown && OwnWindowClicks.matches(now - ago,
                    times: $0 == .leftMouseDown ? clicks.left : clicks.right)
            }
        }
        func quietAfterListener() async -> Bool {
            let sample = await DraftSafety.resolveHardwareAsync(since: began) {
                let now = ProcessInfo.processInfo.systemUptime
                let clicks = OwnWindowClicks.shared.snapshot()
                return .init(now: now,
                    keyDownAgo: CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown),
                    leftClickAgo: CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .leftMouseDown),
                    rightClickAgo: CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .rightMouseDown),
                    talkKeyDownTimes: EnterSendTap.shared.heldTimes(since: began), typingKeyDownAt: nil,
                    ownLeftClickTimes: clicks.left, ownRightClickTimes: clicks.right, userClickAt: clicks.userClickAt)
            }
            return sample.failure(since: began) == nil
        }
        let guarded: () async -> Bool = {
            let quiet = await quietAfterListener()
            return sameTarget() && quiet
        }
        if let found = range, found.length > 0 {
            // Words you selected are never replaced (D-1603). The cursor goes to the end of the selection, read back.
            guard let before, await positionAfter(found, expected: before, in: element, while: { still() }) else {
                finishLeftNothing = true
                Log.note("finish typing: text is selected and the cursor couldn't be moved past it, not typed"); return false
            }
            range = FinishInBox.caretPastSelection(found)
            Log.note("finish typing: text was selected, the words go in after the selection")
        }
        // The first box may receive delayed keys even after both unchanged reads.
        // Check it up to the post, never after (the paste itself changes it).
        var lateChange = false
        func readyToRetry() -> Bool {
            guard let retryFrom else { return true }
            guard let original = value(retryFrom.element), FinishInBox.exact(original, retryFrom.before) else {
                lateChange = true
                return false
            }
            guard !lateChange, let before, let range, range.length == 0,
                  let actual = value(element), FinishInBox.exact(before, actual),
                  selectedRange(element) == range else { return false }
            return sameTarget() && quiet()
        }
        func pasteEnding() async -> Bool {
            let result = await paste(words, shape: joining == nil ? .whole : .append,
                                     beforePost: readyToRetry, while: { sameTarget() && quiet() })
            // Paste can refuse before reaching its post check (busy clipboard or changed focus).
            if !result.posted, retryFrom != nil { _ = readyToRetry() }
            finishLeftNothing = !result.posted && !lateChange
            finishVerified = result.landed
            finishUncertain = lateChange || (result.posted && !result.landed)
            return result.landed
        }
        // A second burst of 20-unit events can leave a prefix when another click
        // interrupts it. Only retry a multi-event whole ending as one guarded paste.
        if retryFrom != nil, joining == nil, words.utf16.count > 20 {
            try? await Task.sleep(for: .milliseconds(Int(FinishInBox.mouseSettle * 1000)))
            guard !Task.isCancelled, readyToRetry() else {
                finishLeftNothing = !lateChange
                finishUncertain = lateChange
                Log.note("finish typing: retry stopped before paste, original changed or unreadable \(lateChange)")
                return false
            }
            Log.note("finish typing: stable retry, one whole paste")
            return await pasteEnding()
        }
        // Submit the entire multiline string in one paste. Some editors handle a newline
        // in a Unicode key event as a send even though the event has no Return key code.
        if words.contains(where: \.isNewline) { return await pasteEnding() }
        // The box won't say what it holds or where its cursor is (some Electron and terminal boxes). Nothing can be
        // confirmed there, so the words are typed as keys, as a whole dictation always was before the confirmed ending.
        guard let before, range != nil else {
            Log.note("finish typing: the box can't be read, typing without a confirming read")
            var acceptedAX = false
            let ok = await text(words, joining: joining, onAXAccepted: { acceptedAX = true }, while: guarded)
            finishUncertain = unconfirmed || (!ok && (typedSome || acceptedAX))
            if !ok { finishLeftNothing = !finishUncertain }
            return ok
        }
        var sentEdit: ExpectedEdit?
        let ok = await text(words, joining: joining, confirmed: true, onExpectedEdit: { sentEdit = $0 }, while: guarded)
        if ok { finishVerified = true; return true }
        finishUncertain = observedInsertion || typedSome || unconfirmed
        let first = value(element)
        // Your key or click stops the confirming wait, not the typing already sent. One read of the same box
        // showing exactly the text being made counts as landed.
        func confirmRead(_ actual: String?) -> Bool {
            guard let edit = sentEdit, CFEqual(edit.element, element),
                  FinishInBox.landedOnRead(expected: edit.expected, actual: actual) else { return false }
            unconfirmed = false
            finishUncertain = false
            finishVerified = true
            // A later press owns its own undo record. Its predecessor can still confirm its History result.
            if still() {
                lastEdit = (edit.element, edit.before, edit.range, edit.inserted)
                dictation = joining
                remember(edit.inserted, in: element, context: context, before: edit.before, range: edit.range)
                dictation = nil
            }
            Log.note("finish typing: confirmed on a later read")
            return true
        }
        if confirmRead(first) { return true }
        if finishUncertain, sentEdit != nil {
            // Some editors apply the posted keys in batches. Read once more before classifying or retrying.
            try? await Task.sleep(for: .milliseconds(150))
            let later = value(element)
            if confirmRead(later) { return true }
            if let later, !FinishInBox.exact(before, later) { observedInsertion = true }
        }
        let pasteable = !observedInsertion && sameTarget() && quiet()
            && FinishInBox.mayPaste(before: before, first: first, settled: first, range: range,
                                    currentRange: selectedRange(element), sameTarget: true)
        if !pasteable {
            Log.note("finish typing: not confirmed, no paste yet (part arrived \(observedInsertion), same box \(sameTarget()), you typed or clicked \(!quiet()))")
        }
        // Part of the words arrived, or the box can't be read now: nothing more is typed on top.
        guard !observedInsertion, let first, FinishInBox.exact(before, first) else { return false }
        // Nothing has arrived so far. A second read after the box settles decides.
        try? await Task.sleep(for: .milliseconds(Int(FinishInBox.mouseSettle * 1000)))
        let settled = value(element)
        if confirmRead(settled) { return true }
        guard !Task.isCancelled, !observedInsertion, settled.map({ FinishInBox.exact(before, $0) }) == true else { return false }
        finishLeftNothing = true
        finishUncertain = false
        if pasteable, sameTarget(), quiet(),
           FinishInBox.mayPaste(before: before, first: first, settled: settled, range: range,
                                currentRange: selectedRange(element), sameTarget: true) {
            Log.note("insert: finishing box unchanged, trying one paste")
            return await pasteEnding()
        }
        // Your click or key stopped it, or the cursor moved, before any word arrived: once more where the cursor is.
        guard still(), FinishInBox.mayRetryAfterStop(before: before, first: first, settled: settled,
                                                    partArrived: observedInsertion, retried: retryFrom != nil) else { return false }
        Log.note("finish typing: stopped before any word arrived, trying once more where the cursor is")
        return await finishingText(words, joining: joining, while: still, retryFrom: (element, before))
    }

    /// After a finishing attempt that returned false: none of its words reached a box. It was refused before typing,
    /// or two reads show the box exactly as it was. False after a paste went out, or when part of the words arrived.
    private(set) static var finishLeftNothing = false
    /// True after the last insert when typing was sent but not seen in the box.
    private(set) static var unconfirmed = false
    /// Sticky within one insertion attempt. A partial arrival followed by a revert still vetoes a paste retry.
    private static var observedInsertion = false
    /// The exact edit just sent by Voice, for the starting box's expected text. Not arbitrary text read afterward.
    private(set) static var lastEdit: (element: AXUIElement, before: String, range: NSRange, replacement: String)?
    /// Attempted AX draft or exact posted-key prefix. Never a confirmed edit record.
    private(set) static var draftAttempt: (element: AXUIElement, draft: DictationEnding.LateDraft)?

    /// The box's text changed within a second of typing.
    @MainActor private static func landed(in el: AXUIElement, before: String) async -> Bool {
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(50))
            if let now = value(el), now != before { return true }
        }
        return false
    }

    // MARK: The backup way in (D-825)

    struct PasteResult {
        let landed: Bool
        let copied: Bool
        /// Command-V went out. False: the paste was refused or stopped before it, so nothing reached a box.
        var posted = false
    }

    /// How a paste fits the text around it. `exact`: as given (Paste last). `whole`: a whole dictation, fitted to the
    /// sentence and spaced as typing does. `append`: the rest of a long talk after its words already in the box
    /// (D-1023), spaced only. Both of those confirm as typing does, allowing for the box's own spacing.
    enum PasteShape { case exact, whole, append }

    /// Wait for shortcut keys to come up, post an isolated Command-V, then watch the original box.
    /// Restore the clipboard only after visible AX evidence. On failure the words stay for a manual paste.
    @MainActor
    static func paste(_ text: String, triggerKey: CGKeyCode? = nil, shape: PasteShape = .exact,
                      beforePost: () -> Bool = { true }, while still: () -> Bool = { true }) async -> PasteResult {
        guard still(), !text.isEmpty, !pasteBusy else { return PasteResult(landed: false, copied: false) }
        pasteInFlight = true
        defer { pasteInFlight = false; pasteQuietUntil = DispatchTime.now() + 1.5 }
        unconfirmed = false
        let target = ownWindowInFront || focus().kind == .notText ? nil : focusedElement()
        var text = text
        if let (element, _) = target, shape != .exact {
            wakeElectron(element)
            text = spaced(shape == .whole ? fit(text, in: element) : text, before: element)
        }
        guard let clipboard = PasteClipboardLoan(text) else { return PasteResult(landed: false, copied: false) }
        var posted = false
        var targetCheck: PasteTargetCheck?
        func failed(_ reason: String) -> PasteResult {
            let copied = clipboard.finish(confirmed: false) == .kept
            Log.note("paste: \(reason); clipboard \(copied ? "kept for Command-V" : "changed, left alone")")
            if let targetCheck { Log.note("paste target: \(targetCheck.fields)") }
            return PasteResult(landed: false, copied: copied, posted: posted)
        }
        guard let (element, pid) = target else { return failed("no text target") }
        let evidence = PasteEvidence(before: value(element), range: selectedRange(element), text: text, loose: shape != .exact)
        let context = pasteContext(element)
        var attempt = PasteAttempt(at: ProcessInfo.processInfo.systemUptime)
        // Read hardware only to wait. Never post modifier releases or change the user's physical key state.
        let modifierKeys = [kVK_Command, kVK_RightCommand, kVK_Control, kVK_RightControl,
                            kVK_Option, kVK_RightOption, kVK_Shift, kVK_RightShift, kVK_Function]
        while !Task.isCancelled {
            guard still() else { return failed("ownership changed") }
            let sameElement = focusedElement().map { $0.1 == pid && CFEqual($0.0, element) } ?? false
            let sameApp = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
            // Preserve short-circuiting: do not add AX reads when the target already changed.
            let currentContext = sameElement && sameApp ? pasteContext(element) : nil
            let currentValue = value(element), currentRange = selectedRange(element)
            let check = PasteTargetCheck(sameElement: sameElement, sameApp: sameApp,
                sameTitle: currentContext.map { $0.first == context.first },
                sameAddress: currentContext.map { Array($0.dropFirst()) == Array(context.dropFirst()) },
                sameValue: currentValue == evidence.before, sameSelection: currentRange == evidence.range,
                posted: attempt.postedAt != nil, landed: evidence.landed(value: currentValue, range: currentRange))
            targetCheck = check
            let keysDown = modifierKeys.contains { CGEventSource.keyState(.hidSystemState, key: CGKeyCode($0)) }
                || triggerKey.map { CGEventSource.keyState(.hidSystemState, key: $0) } == true
            let decision = attempt.next(at: ProcessInfo.processInfo.systemUptime, modifiersDown: keysDown,
                                        sameTarget: check.sameTarget, clipboardOwned: clipboard.ownsClipboard,
                                        landed: check.landed)
            switch decision {
            case .post:
                guard beforePost(), clipboard.ownsClipboard else { return failed("retry target or clipboard changed") }
                guard let pair = VoiceEvents.keyboardPair(key: vKey, flags: .maskCommand) else {
                    return failed("could not construct Command-V")
                }
                Log.note("paste: shortcut keys released, posting Command-V; value readable \(evidence.before != nil), cursor readable \(evidence.range != nil)")
                pair.down.post(tap: .cgSessionEventTap); pair.up.post(tap: .cgSessionEventTap)
                posted = true
            case .confirmed:
                if clipboard.finish(confirmed: true) == .restored { Log.note("clipboard: put back after confirmed paste") }
                else { Log.note("clipboard: something new was copied meanwhile, left as it is") }
                remember(text, in: element, context: context, before: evidence.before, range: evidence.range)
                return PasteResult(landed: true, copied: false, posted: true)
            case .failed(let reason): return failed(reason)
            case .wait: break
            }
            do { try await Task.sleep(for: .milliseconds(25)) }
            catch { return failed("cancelled") }
        }
        return failed("cancelled")
    }

    /// A delayed Return belongs to the field and document in which it was pressed.
    static func returnField() -> () -> Bool {
        guard let (element, pid) = focusedElement() else { return { false } }
        let context = pasteContext(element)
        return {
            focusedElement().map { $0.1 == pid && CFEqual($0.0, element) } == true &&
                pasteContext(element) == context
        }
    }

    /// A held Return is posted after the editor settles. Bind it to the actual complete
    /// words, field, document and caret at the ending, then recheck at the posting boundary.
    static func verifiedReturnTarget(_ checked: String) -> (() -> Bool)? {
        guard let (element, pid) = focusedElement(), let text = value(element), let caret = selectedRange(element),
              EnterSend.wordsAtCaret(checked, text: text, caret: caret) else { return nil }
        let context = pasteContext(element)
        return {
            focusedElement().map { $0.1 == pid && CFEqual($0.0, element) } == true &&
                pasteContext(element) == context && selectedRange(element) == caret &&
                value(element).map { FinishInBox.exact(text, $0) } == true
        }
    }

    /// A web app can reuse the focused element when switching conversations.
    private static func pasteContext(_ element: AXUIElement) -> [String] {
        func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
            var result: CFTypeRef?
            return AXUIElementCopyAttributeValue(el, name as CFString, &result) == .success ? result : nil
        }
        var title = ""
        if let window = attr(element, kAXWindowAttribute), CFGetTypeID(window) == AXUIElementGetTypeID() {
            title = attr(window as! AXUIElement, kAXTitleAttribute) as? String ?? ""
        }
        var node = element
        for _ in 0..<40 {
            if let url = attr(node, kAXURLAttribute) {
                return [title, (url as? URL)?.absoluteString ?? (url as? String) ?? ""]
            }
            guard let parent = attr(node, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            node = parent as! AXUIElement
        }
        return [title]
    }

    /// Refuse overlapping requests and allow a slow reader time before the next clipboard loan.
    static var pasteBusy: Bool { pasteInFlight || DispatchTime.now() < pasteQuietUntil }
    nonisolated(unsafe) private static var pasteInFlight = false
    nonisolated(unsafe) private static var pasteQuietUntil = DispatchTime(uptimeNanoseconds: 0)

    /// The key that gives "v" with Command held in the keyboard layout in use, so Command-V pastes on Dvorak, AZERTY
    /// and "Dvorak - QWERTY ⌘" (where Command keys follow QWERTY). Found once per layout.
    private static var vKey: CGKeyCode {
        guard let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return CGKeyCode(kVK_ANSI_V) }
        let idPtr = TISGetInputSourceProperty(src, kTISPropertyInputSourceID)
        let id = idPtr.map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } ?? ""
        let cacheKey = "\(id)/\(LMGetKbdType())"
        if let c = vKeyCache, c.key == cacheKey { return c.code }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        let code = data.withUnsafeBytes { raw -> CGKeyCode in
            guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return CGKeyCode(kVK_ANSI_V) }
            let command = UInt32((cmdKey >> 8) & 0xFF)
            for code in 0..<128 {
                var dead: UInt32 = 0, len = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let st = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), command, UInt32(LMGetKbdType()),
                                        OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &len, &chars)
                if st == noErr, len == 1, chars[0] == UniChar(("v" as UnicodeScalar).value) { return CGKeyCode(code) }
            }
            return CGKeyCode(kVK_ANSI_V)
        }
        vKeyCache = (cacheKey, code)
        return code
    }
    nonisolated(unsafe) private static var vKeyCache: (key: String, code: CGKeyCode)?

    /// What kind of place the cursor is in right now, and the focused element's role for the log.
    static func focus() -> (kind: FocusKind, role: String) {
        // Asking Accessibility about our own window from here waits on ourselves: never do it.
        if ownWindowInFront { return (.unknown, "Redpen Voice") }
        if let app = NSWorkspace.shared.frontmostApplication { wakeElectron(pid: app.processIdentifier) }
        let sys = AXUIElementCreateSystemWide()
        var f: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &f) == .success, let f,
              CFGetTypeID(f) == AXUIElementGetTypeID() else { return (.unknown, "none") }
        let browser = FocusGate.browsers.contains(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "")
        return focus(of: f as! AXUIElement, inBrowser: browser)
    }

    static func focus(of el: AXUIElement, inBrowser: Bool) -> (kind: FocusKind, role: String) {
        var v: CFTypeRef?
        let role = AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &v) == .success ? (v as? String) : nil
        let editable = AXUIElementCopyAttributeValue(el, "AXEditableAncestor" as CFString, &v) == .success && v != nil
        var settable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable)
        let kind = FocusGate.kind(role: role, editableAncestor: editable, valueSettable: settable.boolValue, inBrowser: inBrowser)
        return (kind, role ?? "?")
    }

    /// The focused element and its app, for watching a box after the words went in.
    static func focusedElement() -> (AXUIElement, pid_t)? {
        if ownWindowInFront { return nil }
        let sys = AXUIElementCreateSystemWide()
        var f: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &f) == .success, let f,
              CFGetTypeID(f) == AXUIElementGetTypeID() else { return nil }
        let el = f as! AXUIElement
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        return (el, pid)
    }

    /// Puts text straight into a box that is not in front (you moved to another app while talking), without bringing
    /// it forward. Counts only when the box's text grew by exactly that much; Chrome and Electron boxes usually refuse
    /// when they're in the background, and then the words wait for you to go back.
    static func textInto(_ el: AXUIElement, _ text: String) -> Bool {
        guard !text.isEmpty, let before = value(el) else { return false }
        let padded = spaced(text, before: el)
        let range = selectedRange(el), context = pasteContext(el)
        guard AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute as CFString, padded as CFString) == .success,
              let after = value(el), after.utf16.count == before.utf16.count + padded.utf16.count, after.contains(padded) else { return false }
        remember(padded, in: el, context: context, before: before, range: range)
        return true
    }

    /// Takes Voice's own words back out of a box that is not in front (D-965), through Accessibility and without
    /// bringing it forward, never by typing keys into a window behind. Only the known words right before that box's
    /// cursor, only while it reads as Voice left it, and it counts only when the box then reads as expected. Tried
    /// once: when nothing changed, the cursor goes back, so a key pressed there later can't replace a selection.
    @MainActor static func takeBack(_ typed: String, expectedBox: String, from el: AXUIElement,
                                     while still: () -> Bool) async -> Bool {
        lastEdit = nil
        guard still(), let before = value(el), let cursor = selectedRange(el),
              let owned = FinishInBox.span(of: typed, in: before),
              let edit = DraftReplacement(expectedBox: expectedBox, actual: before,
                  cursor: NSRange(location: NSMaxRange(owned), length: 0), draft: typed, replacement: "", exactRange: owned) else { return false }
        var words = CFRange(location: edit.range.location, length: edit.range.length)
        guard let range = AXValueCreate(.cfRange, &words) else { return false }
        let selected = AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, range) == .success
        if selected, still(), selectedRange(el) == edit.range,
           value(el).map({ FinishInBox.exact(before, $0) }) == true,
           AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute as CFString, "" as CFString) == .success {
            for _ in 0..<6 {
                if edit.landed(value(el)) { lastEdit = (el, edit.before, edit.range, ""); return true }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        if selected, selectedRange(el) == edit.range, value(el) == before {
            var back = CFRange(location: cursor.location, length: 0)
            if let r = AXValueCreate(.cfRange, &back) { AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, r) }
        }
        return false
    }

    /// A box's whole text, or nil when the app won't say.
    static func value(_ el: AXUIElement) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &v) == .success else { return nil }
        return v as? String
    }

    // MARK: Taking back the last dictation

    /// What the last dictation put in, where, and when. Cleared once you type anything yourself.
    private(set) static var last: (text: String, element: AXUIElement, context: [String],
                                   expected: String, range: NSRange, at: Date)?
    static var typedSince = false

    /// The dictation being typed now, when it goes in pieces; pieces of the same one join up for Take back.
    private static var dictation: Int?
    private static var lastDictation: Int?
    /// True when the last call typed part of its text before stopping (the app or the box changed).
    private(set) static var typedSome = false
    /// How much of the text went in (UTF-16 units) when typing stopped partway.
    private(set) static var typedCount = 0
    /// The space put in front of the text (0 or 1 unit), so typedCount can be matched back to the text itself.
    private(set) static var typedPadding = 0

    private static func remember(_ text: String, in element: AXUIElement, context: [String],
                                 before: String?, range: NSRange?) {
        guard let before, let range, Range(range, in: before) != nil else { last = nil; return }
        let expected = (before as NSString).replacingCharacters(in: range, with: text)
        var span = NSRange(location: range.location, length: text.utf16.count)
        var words = text
        if let d = dictation, d == lastDictation, let prior = last, !typedSince,
           CFEqual(prior.element, element), prior.context == context, range.length == 0,
           NSMaxRange(prior.range) == range.location, FinishInBox.exact(prior.expected, before) {
            span = NSUnionRange(prior.range, span)
            words = prior.text + text
        }
        last = (words, element, context, expected, span, Date())
        lastDictation = dictation
        typedSince = false
    }

    @MainActor static func undoLast() async -> String? {
        guard let l = last else { return "Nothing to take back" }
        guard Date().timeIntervalSince(l.at) < 600 else { return "Too long ago, use Command-Z" }
        let events: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown]
        let counters = events.map { CGEventSource.counterForEventType(.hidSystemState, eventType: $0) }
        let safe = {
            focusedElement().map { CFEqual($0.0, l.element) } == true && pasteContext(l.element) == l.context
                && counters == events.map { CGEventSource.counterForEventType(.hidSystemState, eventType: $0) }
        }
        guard safe(), selectedRange(l.element) == NSRange(location: NSMaxRange(l.range), length: 0),
              value(l.element).map({ FinishInBox.exact($0, l.expected) }) == true else {
            return "The box or cursor changed, use Command-Z"
        }
        let removed = await replaceDraft(l.text, with: "", expectedBox: l.expected, in: l.element,
                                         exactRange: l.range, proven: true, while: safe)
        last = nil
        return removed ? nil : "Could not verify the edit, check the box"
    }

    /// Deletes `count` characters before the cursor. No modifiers: with Fn held, Delete is forward delete, and with
    /// Option held it deletes whole words. `still` is asked before every character; the moment it says no (you
    /// typed or clicked), it stops. Returns how many it deleted.
    @discardableResult
    @MainActor static func backspace(_ count: Int, while still: () async -> Bool = { true }) async -> Int {
        var done = 0
        for _ in 0..<count {
            guard await still() else { break }
            guard let pair = VoiceEvents.keyboardPair(key: CGKeyCode(kVK_Delete)) else { return done }
            pair.down.post(tap: .cgSessionEventTap); pair.up.post(tap: .cgSessionEventTap)
            done += 1
            if !EditBoundary.shared.expedited { try? await Task.sleep(for: .microseconds(1500)) }
        }
        return done
    }

    /// One of Voice's own windows is in front (Settings, first run). Accessibility questions about it would wait on
    /// ourselves, so they are never asked.
    static var ownWindowInFront: Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier }

    /// Forgets the last dictation's record, when the box no longer matches it (a draft was replaced), so Take back
    /// can never delete by an old length.
    static func forgetLast() { last = nil }

    /// How many characters are selected in a box, or nil when it won't say.
    static func selectionLength(_ el: AXUIElement) -> Int? { selectedRange(el)?.length }

    static func selectionRange(_ el: AXUIElement) -> NSRange? { selectedRange(el) }

    private static func selectedRange(_ el: AXUIElement) -> NSRange? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CFRange()
        guard AXValueGetValue(v as! AXValue, .cfRange, &r) else { return nil }
        // Some apps (Messages) answer "not found", a huge number; adding to it crashed the app (Oct 22 2026).
        guard r.location >= 0, r.location < 100_000_000, r.length >= 0, r.length < 100_000_000 else { return nil }
        return NSRange(location: r.location, length: r.length)
    }

    /// Names from the word list, spelled as they must stay when a dictation lands mid-sentence.
    nonisolated(unsafe) static var keepNames: Set<String> = []

    /// The text fitted to where it lands (D-817): lowercase start mid-sentence, no full stop right before a word.
    /// Left alone when the box won't say what is around the cursor.
    private static func fit(_ text: String, in el: AXUIElement) -> String {
        guard let r = selectedRange(el) else { return text }
        func string(_ location: Int, _ length: Int) -> String? {
            guard length > 0 else { return "" }
            var cf = CFRange(location: location, length: length)
            guard let param = AXValueCreate(.cfRange, &cf) else { return nil }
            var v: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(el, kAXStringForRangeParameterizedAttribute as CFString, param, &v) == .success else { return nil }
            return v as? String
        }
        let from = max(0, r.location - 3)
        guard let before = string(from, r.location - from) else { return text }
        let total = (value(el) as NSString?)?.length
        let afterChar: Character?
        if let total, r.location + r.length >= total { afterChar = nil }
        else { guard let a = string(r.location + r.length, 1) else { return text }; afterChar = a.first }
        let out = Fit.text(text, before: before, after: afterChar, keep: keepNames)
        if out != text { Log.note("insert: fitted to the sentence around the cursor") }
        return out
    }

    /// A space before the text when the cursor sits right after a word, so two dictations do not run together.
    /// When the app will not say what is before the cursor (Electron apps often will not), the space goes in anyway:
    /// a stray space at the start of a box is a smaller wrong than "likeIt".
    private static func spaced(_ text: String, before el: AXUIElement) -> String {
        guard let first = text.first, !first.isWhitespace else { return text }
        guard let r = selectedRange(el) else { return leadingSpace(text) }
        guard r.location > 0 else { return text }
        var cf = CFRange(location: r.location - 1, length: 1)
        guard let param = AXValueCreate(.cfRange, &cf) else { return leadingSpace(text) }
        var v: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(el, kAXStringForRangeParameterizedAttribute as CFString, param, &v) == .success,
              let prev = (v as? String)?.last else { return leadingSpace(text) }
        if prev.isWhitespace || "([{\"'“‘/-".contains(prev) { return text }
        return " " + text
    }

    private static func leadingSpace(_ text: String) -> String {
        guard let first = text.first, first.isLetter || first.isNumber else { return text }
        return " " + text
    }

    /// Chromium and Electron apps hide their text fields from Accessibility until asked.
    private static func wakeElectron(_ el: AXUIElement) {
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        wakeElectron(pid: pid)
    }

    static func wakeElectron(pid: pid_t) {
        guard pid > 0 else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }

    static var canTypeAtFocus: Bool {
        let current = focus()
        return FocusGate.canType(kind: current.kind, hasFocusedElement: current.role != "none" && current.role != "Redpen Voice")
    }

    /// Types the text as keyboard events, 20 characters at a time. Slower than a paste and works everywhere.
    /// Typed keys go in at the session level, not as hardware: posted as hardware they reset the Mac's "seconds since
    /// the last key press", so Voice's own typing looked like you typing and live drafts stopped after the first
    /// 20 characters (Oct 26, every draft dictation stuck at one run).
    /// Stops if you switch apps partway, so the rest never lands somewhere else, or when `still` says no.
    @MainActor static func type(_ text: String, while still: () async -> Bool = { true }) async -> Bool {
        let app = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var ok = false
        for chunk in typingChunks(text) {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != app { Log.note("insert: app changed while typing, stopped"); return false }
            guard await still() else { Log.note("insert: you typed or clicked, stopped"); return false }
            // A tab change keeps the same app: check the place itself too, so the rest never become page shortcuts.
            guard canTypeAtFocus else { Log.note("insert: no typing target while typing, stopped"); return false }
            var units = chunk
            guard let (down, up) = VoiceEvents.keyboardPair(key: 0) else { return false }
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            // No modifiers: with Fn or Option held to talk, the letters would otherwise arrive as Fn or Option
            // shortcuts (Fn-E opens emoji, Option-letters type accents).
            down.flags = []; up.flags = []
            down.post(tap: .cgSessionEventTap); up.post(tap: .cgSessionEventTap)
            ok = true; typedSome = true; typedCount += units.count
            if !EditBoundary.shared.expedited { try? await Task.sleep(for: .milliseconds(4)) }
        }
        guard ok else { return false }
        return await still()
    }
    /// One event holds at most 20 UTF-16 units. Keep an emoji together where it fits.
    /// Unusually long graphemes may span events, always at a Unicode scalar boundary.
    static func typingChunks(_ text: String) -> [[UInt16]] {
        var chunks: [[UInt16]] = [], chunk: [UInt16] = []
        func append(_ units: String.UTF16View) {
            if chunk.count + units.count > 20, !chunk.isEmpty {
                chunks.append(chunk)
                chunk.removeAll(keepingCapacity: true)
            }
            chunk.append(contentsOf: units)
        }
        for character in text {
            let value = String(character)
            if value.utf16.count <= 20 { append(value.utf16) }
            else { for scalar in value.unicodeScalars { append(String(scalar).utf16) } }
        }
        if !chunk.isEmpty { chunks.append(chunk) }
        return chunks
    }
}
