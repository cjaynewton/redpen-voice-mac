import VoiceCore

func clickPasteFocusLockChecks(_ check: (String, Bool) -> Void) {
    func ready(_ kind: FocusKind, browser: Bool = false, ownWindow: Bool = false,
               fresh: Bool = true, clicked: Bool = false, settled: Bool = false) -> Bool {
        DictationEnding.readyForWaitingWords(kind: kind, inBrowser: browser, ownWindow: ownWindow,
                                            requireFreshClick: fresh, clickedSince: clicked, settled: settled)
    }
    check("clickPaste.refusedComposerStaysQuietBeforeClick", !ready(.text, settled: true))
    check("clickPaste.browserComposerTakesFreshClick", ready(.text, browser: true, clicked: true))
    check("clickPaste.nativeComposerTakesFreshClick", ready(.text, clicked: true))
    check("clickPaste.electronNeedsClickEvenWhenStable", !ready(.unknown, fresh: false, settled: true))
    check("clickPaste.electronWaitsForFocusToSettle", !ready(.unknown, clicked: true))
    check("clickPaste.settledElectronTakesFreshClick", ready(.unknown, clicked: true, settled: true))
    check("clickPaste.browserUnknownNeverTakesWords", !ready(.unknown, browser: true, clicked: true, settled: true))
    check("clickPaste.controlsNeverTakeWords", !ready(.notText, clicked: true, settled: true))
    check("clickPaste.ownWindowNeverTakesWords", !ready(.text, ownWindow: true, clicked: true, settled: true))
    check("clickPaste.verifiedBoxCanAppearWithoutClickWhenNotRequired", ready(.text, fresh: false))
    check("clickPaste.promptAndWaitHaveSeparateLifetimes", DictationEnding.waitPromptSeconds == 8 && DictationEnding.waitSeconds == 600)

    var unverified = LiveFocusLock(hasStartBox: false)
    check("liveFocus.noStartBoxCannotBindLater", !unverified.allowsTyping(sameFocus: true) && unverified == .noBox)
    var original = LiveFocusLock(hasStartBox: true)
    check("liveFocus.matchingStartCanType", original.allowsTyping(sameFocus: LiveFocusLock.matches(
        sameApp: true, sameWindow: true, sameElement: true, sameConversation: true)))
    let start = BoxPrint(role: "AXTextArea", identifier: nil, frame: nil, text: nil, title: "Chat", url: "chat://one")
    let otherTab = BoxPrint(role: "AXTextArea", identifier: nil, frame: nil, text: nil, title: "Chat", url: "chat://two")
    let sameConversation = DictationEnding.sameConversation(start: start, now: otherTab)
    for (name, app, window, element, conversation) in [
        ("app", false, true, true, true),
        ("window", true, false, true, true),
        ("addressBar", true, true, false, true),
        ("tab", true, true, true, sameConversation),
    ] {
        var lock = LiveFocusLock(hasStartBox: true)
        let same = LiveFocusLock.matches(sameApp: app, sameWindow: window, sameElement: element, sameConversation: conversation)
        check("liveFocus.\(name)StopsActiveEdit", !lock.allowsTyping(sameFocus: same) && lock == .leftBox)
        check("liveFocus.\(name)CannotResumeAfterReturn", !lock.allowsTyping(sameFocus: true))
    }
    original.leave()  // Notification seen while no edit is running.
    check("liveFocus.activationStaysLocked", !original.allowsTyping(sameFocus: true))
}
