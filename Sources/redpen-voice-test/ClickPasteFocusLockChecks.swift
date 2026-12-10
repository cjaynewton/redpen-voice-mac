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

    // Round 2 fresh-click rules (Fable R1): a click counts only after arming, within 3 s, with no key pressed since.
    let replayAtPage = DictationEnding.freshClick(12, armedAt: 10, now: 12.5, keyDownAgo: 5.0)
    let replayAtBar = DictationEnding.freshClick(12, armedAt: 10, now: 42.0, keyDownAgo: 35.0)
    check("clickPaste.freshClick.astraReplay",
          replayAtPage == 12
          && !ready(.unknown, browser: true, fresh: true, clicked: replayAtPage != nil, settled: false)
          && replayAtBar == nil
          && !ready(.text, browser: true, fresh: true, clicked: replayAtBar != nil, settled: false))
    check("clickPaste.freshClick.keyAfterClickSpendsIt",
          DictationEnding.freshClick(12, armedAt: 10, now: 12.6, keyDownAgo: 0.2) == nil)
    let keyBefore = DictationEnding.freshClick(12, armedAt: 10, now: 12.2, keyDownAgo: 0.3)
    check("clickPaste.freshClick.keyBeforeClickAllowed",
          keyBefore == 12 && ready(.text, fresh: true, clicked: keyBefore != nil))
    check("clickPaste.freshClick.clickBeforeArmingRejected",
          DictationEnding.freshClick(9.9, armedAt: 10, now: 10.2, keyDownAgo: 5.0) == nil)
    check("clickPaste.freshClick.windowEdge",
          DictationEnding.freshClick(12, armedAt: 10, now: 15.0, keyDownAgo: 5.0) == 12
          && DictationEnding.freshClick(12, armedAt: 10, now: 15.01, keyDownAgo: 5.01) == nil)
    check("clickPaste.freshClick.newClickAfterSpentClick",
          DictationEnding.freshClick(12, armedAt: 10, now: 12.6, keyDownAgo: 0.2) == nil
          && DictationEnding.freshClick(20, armedAt: 10, now: 20.2, keyDownAgo: 7.8) == 20)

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
