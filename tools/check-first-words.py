#!/usr/bin/env python3
"""Passive checks of the actual Session and Recording classes with synthetic audio and stub ASR.

No app, mic, model, media command or network request is started. Run from any directory with
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer python3 tools/check-first-words.py.
The before/after measurement counts known user samples blanked, not real-world ASR accuracy.
"""
from pathlib import Path
import os
import re
import json
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def block(source, marker):
    start = source.index(marker)
    opening = source.index("{", start)
    depth = 1
    i = opening + 1
    while depth:
        depth += (source[i] == "{") - (source[i] == "}")
        i += 1
    return source[start:i]


transcriber_source = (ROOT / "Sources/RedpenVoice/Transcriber.swift").read_text()
insert_source_early = (ROOT / "Sources/RedpenVoice/Insert.swift").read_text()
session = block(transcriber_source, "final class Session:")
gate = block(transcriber_source, "actor Gate {")
whisper_input = block(transcriber_source, "private static func whisperInput(")
recording = block((ROOT / "Sources/RedpenVoice/SoundTap.swift").read_text(), "final class Recording:")
# Passive source contracts for the real AppDelegate/adapter path, alongside runtime audio/state checks below.
app_source = (ROOT / "Sources/RedpenVoice/main.swift").read_text()
begin = block(app_source, "private func begin(at")
attach_mic = block(app_source, "private func attachPressMic(")
activate = block(app_source, "private func activateStart(")
media = block(app_source, "private func startMedia(")
confirmed = block(app_source, "private func whenMediaConfirmed(")
hold_source = (ROOT / "Sources/RedpenVoice/HoldKey.swift").read_text()
hud_source = (ROOT / "Sources/RedpenVoice/HUD.swift").read_text()
recorder_source = (ROOT / "Sources/RedpenVoice/Recorder.swift").read_text()
target_source = (ROOT / "Sources/RedpenVoice/StartTarget.swift").read_text()
resolve_target = block(app_source, "private func resolveStartTarget(")
fallback_target = block(app_source, "private func fallbackStartTarget(")
prepare = block(app_source, "private func prepareStart(")
cancel = block(app_source, "private func cancel(")
mic_tail = block(app_source, "private func finishMicTail(")
ending = block(app_source, "private func end(at")
hud_transition = block(hud_source, "private func transition(_ state: TalkingBar.State, on")
hud_present = block(hud_source, "private func present(")
hud_idle = block(hud_source, "private func rest(on screen:")
wiring_checks = [
    ("bar on first accepted down before recorder attach", begin.index('hud.show("", level: true)') < begin.index("attachPressMic(capture)")),
    ("capture attaches before yielding setup", begin.index("attachPressMic(capture)") < begin.index("DispatchQueue.main.async { [weak self] in self?.prepareStart")),
    ("no target/media discovery or delayed HUD on start path", all(term not in begin for term in ["Insert.focus", "boxPrint", "playingApps()", "SoundTap.loudness", "asyncAfter", "loadNames", "engine.session("])),
    ("HUD orders on initial show", "transition(" in block(hud_source, "func show(")
     and "present(" in hud_transition and "orderFront()" in hud_present
     and "panel.orderFrontRegardless()" in block(hud_source, "private func orderFront(")),
    ("capture promotion needs confirmation and bounded target result", "capture.confirmed, capture.targetDone" in block(app_source, "private func activateIfReady(")),
    ("media action is gated by gesture not timer alone", "if keys.mediaAllowed, !waitForTarget || pendingStart == nil" in confirmed and "whenMediaConfirmed(" in media),
    ("no blanket opening zeroing in app media path", "silence(upTo:" not in media),
    ("quiet Chrome guard survived conflict resolution", "askChromeWhenQuiet" in media and "chromeOnly: !playing" in media),
    ("SoundTap setup off caller", "setup.async { listen(next) }" in (ROOT / "Sources/RedpenVoice/SoundTap.swift").read_text()),
    ("pending tap disposable on every cancel reason", "onCancel(state.cancelReason)" in hold_source and "cancel(disposableTap: pending?.confirmed == false || reason != .otherKey)" in cancel),
    ("old ending waits for entire pending tap window", "onPendingTap(until)" in hold_source and "keys.onPendingTap =" in app_source and "deliveries.deferTap(until:" in app_source and "deliveries.confirm()" in block(app_source, "private func confirmStart()")),
    ("recorder serializes pre-roll before live buffer", block(recorder_source, "func begin(").index("for entry in pre { onBuffer(entry.buffer) }") < block(recorder_source, "func begin(").index("lock.unlock()")),
    ("default mic moves after the release tail, never during pending capture", "pendingStart == nil" in block(app_source, "private func remicIfDefaultMoved(") and 'remicIfDefaultMoved(reason: "input moved while talking")' in mic_tail and "self.finishMicTail(" in ending),
    ("input tracking starts on first down and is carried into drafts", "keys.trackDraft(since: capture.beganUptime)" in begin and "input: capture.input" in activate),
    ("late target cannot ignore real typing", "capture.input?.snapshot().typingAt == nil" in block(app_source, "private func startTargetUnchanged(")),
    ("missing start target cannot claim later box for drafts", "if startBox == nil { drafting?.draftsStopped = true; drafting?.checksStopped = true" in activate),
    ("cold recorder attaches capture before starting hardware", attach_mic.index("recorder.begin(") < attach_mic.index("recorder.startForPress(")),
    ("cold bar flushed before starting hardware", attach_mic.index("hud.flushInitialDisplay()") < attach_mic.index("recorder.startForPress(")),
    ("physical stop timestamp survives target discovery", all((
        "apply(action, at: e.timestamp)" in hold_source,
        "case .end: onUp(timestamp)" in hold_source,
        "self?.end(at: at)" in app_source,
        "capture.releasedUptime = capture.releasedUptime ?? releasedUptime" in ending,
        "end(at: released)" in activate,
    ))),
    ("activation never starts cold mic late", "recorder.start(" not in activate and "recorder.begin(" not in activate),
    ("accepted down cancels resume before deferred setup", begin.index("resumeWork?.cancel(); resumeWork = nil") < begin.index("attachPressMic(capture)") and "resumeWork" not in media),
    ("accepted down invalidates old resume callback", "if pausedMedia { pausedMedia = true }" in begin),
    ("tap cancel permits held media to resume", "resumeMedia()" in cancel and "pendingStart = nil" in cancel),
    ("pending Escape discard also releases media hold", "resumeMedia()" in block(block(app_source, "private func discard()"), "if let capture = pendingStart")),
    ("pending capture blocks resume timer and callback", all("pendingStart != nil" in block(app_source, marker) for marker in ["private func resumeMedia()", "private func resumeNow()"])),
    ("target discovery has full budget and retries", "StartTargetWait.cap" in target_source and "read(stamp, deadline: deadline)" in target_source and "repeat {" in target_source and "0.025" not in target_source),
    ("slow AX calls get policy timeout", "min(StartTargetWait.callTimeout, left)" in target_source),
    ("target cap runs synchronous fallback only after policy decision", "case .fallback:" in resolve_target and "accepted = fallbackStartTarget(capture)" in resolve_target and "StartTargetWait.cap" in prepare),
    ("fallback retains old focus capture with identity rechecks", all(term in fallback_target for term in ["Insert.focus().kind == .text", "Insert.focusedElement()", "Self.boxPrint(element, withText: true)", "CFEqual(current, element)", "CFEqual(currentWindow, window)"]) and fallback_target.count("startTargetUnchanged(capture)") == 2),
    ("unverified target keeps complete ending for explicit paste", "let targetUncertain = startTargetUncertain" in app_source and "let heldAfterUncheckedSend = targetUncertain" in app_source and "var kept = holdFormattedEnding || heldAfterUncheckedSend" in app_source and "DictationEnding.holdsUncheckedStart(" in app_source and "unchecked start box and a send was seen, kept for Paste last" in app_source),
    ("unverified target blocks legacy live typing", "guard !startTargetUncertain else" in block(app_source, "private func piece(")),
    ("slow and capped counts and elapsed time logged", all(term in resolve_target for term in ["elapsed_ms=", "slow_count=", "capped_count=", "accepted="])),
    ("first draft trace carries no text length", "StartTrace.note(.firstDraftReady, gesture: traceID)" in session and "firstDraftReady, gesture: traceID, count:" not in session),
    ("non-text key downs and modifier changes invalidate target", 'draftInputMonitor.record(talkKey: false, at: e.timestamp)' in block(hold_source, "private func key(") and 'draftInputMonitor.record(talkKey: false, modifier: true, at: e.timestamp)' in block(hold_source, "private func flagsChanged(") and 'apply(state.otherKey(at: e.timestamp))' in block(hold_source, "private func flagsChanged(") and "guard talk, modifierCodes" not in (ROOT / "Sources/RedpenVoice/DraftInputMonitor.swift").read_text()),
]
media_adapter = (ROOT / "Sources/RedpenVoice/Media.swift").read_text()
resume_media = block(app_source, "private func resumeNow()")
resume_adapter = media_adapter[media_adapter.index("static func resume("):media_adapter.index("    /// The last confirmed tab")]
wiring_checks += [
    ("browser pause has separate lifecycle and recording gate", "BrowserPauseOperation" in media_adapter and "needsPause:" in media and "self?.session === s" in media),
    ("old browser completion cannot mutate new hold", media.index("guard self.mediaPause.owns(pauseToken), self.session === s") < media.index("self.pausedHow = how", media.index("guard self.mediaPause.owns(pauseToken), self.session === s"))),
    ("browser operation stops when recording ends", "browserPause?.stop()" in block(app_source, "private func end(at")),
    ("browser cancellation stops future pauses", "browserPause?.stop(cancelled: true)" in cancel),
    ("accepted down transfers browser marks", "browserPause?.transfer(to: mediaPause.generation)" in begin),
    ("resume waits for in-flight browser answer", "operation.onSettled" in resume_media and "!operation.finished" in resume_media),
    ("pause-only reconciliation never plays", "releaseBrowserPause(play: false)" in resume_media and "play: play" in media_adapter),
    ("resume rechecks owner before each browser action", "allowed: allowed" in media_adapter[media_adapter.index("static func resume("):media_adapter.index("    /// The last confirmed tab")] and "DispatchQueue.main.sync(execute: allowed)" in media_adapter),
    ("Chrome never uses a blind key fallback", "pressPlayPause()" not in block(media_adapter, "static func pauseBrowser(")),
    ("quit seals before the ordinary in-flight deferral", resume_media.index("if quitting { releaseMediaOnQuit()") < resume_media.index("!operation.finished")),
    ("quit stops dispatch and resumes exact touched tabs", all(term in block(app_source, "private func releaseMediaOnQuit()") for term in ["browserPause?.stop(cancelled: true)", "Media.resume(heldMedia, wait: true", "inheriting: browserInheritedTokens"])),
    ("empty touched tabs never discover or sweep", "!tabs.isEmpty" in media_adapter and "pauseRunner" not in resume_adapter),
    ("reconciliation cannot occupy the pause queue", "reconciliation.async" in resume_adapter and "chrome.async" not in resume_adapter),
    ("takeover asks only held, unanswered and resuming tabs after confirmation", "browserResume?.tabs" in begin and "hold.releaseTabs" in begin and "operation?.candidates" not in begin and "whenMediaConfirmed" in media and "requestedAt: capture.beganUptime, candidates: candidates" in media),
    ("an ask that paused nothing is never taken over", "MediaHold.nextPressTakesOver(hold, askRunning: askRunning)" in begin and "dropEmptyChromeAsk()" in begin and begin.index("dropEmptyChromeAsk()") < begin.index("if pausedMedia { pausedMedia = true }")),
    ("release shrinks the hold to tabs not reached yet", "hold.remaining(after: result)" in block(app_source, "private func releaseBrowserPause(") and "progress:" in block(app_source, "private func releaseBrowserPause(")),
    ("a hold never outlives one release pass", "if result.unresolved.isEmpty" not in app_source and "self.pausedMedia = false; self.browserResume = nil" in block(app_source, "private func releaseBrowserPause(")),
    ("one log line per release and resumed only when played", block(app_source, "private func releaseBrowserPause(").count("Log.note(") == 2 and 'Log.note("media: resumed")' not in block(app_source, "private func resumeNow()") and "no answer timed_out" not in media_adapter),
    ("one log line per pause ask with measured times", block(media_adapter, "static func pauseBrowser(").count('Log.note("media browser: pause ') == 1 and "elapsed_ms=4000" not in media_adapter and "onProgress" not in block(media_adapter, "static func pauseBrowser(") and "Chrome pause, " not in app_source),
    ("zero confirmed pauses hand back no hold", "done(hold.holds ? .chrome(token: token, hold: hold) : nil, result)" in media_adapter),
    ("loose ends get one idle look", "mediaLooseEnds.take()" in block(app_source, "private func tidyMediaLooseEnds()") and "tidyMediaLooseEnds()" in block(app_source, "private func resumeMedia()")),
    ("completed resume clears its takeover reference", "self.browserResume = nil" in block(app_source, "private func releaseBrowserPause(")),
    ("quit cancels an old settled continuation before sealing", "browserPause?.onSettled = nil" in block(app_source, "private func releaseMediaOnQuit()")),
    ("reconcile queue time counts against the budget", "let left = end - ProcessInfo.processInfo.systemUptime" in resume_adapter and "limit: min(limit, left)" in resume_adapter),
    ("browser reference and audio deadlines unchanged", "private var mediaOpening = MediaOpening()" in session and "MediaOpening.timeout" not in media_adapter and "SoundTap" not in media_adapter),
]
chrome_media = block(app_source, "private func startChromeMedia(")
settings_source = (ROOT / "Sources/RedpenVoice/SettingsWindow.swift").read_text()
indicator_preview = (ROOT / "Sources/RedpenVoice/IndicatorSettingsPreview.swift").read_text()
indicator_source = (ROOT / "Sources/RedpenVoice/VoiceIndicator.swift").read_text()
wiring_checks += [
    ("indicator choices have no Off and use the native waveform chooser", 'IndicatorShapeChoices(selection: $indicatorShape' in settings_source and 'VoiceIndicator.Shape.allCases' in indicator_preview and 'case ribbon, strokes, thread' in indicator_source and "near the bottom of the screen" not in settings_source),
    ("a config saved with the level bar off still loads as the pen line", 'config.levelLook == "off" ? "pen" : config.levelLook' in app_source and 'var levelLook: String { showLevel ? (levelStyle ?? "pen") : "off" }' in (ROOT / "Sources/RedpenVoice/Config.swift").read_text() and app_source.count('config.levelLook == "off"') == 3),
    ("draft blocked line names the kind and never the key", all(term in block(app_source, "private func draftBlocked(") for term in ["category=click", "category=\\((input.kind ?? .otherKey).rawValue)"]) and all(term not in block(app_source, "private func draftBlocked(") for term in ["keyAt", "nearestTalkAt", "keyCode"])),
    ("accessibility skip is for live pieces only and logged once", "let typeDirectly = confirmed && app.map { axMemory.skips($0) } == true" in insert_source_early and "if let app, axMemory.missed(app) {" in insert_source_early),
    ("drafts cut from the first sound and wake every tenth of a second", "let chunker = DraftChunker()" in block(session, "func streamDrafts()") and "milliseconds(100)" in block(session, "func streamDrafts()") and "first: !wroteWords" in block(session, "func streamDrafts()")),
    ("a stretch with no speech is never sent to the engine", 'let text = speech ? await echoStripped(' in block(session, "func streamDrafts()")),
    ("Whisper checks end only at drafts cut in a pause", "DraftChunker.checkCut(ds.map { ($0.end, $0.atPause) }" in block(session, "private func draftCheckCut(") and "atPause: proposed.atPause && !moved" in block(session, "func streamDrafts()")),
    ("Whisper stream keeps its own chunker", "s.stream(Chunker(pauseSeconds: talk.pauseSeconds))" in app_source),
    ("Chrome pause outside sound callback", chrome_media.index("whenMediaConfirmed(") > chrome_media.index("SoundTap.loudness(") and "Media.pauseBrowser" not in block(chrome_media, "SoundTap.loudness(")),
    ("Chrome pause independent of target discovery", "waitForTarget: false" in chrome_media and "!waitForTarget || pendingStart == nil" in confirmed),
    ("Chrome result and sound join before cleanup only when sound was heard", "guard heard, !settled" in chrome_media and "guard answered || !waits" in chrome_media and "MediaPauseBudget.openingWaitsForChrome(heardSound: MediaGate.isPlaying(peak: peak))" in chrome_media),
    ("quiet listen caps the Chrome ask", "operation?.limit(to: MediaPauseBudget.after(heardSound: MediaGate.isPlaying(peak: value)))" in chrome_media and "budget: budget" in chrome_media),
    ("empty Chrome ask drops the hold after the opening decision", chrome_media.index("settle()\n                // Nothing paused") < chrome_media.index("if how == nil { self.dropEmptyChromeAsk() }")),
    ("takeover collects late discovery targets before new pass", "previous.onSettled" in media and "union(previous.hold.releaseTabs)" in media and "takeover.tabs.union(previous.hold.held)" in media),
    ("takeover with nothing held asks fresh", "guard !heldTabs.isEmpty else" in media),
    ("takeover reads what the earlier ask left once it has ended", "let left = self.browserPause?.hold ?? .none" in media and "takeover.tabs.union(left.held)" in media and "union(left.releaseTabs)" in media and media.index("let left = self.browserPause?.hold ?? .none") < media.index("guard !heldTabs.isEmpty else") and "inheritedTabs: heldTabs" in media),
    ("release puts the confirmed hold on record before letting the ask go", "if case .chrome = how { pausedHow = how }" in block(app_source, "private func releaseBrowserPause(") and block(app_source, "private func releaseBrowserPause(").index("if case .chrome = how { pausedHow = how }") < block(app_source, "private func releaseBrowserPause(").index("browserPause = nil")),
    ("a look cut short keeps the tabs it never reached", "mediaLooseEnds.restore(loose, unreached: result.waiting)" in block(app_source, "private func tidyMediaLooseEnds()")),
    ("a call never sent is not an answer", "reply(.unsent)" in media_adapter and "reply(.empty)" not in media_adapter),
    ("early Chrome preserves session and generation guard", "self.mediaPause.owns(owner), self.session === s" in chrome_media),
    ("early Chrome keeps original audio fallback", 's.mediaUnchecked(reason: canTakeOff ? "unusableVideoReference"' in chrome_media),
    ("Chrome pause dispatch measured from press", "dispatch_ms=\\(Log.ms(began - entered))" in media_adapter and "elapsed_ms=\\(Log.ms(ProcessInfo.processInfo.systemUptime - entered))" in media_adapter),
]
insert_source = (ROOT / "Sources/RedpenVoice/Insert.swift").read_text()
replace_source = block(insert_source, "static func replaceDraft(")
finish_source = block(session, "func finish()")
wiring_checks += [
    ("prefix adapter types only planned suffix", "type(edit.replacement, while: safe)" in replace_source and "type(replacement," not in replace_source),
    ("prefix adapter keeps full-box and cursor evidence", all(term in replace_source for term in ["DraftReplacement(expectedBox: expectedBox, actual: value, cursor: cursor", "guard await still()", "confirm(edit.expected, in: element, while: still)"])),
    ("prefix adapter never retries uncertain edit", replace_source.count("backspace(") == 1 and replace_source.count("type(edit.replacement,") == 1),
    ("new press preserves finishing session tail", "invalidateTail" not in begin and "clearDraftTailLocked" not in begin),
    ("Escape cancels cache and tasks", "clearDraftTailLocked()" in block(session, "func cancel()") and "session?.cancel()" in block(app_source, "private func discard()")),
    ("ending waits for capture before finish", "recorder.end()" in mic_tail and ending.index("self.finishMicTail(") < ending.index("s.finish()")),
    ("Enter waits for checked finish and confirmed delivery", block(app_source, "private func end(at").index("s.finish()") < block(app_source, "private func end(at").index("self.finishEnter(gen: gen, wordsIn: inserted && deliveryVerified && !s.endingLost && !newer && !text.isEmpty, checked: text)")),
    ("tail work never publishes draft or check", all(term not in block(session, "private func prepareDraftTail(") for term in ["onDraft?", "onCheck?", "pieces.append("])),
    ("tail staging never starts inference or an asynchronous job", all(term not in block(session, "private func prepareDraftTail(") for term in ["whisperText", "Task.detached", "Task {", "gate.acquire"])),
    ("tail staging never seals cleanup", "cleanupSealed = true" not in block(session, "private func prepareDraftTail(")),
    ("no speculative task can be orphaned at stop", all(term not in session for term in ["draftTailTask", "draftTailID", "draftTailText", "priority: .utility", "preempt:"])),
    ("final check is awaited directly", "let heard = try await Transcriber.whisperText(whisper, finalAudio" in finish_source),
    ("Whisper disables the one-second clip on a filler recheck only", "if recheckingFiller { options.windowClipTime = 0 }" in transcriber_source),
    ("final gate wait and outcome logged including retry", 'ending check: in line \(inLine)ms outcome=\(endingOutcome)' in transcriber_source and 'ending check retry: in line \(retryInLine)ms outcome=\(endingOutcome)' in transcriber_source),
    ("foreground audio selection seals cleanup", "cleanupSealed = true" in finish_source),
    ("ordinary checks clear staged audio before inference", "lock.withLock { clearDraftTailLocked() }" in block(session, "func stream(_ chunker:")),
    ("cleanup clears cached audio identity", "clearDraftTailLocked()" in block(session, "fileprivate func acceptMediaResult(") and "audioGeneration += 1" in block(session, "func silence(")),
]
wiring_checks += [
    ("default-on setting passed independently of draft mode", 'config.fasterFinish != false { s.fastFinisher = parakeet }' in transcriber_source),
    ("fast engine loads for default-on finish", 'config.fasterFinish != false { await loadDraftEngine() }' in transcriber_source),
    ("fast finish shares sealed final audio", 'Transcriber.parakeetText(fastFinisher, finalAudio)' in finish_source),
    ("same names and ums pipeline after either engine", all(term in block(app_source, "private func end(at") for term in ['raw = self.names.apply(raw)', 'Fillers.strip(raw)', 's.finish()'])),
    ("draft callbacks serialize edit and bookkeeping", 'self.edits.enqueue { await self.draft(i, t, from: s) }' in app_source and 'self.edits.enqueue { await self.check(r, t, from: s) }' in app_source),
    ("capture stops independently of edit queue", "recorder.end()" in mic_tail and ending.index("self.finishMicTail(") < ending.index("await self.edits.enqueue")),
    ("confirmed edits await off-main reads", 'await EditWait.confirm' in insert_source and 'Task.detached(priority: .userInitiated)' in block(insert_source, 'private static func confirm(')),
    ("edit pacing never sleeps the main thread", 'usleep(' not in insert_source),
    ("deferred correction revokes on send and newer press", all(term in block(app_source, "private func swapEnding(") for term in ['!start.sent', 'self.delivery == d.generation'])),
    ("suspended final delivery revokes on a sent Enter", 'self.enterRevision == endingEnterRevision' in block(app_source, "private func end(at")),
    ("waiting short delivery cannot overlap new recording", 'self.session == nil && self.delivery == gen' in block(app_source, "private func checkWaiting(")),
]
end_source = block(app_source, "private func end(at")
queued_finish = end_source[end_source.index("await self.edits.enqueue"):]
enter_tap = (ROOT / "Sources/RedpenVoice/EnterSendTap.swift").read_text()
wiring_checks += [
    ("discard considers unconfirmed and partial attempts", "d.typedAny || d.deliveryUncertain" in block(app_source, "private func discard()")),
    ("discard proves uncertain draft before removal", "reconcileLateDraft(d)" in block(app_source, "private func removeDrafts(") and "guard d.lateDraft == nil else { return false }" in app_source),
    ("cleanup network outside edit queue", end_source.index("await Cleanup.run(raw)") < end_source.index("await self.edits.enqueue")),
    ("tap classification sleeps outside edit queue", "Task.sleep" not in queued_finish),
    ("long paste quiet wait outside edit queue", block(app_source, "private func finishLongDrafts(").count("Task.sleep") == 1 and "Insert.pasteBusy, mine(), Date() < pasteDeadline" in block(app_source, "private func finishLongDrafts(")),
    ("queued finish revalidates tap before editing", "guard self.deliveries.waitForTap(after: gen) <= 0" in queued_finish),
    ("Paste last serialized and revalidates generation", "edits.enqueue" in block(app_source, "private func pasteLastNow(") and "self.delivery == gen" in block(app_source, "private func pasteLastNow(")),
    ("waiting timer coalesces pending edit jobs", "!self.waitingCheckPending" in block(app_source, "private func holdForClick(")),
    ("deferred Return validates at its posting boundary", "EditBoundary.shared.sendWhenSafe" in block(enter_tap, "private func send(") and "valid()" in block(enter_tap, "private func send(")),
    ("both short and extended timers drop an expired Return", all(block(enter_tap, method).count("$0.dropAtDeadline(") == 2 for method in ["private func receive(", "func waitLonger("])),
    ("Enter override invalidates ending across cleanup waits", end_source.index("let endingEnterRevision = enterRevision") < end_source.index("s.finish()") and "var newer = self.delivery != gen || self.enterRevision != endingEnterRevision" in queued_finish),
    ("main hardware check asynchronously awaits listener", "await DraftSafety.resolveHardwareAsync" in block(app_source, "private func draftQuiet(") and "await DraftSafety.resolveHardwareAsync" in block(app_source, "private static func userQuietSinceAsync(")),
]
# Finish-in-box wiring retains the existing send/discard gates and uses the exact-span adapter.
wiring_checks += [
    ("click recovery waits then reads start element", "Task.sleep(for: .milliseconds(150))" in block(app_source, "private func scheduleClickRecovery(") and "Insert.value(start.element)" in block(app_source, "private func reconcileLateDraft(")),
    ("click recovery refuses keys and stale owner", all(x in block(app_source, "private func reconcileLateDraft(") for x in ["d.input.snapshot().typingAt == nil", "!d.owner.isCancelled", "delivery == d.generation", "observedSend: wasSent(start)"])),
    ("resume requires original box caret and long-talk guard", all(x in block(app_source, "private func resumeAfterClick(") for x in ["FinishInBox.mayResume", "focused: isAt(start)", "sent: wasSent(start)", "cursor: Insert.selectionRange", "LongTalk.isLong"])),
    ("resume does not pretend skipped checks were applied", "d.checksStopped = true" in block(app_source, "private func resumeAfterClick(")),
    ("ending replacement has exact range and caret proof", "prepareEndingSpan(d, start)" in block(app_source, "private func swapEnding(") and "exactRange: owned.range" in block(app_source, "private func swapEnding(")),
    ("caret setter confirms range and unchanged value", all(x in block(insert_source, "static func positionAfter(") for x in ["kAXSelectedTextRangeAttribute", "selectedRange(element) ==", "FinishInBox.exact(expected, $0)"])),
    ("ending fallback gets one paste and two reads", block(insert_source, "static func finishingText(").count("await paste(") == 1 and block(insert_source, "static func finishingText(").count("FinishInBox.mayPaste") == 2),
    ("own temporary deletion is not mistaken for a send", "self.sameStartContext(start)" in block(app_source, "private func swapEnding(") and "!self.wasSent(start)" not in block(app_source, "private func swapEnding(") and "focusedStart(start, duringOwnEdit: true)" in block(app_source, "private func finishLongDrafts(")),
    ("take-back proves unique span and selected range", all(x in block(insert_source, "static func takeBack(_") for x in ["FinishInBox.span", "exactRange: owned", "selectedRange(el) == edit.range", "FinishInBox.exact(before, $0)"])),
    ("confirmation remembers any partial arrival", "observedInsertion = true" in block(insert_source, "private static func confirm(") and "!observedInsertion" in block(insert_source, "static func finishingText(")),
    ("finishing insertion cannot erase a user selection", "if let found = range, found.length > 0" in block(insert_source, "static func finishingText(") and "positionAfter(found, expected: before" in block(insert_source, "static func finishingText(")),
    ("paste notice has no timer", "hud.show(text, level: false)" in block(app_source, "private func keepForPaste(") and "asyncAfter" not in block(app_source, "private func keepForPaste(")),
    ("paste notice dismisses on input and new recording", "dismissPasteNotice()" in begin and "dismissPasteNotice()" in block(app_source, "private func escapePressed(") and block(app_source, "private func installWatches()").count("dismissPasteNotice()") == 3),
    ("Fn companion never marks starting box edited", "DraftInput.isTalkKey(Int(e.keyCode)" in block(app_source, "private func installWatches()") and "code == 179" in block(hold_source, "private func key(")),
]
watches = block(app_source, "private func installWatches()")
wiring_checks += [
    ("local window monitor records all mouse-down buttons", "OwnWindowClicks.shared.record(" in watches and ".otherMouseDown" in watches),
    ("global click watcher filters own events before dismissal", watches.index("OwnWindowClicks.shared.recordExternal") < watches.rindex("self.dismissPasteNotice()")),
    ("sync ending quiet check filters own clicks", "OwnWindowClicks.matches" in block(app_source, "nonisolated static func userQuietSince(")),
    ("async ending quiet check filters own clicks", "ownLeftClickTimes: clicks.left" in block(app_source, "private static func userQuietSinceAsync(")),
    ("in-flight completion exemption is only on insertion", "completingDraft: true" in block(app_source, "private func typeDraft(") and app_source.count("completingDraft: true") == 1),
    ("posted prefix uses exact count", "text: padded, postedUTF16: typedCount" in insert_source),
    ("hidden idle orders out", "rest(on:" in block(hud_source, "func rest()")
     and "hud.orderOut()" in hud_idle and "panel.orderOut(nil)" in block(hud_source, "private func orderOut(")),
    ("stopped caption identifies why typing stopped", all(term in block(hud_source, "func stoppedTyping(") for term in ["captionText = line", "box.message = line"])),
    ("keep bar preference saved without replacing other config", "saved.keepBarOnScreen = on; saved.save()" in app_source),
    ("hands-free reaches every successful draft completion",
     block(app_source, "private func finishInStartBox(").count("hud.hide(handsFree: d.handsFree)") == 1
     and block(app_source, "private func finishDrafts(").count("hud.hide(handsFree: d.handsFree)") == 1
     and block(app_source, "private func finishLongDrafts(").count("hud.hide(handsFree: d.handsFree)") == 1
     and block(app_source, "private func finishInStartBox(").count("hud.hide()") == 0
     and block(app_source, "private func finishLongDrafts(").count("hud.hide()") == 0
     and block(app_source, "private func finishDrafts(").count("hud.hide()") == 1
     and "myDrafting?.handsFree = handsFree" in ending),
]
for name, passed in wiring_checks:
    if not passed:
        raise AssertionError(name)
print(f"{len(wiring_checks)} startup source contracts passed (not screen-pixel or hardware proof)", flush=True)
subprocess.run([sys.executable, str(ROOT / "tools/check-dead-mic.py")], cwd=ROOT, check=True)

stubs = r'''
import AVFoundation
import Speech
import Foundation

enum Log {
    static let lock = NSLock()
    static var notes: [String] = []
    static func note(_ s: String) { lock.withLock { notes.append(s) } }
    static var recorded: [String] { lock.withLock { notes } }
    static func ms(_ t: Double) -> Int { Int(t * 1000) }
    static func int(_ t: Double) -> Int { Int(t) }
}
struct WhisperKit: Sendable {}
struct AsrManager: Sendable {}
actor StreamingUnifiedAsrManager {
    func reset() {}
    func appendAudio(_ b: AVAudioPCMBuffer) {}
    func processBufferedAudio() {}
    func getPartialTranscript() -> String { "" }
    func finish() -> String { "" }
}
final class LiveWordsPriority {
    static let shared = LiveWordsPriority()
    final class Lease { func end() {} }
    func begin() -> Lease { Lease() }
}
enum StartTrace {
    static let lock = NSLock()
    static var firstKept: [Int: Int] = [:]
    static func note(_ event: TalkTimingTrace.Event, gesture: Int, count: Int = 0, value: Int = 0) {
        if event == .firstSampleKept { lock.withLock { firstKept[gesture] = count } }
    }
    static func offset(_ gesture: Int) -> Int? { lock.withLock { firstKept[gesture] } }
}
enum FakeASR {
    static let lock = NSLock()
    static var calls = 0
    static var whisperAudio: [[Float]] = []
    static var lastWhisperDecodeCount = 0
    static var lastEndingPrompt: String?
    static var endingError: Error?
    static var fastAudio: [[Float]] = []
    static var fastText: String?
    static var fastDelay = 0
    static var fastFails = false
    static var fastEmpty = false
    static var delay = 0
    static var ignoreCancellation = false
    static var count: Int { lock.withLock { calls } }
    static var reference: [Float] = []
    static var text = ""
    static var failReference = false
    static func read(_ a: [Float]) throws -> String {
        if a == reference {
            if failReference { throw NSError(domain: "synthetic", code: 1) }
            return "please tell me what"
        }
        return a.contains(where: { $0 != 0 }) ? text : ""
    }
}
enum Transcriber {
    static var lastJob = 10.0
    static func prompt(_ hints: String, _ previous: String?) -> String { hints }
    static func whisperText(_ w: WhisperKit, _ a: [Float], prompt: String? = nil,
                            endingOutcome: Int? = nil, recheckingFiller: Bool = false,
                            onPadding: ((Int) -> Void)? = nil) async throws -> String {
        guard !a.isEmpty, let decodeAudio = whisperInput(a, recheckingFiller: recheckingFiller) else { return "" }
        let inLine = try await gate.acquire()
        if let endingOutcome { Log.note("ending check: in line \(inLine)ms outcome=\(endingOutcome)") }
        do {
            try Task.checkCancellation()
            onPadding?(decodeAudio.count - a.count)
            FakeASR.lock.withLock {
                FakeASR.calls += 1; FakeASR.whisperAudio.append(a)
                FakeASR.lastWhisperDecodeCount = decodeAudio.count
                if endingOutcome != nil { FakeASR.lastEndingPrompt = prompt }
            }
            if FakeASR.delay > 0 {
                if FakeASR.ignoreCancellation {
                    let delay = FakeASR.delay
                    // A detached wait really ignores cancellation of the calling engine task.
                    await Task.detached { try? await Task.sleep(for: .milliseconds(delay)) }.value
                }
                else { try await Task.sleep(for: .milliseconds(FakeASR.delay)) }
            }
            if !FakeASR.ignoreCancellation { try Task.checkCancellation() }
            if endingOutcome != nil, let error = FakeASR.endingError { throw error }
            // WhisperKit's ordinary one-second end clip prevents decoding tails this short.
            let text = try decodeAudio.count <= Chunker.rate && !recheckingFiller ? ""
                : Silence.clean(FakeASR.read(a), peak: a.map { abs($0) }.max() ?? 0)
            await gate.release()
            return text
        } catch { await gate.release(); throw error }
    }
    static func parakeetText(_ p: AsrManager, _ a: [Float]) async throws -> String {
        FakeASR.lock.withLock { FakeASR.fastAudio.append(a) }
        if FakeASR.fastDelay > 0 { try await Task.sleep(for: .milliseconds(FakeASR.fastDelay)) }
        if FakeASR.fastFails { throw NSError(domain: "synthetic-fast", code: 1) }
        return FakeASR.fastEmpty ? "" : try FakeASR.fastText ?? FakeASR.read(a)
    }
    __PRODUCTION_WHISPER_INPUT__
    __PRODUCTION_GATE__
    static let gate = Gate()
    final class Once {
        let lock = NSLock(); var done = false
        func claim() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
    }
'''
# Exercise the actual Insert.replaceDraft adapter with an inert editor, never AX or keyboard events.
replacement_adapter = block(insert_source, "static func replaceDraft(")
finishing_adapter = block(insert_source, "static func finishingText(")
position_adapter = block(insert_source, "static func positionAfter(")
takeback_adapter = block(insert_source, "static func takeBack(_")
text_start = insert_source[insert_source.index("static func text("):]
text_adapter = text_start[:text_start.index("async -> Bool {")] + block(text_start, "async -> Bool {")
insert_stubs = r'''

enum CGEventType: Hashable { case keyDown, leftMouseDown, rightMouseDown }
enum CGEventSource {
    enum State { case hidSystemState }
    static var times: [CGEventType: Double] = [:]
    static var counters: [CGEventType: UInt64] = [:]
    static func counterForEventType(_ state: State, eventType: CGEventType) -> UInt64 { counters[eventType] ?? 0 }
    static func secondsSinceLastEventType(_ state: State, eventType: CGEventType) -> Double {
        times[eventType].map { ProcessInfo.processInfo.systemUptime - $0 } ?? .infinity
    }
}
struct FakeFront { let processIdentifier = 1 }
struct NSWorkspace {
    static let shared = NSWorkspace()
    var frontmostApplication: FakeFront? { FakeFront() }
}
struct EnterSendTap {
    static let shared = EnterSendTap()
    func held(at: Double, tolerance: Double) -> Bool { false }
    func heldTimes(since: Double) -> [Double] { [] }
}
typealias AXUIElement = NSObject
let kAXFocusedUIElementAttribute = "focus"
let kAXSelectedTextAttribute = "text"
let kAXSelectedTextRangeAttribute = "range"
enum FakeAXValueType { case cfRange }
final class FakeAXRange: NSObject {
    let range: CFRange
    init(_ range: CFRange) { self.range = range }
}
func AXValueCreate(_ type: FakeAXValueType, _ range: UnsafePointer<CFRange>) -> FakeAXRange? { FakeAXRange(range.pointee) }
func AXUIElementSetAttributeValue(_ el: AXUIElement, _ attr: CFString, _ value: FakeAXRange) -> FakeAXResult {
    guard Insert.cursorAccepts else { return .failure }
    if !Insert.cursorNoEffect { Insert.cursorOverride = NSRange(location: value.range.location, length: value.range.length) }
    Insert.onCursorSet?()
    return .success
}
enum FakeAXResult { case success, failure }
func AXUIElementCreateSystemWide() -> AXUIElement { Insert.element }
func AXUIElementCopyAttributeValue(_ el: AXUIElement, _ attr: CFString, _ result: inout CFTypeRef?) -> FakeAXResult {
    result = Insert.element; return .success
}
func AXUIElementGetTypeID() -> CFTypeID { CFGetTypeID(Insert.element) }
func AXUIElementSetAttributeValue(_ el: AXUIElement, _ attr: CFString, _ value: CFString) -> FakeAXResult {
    Insert.axCalls += 1
    guard Insert.axAccepts else { return .failure }
    if Insert.axNoEffect { return .success }
    if let range = Insert.cursorOverride {
        Insert.box = (Insert.box as NSString).replacingCharacters(in: range, with: value as String)
        Insert.cursorOverride = NSRange(location: range.location + (value as String).utf16.count, length: 0)
    } else { Insert.box += value as String }
    return .success
}
enum Insert {
    static let element = NSObject()
    static var box = ""
    static var deleted = 0, typed = "", attempts = 0
    static var typedSome = false, typedCount = 0, typedPadding = 0, unconfirmed = false
    static var axAccepts = false
    static var axNoEffect = false, axCalls = 0
    static var observedInsertion = false
    static var dropTyping = false, partialTyping = false, pasteCalls = 0
    static var cursorOverride: NSRange?
    static var cursorAccepts = true, cursorNoEffect = false, focusIsOriginal = true
    static var onCursorSet: (() -> Void)?
    enum PasteShape { case whole, append }
    struct PasteResult { let landed: Bool; var posted = false }
    static var finishLeftNothing = false
    static var finishVerified = false, finishUncertain = false
    typealias ExpectedEdit = (element: AXUIElement, before: String, range: NSRange, inserted: String, expected: String)
    static var context = ["same chat"]
    static func pasteContext(_ e: AXUIElement) -> [String] { context }
    static var onBeforePost: (() -> Void)?
    static func paste(_ words: String, shape: PasteShape, beforePost: () -> Bool, while still: () -> Bool) async -> PasteResult {
        onBeforePost?()
        guard still(), beforePost() else { return .init(landed: false) }
        pasteCalls += 1; box += words
        return .init(landed: true, posted: true)
    }
    static var dictation: Int?
    static var draftAttempt: (element: AXUIElement, draft: DictationEnding.LateDraft)?
    static var onTypeChunk: (() -> Void)?
    static var ownWindowInFront: Bool { false }
    static var canTypeAtFocus: Bool { true }
    static func wakeElectron(_ e: AXUIElement) {}
    static func fit(_ text: String, in e: AXUIElement) -> String { text }
    static func spaced(_ text: String, before e: AXUIElement) -> String { text }
    static var last: (text: String, element: AXUIElement, context: [String], expected: String, range: NSRange, at: Date)?
    static var lastDictation: Int?
    static var typedSince = false
    static func landed(in e: AXUIElement, before: String) async -> Bool { box != before }
    static var canConfirm = true
    static var onConfirm: (() -> Void)?
    static var lastEdit: (element: AXUIElement, before: String, range: NSRange, replacement: String)?
    static func reset(_ value: String) { CGEventSource.times = [:]; CGEventSource.counters = [:]; last = nil; lastDictation = nil; typedSince = false; context = ["same chat"]; box = value; deleted = 0; typed = ""; attempts = 0; canConfirm = true; onConfirm = nil; onTypeChunk = nil; axAccepts = false; axNoEffect = false; typedSome = false; typedCount = 0; dropTyping = false; partialTyping = false; pasteCalls = 0; cursorOverride = nil; cursorAccepts = true; cursorNoEffect = false; focusIsOriginal = true; onCursorSet = nil }
    static func value(_ e: AXUIElement) -> String? { box }
    static func selectedRange(_ e: AXUIElement) -> NSRange? { cursorOverride ?? NSRange(location: box.utf16.count, length: 0) }
    static func focusedElement() -> (AXUIElement, Int)? { focusIsOriginal ? (element, 1) : nil }
    static var axMemory = InsertMemory()
    static func axApp(_ pid: Int) -> InsertMemory.App { .init(pid: pid, launched: 1) }
    static func forgetLast() { last = nil }
    static func backspace(_ count: Int, while still: () async -> Bool) async -> Int {
        attempts += 1
        var n = 0
        while n < count {
            guard await still() else { break }
            if let cursor = cursorOverride {
                let prefix = (box as NSString).substring(to: cursor.location)
                let units = String(prefix.last!).utf16.count
                box = (box as NSString).replacingCharacters(in: NSRange(location: cursor.location - units, length: units), with: "")
                cursorOverride = NSRange(location: cursor.location - units, length: 0)
            } else { box.removeLast() }
            deleted += 1; n += 1
        }
        return n
    }
    static func type(_ text: String, while still: () async -> Bool) async -> Bool {
        for part in typingChunks(text) {
            guard await still() else { return false }
            let posted = String(decoding: part, as: UTF16.self)
            typed += posted
            if !dropTyping {
                let landed = partialTyping ? String(posted.prefix(1)) : posted
                if let cursor = cursorOverride {
                    box = (box as NSString).replacingCharacters(in: cursor, with: landed)
                    cursorOverride = NSRange(location: cursor.location + landed.utf16.count, length: 0)
                } else { box += landed }
            }
            typedSome = true; typedCount += part.count
            if let onTypeChunk { await Task.yield(); onTypeChunk() }
        }
        return await still()
    }
    static func confirm(_ expected: String, in e: AXUIElement, while still: () async -> Bool, attempts: Int = 20) async -> Bool {
        if let onConfirm { await Task.yield(); onConfirm() }
        guard await still() else { return false }
        if let attempt = draftAttempt, !FinishInBox.exact(attempt.draft.before, box) { observedInsertion = true }
        return canConfirm && BoxText.same(expected, box)
    }
'''
tests = r'''
final class Calls: @unchecked Sendable {
    let lock = NSLock()
    var drafts: [String] = [], checks: [String] = []
    func draft(_ t: String) { lock.withLock { drafts.append(t) } }
    func check(_ t: String) { lock.withLock { checks.append(t) } }
}
@main struct Run {
    static var count = __WIRING_CHECKS__
    static func check(_ name: String, _ ok: Bool) {
        if !ok { print("FAIL \(name)"); fflush(stdout); exit(1) }; count += 1
    }
    static func noise(_ seed: UInt64, _ n: Int) -> [Float] {
        var s = seed
        return (0..<n).map { _ in
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int32(truncatingIfNeeded: s >> 32)) / Float(Int32.max) * 0.1
        }
    }
    static func push(_ a: [Float], to s: Transcriber.Session) {
        let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(a.count))!
        b.frameLength = AVAudioFrameCount(a.count)
        a.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: a.count) }
        s.push(b)
    }
    static func until(_ test: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(3)
        while !test(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        return test()
    }
    @MainActor static func endingReviewChecks() async throws {
        // Reviewers' synthesized words, stored as 16 kHz mono signed 16-bit little-endian PCM.
        let fixtures = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        func readPCM(_ name: String) throws -> [Float] {
            let bytes = try Data(contentsOf: fixtures.appendingPathComponent(name))
            return stride(from: 0, to: bytes.count, by: 2).map { index in
                let bits = UInt16(bytes[index]) | (UInt16(bytes[index + 1]) << 8)
                return Float(Int16(bitPattern: bits))
            }
        }
        func scaled(_ pcm: [Float], to peak: Float) -> [Float] {
            let scale = peak / pcm.map { abs($0) }.max()!
            return pcm.map { $0 * scale }
        }
        let yeah = try readPCM("ending-yeah.s16le")
        let tuesday = try readPCM("ending-tuesday.s16le")
        let word = scaled(yeah, to: 0.032)
        check("review spoken fixture length", word.count == 10_105)
        let failure = NSError(domain: "synthetic-verifier", code: 1)
        defer {
            FakeASR.fastText = nil; FakeASR.endingError = nil
            FakeASR.delay = 0; FakeASR.ignoreCancellation = false
        }

        func checkedHead(seconds: Int, enableFast: Bool, pauseSamples: Int = Chunker.rate,
                         pauseSeconds: Double = 0.5) async throws -> (Transcriber.Session, Int) {
            let ending = Transcriber.Session(whisper: WhisperKit())
            if enableFast { ending.fastFinisher = AsrManager() }
            FakeASR.text = "Checked head."
            let loud: [Float] = (0..<(seconds * Chunker.rate)).map { Float(sin(Double($0) * 0.05)) * 0.4 }
            push(loud + [Float](repeating: 0, count: pauseSamples), to: ending)
            ending.stream(Chunker(maxSeconds: 35, pauseSeconds: pauseSeconds))
            check("review has a checked \(seconds)s head", try await until { ending.written.count == 1 })
            let cut = FakeASR.lock.withLock { FakeASR.whisperAudio.last!.count }
            return (ending, cut)
        }

        for (seconds, enabled) in [(5, true), (5, false), (30, true)] {
            let (ending, cut) = try await checkedHead(seconds: seconds, enableFast: enabled)
            push(word, to: ending)
            let tail = Array(ending.recorded[cut...])
            FakeASR.fastText = "Yeah."; FakeASR.text = "Yeah."
            let beforeFast = FakeASR.lock.withLock { FakeASR.fastAudio.count }
            let beforeWhisper = FakeASR.count
            let beforeLog = Log.recorded.count
            let result = try await ending.finish()
            // Both talks leave the same unchecked tail below the eight-second limit.
            let expectedFast = enabled
            let exactCalls = FakeASR.lock.withLock {
                FakeASR.fastAudio.dropFirst(beforeFast).elementsEqual(expectedFast ? [tail] : [])
                && FakeASR.whisperAudio.dropFirst(beforeWhisper).elementsEqual([tail])
            }
            check("review soft word after \(seconds)s fast=\(enabled) reaches engine", exactCalls && result == "Checked head. Yeah." && !ending.endingLost)
            let logs = Log.recorded.dropFirst(beforeLog).filter { $0.hasPrefix("ending tail check:") }
            check("review soft word after \(seconds)s logs measured levels", logs.count == 1 && logs[0].contains(" peak=0.032000 rms="))
            ending.cancel()
        }

        // Match the exact checked tail that CPU Parakeet decoded in review, including 0.780 s of pad.
        for (text, pcm, verify, seconds, rms) in [
            ("Yeah.", yeah, true, "1.412", "0.001140"),
            ("Tuesday", tuesday, false, "1.546", "0.001312"),
        ] {
            let (ending, cut) = try await checkedHead(seconds: 5, enableFast: true)
            let quietWord = scaled(pcm, to: 0.0029)
            push(quietWord, to: ending)
            let exactTail = [Float](repeating: 0, count: 12_480) + quietWord
            check("review low-level \(text) matches checked PCM", ending.recorded[cut...].elementsEqual(exactTail))
            FakeASR.fastText = text; FakeASR.text = verify ? text : ""
            let beforeFast = FakeASR.lock.withLock { FakeASR.fastAudio.count }
            let beforeWhisper = FakeASR.count
            let beforeLog = Log.recorded.count
            let result = try await ending.finish()
            let exactCalls = FakeASR.lock.withLock {
                FakeASR.fastAudio.dropFirst(beforeFast).elementsEqual([exactTail])
                && FakeASR.whisperAudio.dropFirst(beforeWhisper).elementsEqual(verify ? [exactTail] : [])
            }
            check("review low-level \(text) reaches engine and lands", exactCalls && result == "Checked head. " + text && !ending.endingLost)
            let logs = Log.recorded.dropFirst(beforeLog).filter { $0.hasPrefix("ending tail check:") }
            let recheck = verify ? "confirmed recheck_s=\(seconds)" : "none recheck_s=0.000"
            check("review low-level \(text) logs levels and action", logs.count == 1
                  && logs[0].contains("tail_s=\(seconds) peak=0.002900 rms=\(rms) ")
                  && logs[0].hasSuffix("action=keep recheck=\(recheck) pad_s=0.000"))
            ending.cancel()
        }

        for (name, candidate, answer, expected) in [
            ("subsecond Yeah is decoded", "Yeah.", "Yeah.", "Yeah."),
            ("MMM confirms fast spelling", "Mm-hmm.", "MMM", "Mm-hmm."),
            ("Yes confirms fast word", "Yeah.", "Yes.", "Yeah."),
            ("empty verifier drops subsecond filler", "Yeah.", "", ""),
        ] {
            let (ending, cut) = try await checkedHead(seconds: 5, enableFast: true,
                                                      pauseSamples: 6_400, pauseSeconds: 0.2)
            push(Array(word.prefix(10_105 - (ending.recorded.count - cut))), to: ending)
            let tail = Array(ending.recorded[cut...])
            check("review \(name) has a 0.632s tail", tail.count == 10_105)
            FakeASR.fastText = candidate; FakeASR.text = answer
            let beforeWhisper = FakeASR.count
            let beforeLog = Log.recorded.count
            let result = try await ending.finish()
            check("review \(name) output",
                  ending.lastTail == expected && result == (expected.isEmpty ? "Checked head." : "Checked head. " + expected))
            check("review \(name) verifies the original short audio", FakeASR.lock.withLock {
                FakeASR.whisperAudio.dropFirst(beforeWhisper).elementsEqual([tail])
                && FakeASR.lastWhisperDecodeCount == tail.count
            })
            let logs = Log.recorded.dropFirst(beforeLog).filter { $0.hasPrefix("ending tail check:") }
            let recheck = expected.isEmpty ? "dropped" : "confirmed"
            check("review \(name) logs recheck and length", logs.count == 1
                  && logs[0].hasSuffix("recheck=\(recheck) recheck_s=0.632 pad_s=0.000"))
            ending.cancel()
        }

        FakeASR.text = "Yes."
        let ordinary = try await Transcriber.whisperText(WhisperKit(), word)
        check("ordinary short Whisper decodes through padding and retains the default end clip",
              ordinary == "Yes." && FakeASR.lock.withLock { FakeASR.lastWhisperDecodeCount == 20_000 })

        let whole = Transcriber.Session(whisper: WhisperKit())
        whole.fastFinisher = AsrManager()
        push(word, to: whole)
        FakeASR.fastText = "Yeah."; FakeASR.text = ""
        let beforeWhole = FakeASR.count
        let wholeText = try await whole.finish()
        check("review whole Yeah survives empty Whisper", wholeText == "Yeah." && FakeASR.count == beforeWhole)
        whole.cancel()

        for (name, error) in [("engine error", failure as Error), ("cancellation", CancellationError()), ("Escape", failure)] {
            let (ending, cut) = try await checkedHead(seconds: 5, enableFast: true)
            let extra = 23_040 - (ending.recorded.count - cut)
            push(noise(342, extra), to: ending)
            FakeASR.fastText = "Yes."; FakeASR.endingError = error
            let beforeWhisper = FakeASR.count
            let beforeLog = Log.recorded.count
            if name == "Escape" {
                FakeASR.delay = 100; FakeASR.ignoreCancellation = true
                let finishing = Task { try await ending.finish() }
                check("review verifier in flight before Escape", try await until { FakeASR.count > beforeWhisper })
                ending.cancel()
                do { _ = try await finishing.value; check("review Escape discards fast candidate", false) }
                catch { check("review Escape discards fast candidate", error is CancellationError && ending.lastTail.isEmpty) }
            } else if name == "cancellation" {
                do { _ = try await ending.finish(); check("review cancelled verifier discards fast candidate", false) }
                catch { check("review cancelled verifier discards fast candidate", error is CancellationError && ending.lastTail.isEmpty) }
            } else {
                let result = try await ending.finish()
                check("review verifier error keeps fast Yes", result == "Checked head. Yes." && !ending.endingLost && FakeASR.count == beforeWhisper + 1)
                let logs = Log.recorded.dropFirst(beforeLog).filter { $0.hasPrefix("ending tail check:") }
                check("review verifier error logs one keep for 1.440s", logs.count == 1
                      && logs[0].contains("tail_s=1.440 ")
                      && logs[0].hasSuffix("fast_words=1 filler=1 action=keep recheck=error recheck_s=1.440 pad_s=0.000"))
            }
            FakeASR.endingError = nil
            ending.cancel()
        }
    }
    @MainActor static func main() async throws {
        // Real caret and take-back adapters, using inert AX setters and readbacks.
        let caretBox = "Mine. Voice words My tail."
        let caretSpan = FinishInBox.span(of: " Voice words", in: caretBox)!
        Insert.reset(caretBox); Insert.cursorOverride = NSRange(location: 0, length: 0)
        let positioned = await Insert.positionAfter(caretSpan, expected: caretBox, in: Insert.element, while: { true })
        check("caret adapter moves to exact own end", positioned && Insert.selectedRange(Insert.element)?.location == NSMaxRange(caretSpan) && Insert.box == caretBox)
        Insert.reset(caretBox); Insert.cursorOverride = NSRange(location: 0, length: 0); Insert.cursorNoEffect = true
        let ignoredPosition = await Insert.positionAfter(caretSpan, expected: caretBox, in: Insert.element, while: { true })
        check("caret adapter requires actual readback", !ignoredPosition && Insert.box == caretBox)
        Insert.reset(caretBox); Insert.cursorAccepts = false
        let refusedPosition = await Insert.positionAfter(caretSpan, expected: caretBox, in: Insert.element, while: { true })
        check("caret adapter refuses failed setter", !refusedPosition && Insert.box == caretBox)
        Insert.reset(caretBox); Insert.onCursorSet = { Insert.box = "User edited" }
        let editedPosition = await Insert.positionAfter(caretSpan, expected: caretBox, in: Insert.element, while: { true })
        check("caret adapter rejects concurrent edit", !editedPosition && Insert.box == "User edited")
        Insert.reset(caretBox); Insert.onCursorSet = { Insert.focusIsOriginal = false }
        let changedFocus = await Insert.positionAfter(caretSpan, expected: caretBox, in: Insert.element, while: { true })
        check("caret adapter rejects focus change", !changedFocus && Insert.box == caretBox)
        Insert.reset(caretBox); Insert.axAccepts = true; Insert.cursorOverride = NSRange(location: 0, length: 0)
        let tookBack = await Insert.takeBack(" Voice words", expectedBox: caretBox, from: Insert.element, while: { true })
        check("take-back adapter finds own words with moved caret", tookBack && Insert.box == "Mine. My tail.")
        Insert.reset(caretBox); Insert.axAccepts = true; Insert.cursorNoEffect = true
        let unselectedBack = await Insert.takeBack(" Voice words", expectedBox: caretBox, from: Insert.element, while: { true })
        check("take-back adapter never deletes after ignored selection", !unselectedBack && Insert.box == caretBox)
        Insert.reset(" Voice words Voice words"); Insert.axAccepts = true
        let duplicateBack = await Insert.takeBack(" Voice words", expectedBox: Insert.box, from: Insert.element, while: { true })
        check("take-back adapter never deletes duplicate spans", !duplicateBack && Insert.box == " Voice words Voice words")
        Insert.reset(caretBox); Insert.axAccepts = true
        let sentBack = await Insert.takeBack(" Voice words", expectedBox: caretBox, from: Insert.element, while: { false })
        check("take-back adapter never deletes after send", !sentBack && Insert.box == caretBox)
        // User-facing Take back records the actual foreground edit. Duplicate words are safe
        // only at the original UTF-16 range, in the same field, document and caret position.
        for change in ["none", "caret", "document", "field"] {
            Insert.reset("same 🐝 ")
            Insert.axAccepts = true; Insert.axNoEffect = true
            let wrote = await Insert.finishingText("same", while: { true })
            check("take-back records the foreground edit", wrote && Insert.box == "same 🐝 same" && Insert.last?.range == NSRange(location: 8, length: 4))
            switch change {
            case "caret": Insert.cursorOverride = NSRange(location: 4, length: 0)
            case "document": Insert.context = ["another chat"]
            case "field": Insert.focusIsOriginal = false
            default: break
            }
            let answer = await Insert.undoLast()
            if change == "none" {
                check("take-back deletes the recorded duplicate through keys", answer == nil && Insert.box == "same 🐝 " && Insert.deleted == 4)
            } else {
                check("take-back preserves duplicate after " + change + " changes", answer != nil && Insert.box == "same 🐝 same" && Insert.deleted == 0)
            }
        }
        // An app that accepts the Accessibility insert and does nothing is remembered after two misses in a row:
        // live pieces then skip the attempt and are typed directly. The whole-dictation path still tries it.
        Insert.axMemory = InsertMemory()
        var axSeen: [Int] = []
        for _ in 0..<4 {
            Insert.reset("Box"); Insert.axAccepts = true; Insert.axNoEffect = true; Insert.axCalls = 0
            let piece = await Insert.text(" piece", joining: 1, confirmed: true, while: { true })
            check("live piece still lands when accessibility does nothing", piece && Insert.box.hasSuffix("piece") && Insert.box.hasPrefix("Box"))
            axSeen.append(Insert.axCalls)
        }
        check("accessibility attempt skipped after two misses in a row", axSeen == [1, 1, 0, 0])
        Insert.reset("Box"); Insert.axAccepts = true; Insert.axNoEffect = true; Insert.axCalls = 0
        let wholeText = await Insert.text(" whole", while: { true })
        check("whole dictation path still tries accessibility", wholeText && Insert.axCalls == 1 && Insert.box.hasSuffix("whole"))
        Insert.axMemory = InsertMemory()
        Insert.reset("Box"); Insert.axAccepts = true; Insert.axCalls = 0
        let working = await Insert.text(" piece", joining: 1, confirmed: true, while: { true })
        check("an app where accessibility works is never skipped", working && Insert.axCalls == 1 && !Insert.axMemory.skips(Insert.axApp(1)))
        Insert.axMemory = InsertMemory()
        // Execute the production finishing adapter against an inert editor.
        Insert.reset("old")
        Insert.dropTyping = true
        let fallback = await Insert.finishingText(" complete", while: { true })
        check("finishing adapter unchanged target pastes once", fallback && Insert.pasteCalls == 1 && Insert.box == "old complete")
        Insert.reset("old")
        let typed = await Insert.finishingText(" complete", while: { true })
        check("finishing adapter landed typing never pastes", typed && Insert.pasteCalls == 0 && Insert.box == "old complete")
        Insert.reset("old "); Insert.axCalls = 0
        let multiline = "First line.\n\nSecond line."
        let formatted = await Insert.finishingText(multiline, while: { true })
        check("one multiline paste, no typed key or AX insert",
              formatted && Insert.finishVerified && Insert.box == "old " + multiline &&
              Insert.pasteCalls == 1 && Insert.typed.isEmpty && Insert.axCalls == 0)

        Insert.reset("old")
        Insert.cursorOverride = NSRange(location: 0, length: 3)
        let selection = await Insert.finishingText(" complete", while: { true })
        // D-1603: selected words are never replaced. The cursor moves past the selection and the words go in after it.
        check("finishing adapter preserves user's selection", selection && Insert.pasteCalls == 0 && Insert.box == "old complete")
        Insert.reset("old")
        Insert.partialTyping = true
        let partial = await Insert.finishingText(" complete", while: { true })
        check("finishing adapter partial typing never pastes", !partial && Insert.pasteCalls == 0 && Insert.box == "old ")
        Insert.reset("old")
        Insert.dropTyping = true
        Insert.onConfirm = { Insert.observedInsertion = true }
        let reverted = await Insert.finishingText(" complete", while: { true })
        check("finishing adapter observed arrival then revert never pastes", !reverted && Insert.pasteCalls == 0 && Insert.box == "old")
        Insert.reset("old")
        Insert.dropTyping = true
        let late = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(60))
            Insert.box += " complete"
        }
        let delayed = await Insert.finishingText(" complete", while: { true })
        await late.value
        check("finishing adapter confirms exact late arrival without pasting", delayed && Insert.finishVerified && !Insert.finishUncertain && Insert.pasteCalls == 0 && Insert.box == "old complete")
        Insert.reset("old")
        Insert.onConfirm = { Insert.focusIsOriginal = false }
        let moved = await Insert.finishingText(" complete", while: { true })
        check("finishing adapter can confirm its original box after focus moved", moved && Insert.finishVerified && !Insert.finishUncertain && Insert.pasteCalls == 0)
        Insert.reset("old")
        Insert.dropTyping = true
        var owns = true
        let revoke = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(60)); owns = false
        }
        let finishRevoked = await Insert.finishingText(" complete", while: { owns })
        await revoke.value
        check("finishing adapter new dictation vetoes paste", !finishRevoked && Insert.pasteCalls == 0 && Insert.box == "old")
        // Dec 21: first post missed, click interrupted it, then another input cut the retry short.
        let sentence = String(repeating: " synthetic", count: 49)
        func interruptFirstChunk() {
            Insert.reset("old")
            Insert.dropTyping = true
            Insert.onTypeChunk = {
                Insert.onTypeChunk = nil
                Insert.dropTyping = false
                CGEventSource.times[.leftMouseDown] = ProcessInfo.processInfo.systemUptime
            }
        }
        interruptFirstChunk()
        let recovered = await Insert.finishingText(sentence, while: { true })
        check("interrupted whole retry uses one paste without retyping chunks",
              recovered && Insert.finishVerified && Insert.box == "old" + sentence &&
              Insert.typed.utf16.count == 20 && Insert.pasteCalls == 1)
        for change in ["key", "focus", "cursor", "late", "sent"] {
            interruptFirstChunk()
            var active = true
            // Synchronize with the retry snapshot, independent of the first attempt's delayed reads.
            let logStart = Log.recorded.count
            let interrupt = Task { @MainActor in
                for _ in 0..<1000 {
                    if Log.recorded.dropFirst(logStart).contains(where: { $0.hasPrefix("finish typing: stopped before") }) { break }
                    try? await Task.sleep(for: .milliseconds(2))
                }
                switch change {
                case "key": CGEventSource.times[.keyDown] = ProcessInfo.processInfo.systemUptime
                case "focus": Insert.context = ["another chat"]
                case "cursor": Insert.cursorOverride = NSRange(location: 0, length: 0)
                case "late": Insert.box += " synthetic"
                default: active = false
                }
            }
            let result = await Insert.finishingText(sentence, while: { active })
            await interrupt.value
            check("retry refuses changed " + change, !result && Insert.pasteCalls == 0 &&
                  Insert.typed.utf16.count == 20 && Insert.box == (change == "late" ? "old synthetic" : "old"))
            if change == "late" { check("late partial never arms click", Insert.finishUncertain && !Insert.finishLeftNothing) }
        }
        interruptFirstChunk()
        Insert.onBeforePost = { Insert.box += " synthetic" }
        let lateAtPost = await Insert.finishingText(sentence, while: { true })
        Insert.onBeforePost = nil
        check("late partial at paste boundary vetoes post and click",
              !lateAtPost && Insert.finishUncertain && !Insert.finishLeftNothing &&
              Insert.pasteCalls == 0 && Insert.box == "old synthetic")
        Insert.reset("My edit.  Voice words My pasted tail.")
        let span = FinishInBox.span(of: " Voice words", in: Insert.box)!
        Insert.cursorOverride = NSRange(location: NSMaxRange(span), length: 0)
        let original = Insert.box
        let middle = await Insert.replaceDraft(" Voice words", with: " Checked words.", expectedBox: original,
                                               in: Insert.element, exactRange: span, while: { true })
        check("exact adapter preserves surrounding edits and spaces", middle && Insert.box == "My edit.  Checked words. My pasted tail.")
        Insert.reset(" Voice words Voice words")
        let duplicate = await Insert.replaceDraft(" Voice words", with: " Checked words.", expectedBox: Insert.box,
            in: Insert.element, exactRange: NSRange(location: 12, length: 12), while: { true })
        check("exact adapter never deletes duplicate spans", !duplicate && Insert.deleted == 0 && Insert.typed.isEmpty)
        let video = noise(12, 16_000)
        let user = noise(92, 48_000)
        let beforeKeyVideo = noise(123, 9600)
        FakeASR.reference = video
        for speakers in [false, true] {
            var mic = [Float](repeating: 0, count: 48_000)
            // User starts at key-down, 600 ms into the saved pre-roll, before the 2300 ms cut.
            for i in 9600..<36_800 { mic[i] = user[i] }
            for i in 0..<9600 { mic[i] = beforeKeyVideo[i] * (speakers ? 0.7 : 0.01) }
            if speakers { for i in video.indices { mic[i + 9600] += video[i] * 0.7 } }
            let original = mic
            let old = Transcriber.Session(whisper: WhisperKit())
            push(mic, to: old); old.silence(upTo: 36_800)
            let before = (9600..<36_800).filter { old.recorded[$0] != original[$0] }.count / 16
            old.cancel()
            let s = Transcriber.Session(whisper: WhisperKit())
            s.traceID = speakers ? 2 : 1
            s.drafter = AsrManager(); s.holdForMedia(); push(mic, to: s)
            s.mediaEcho(video, through: 36_800, unreferencedPrefix: 9600); s.mediaSettled()
            while !s.settledForLoops { try await Task.sleep(for: .milliseconds(10)) }
            s.mediaSettled() // Repeated settlement must not reset the trace's applied mask boundary.
            check("trace reports first retained sample after actual cut", StartTrace.offset(s.traceID) == (speakers ? 9600 : 0))
            let after = (9600..<36_800).filter { s.recorded[$0] == 0 && original[$0] != 0 }.count / 16
            check("all opening PCM retained", after == 0 && before == 1700)
            let heard = "Please tell me what happened"
            let expected = heard
            // First draft, its independent check, and a short session ending all hear sample zero.
            check("matching user phrase retained", await s.echoStripped(heard, from: 0) == expected)
            check("matching user phrase retained in check", await s.echoStripped(heard, from: 0) == expected)
            check("later repetition kept", await s.echoStripped("Please tell me what", from: 36_800) == "Please tell me what")
            check("known opening ready for delivery", s.settledForLoops)
            if speakers {
                check("real speaker pre-roll trimmed", s.recorded.prefix(7200).allSatisfy { $0 == 0 })
                check("all pre-key video removed", s.recorded.prefix(9600).allSatisfy { $0 == 0 })
            } else { check("real headphone pre-roll untouched", s.recorded == original) }
            var expectedAudio = original
            if speakers {
                for i in 0..<9600 { expectedAudio[i] = 0 }
                for i in video.indices { expectedAudio[i + 9600] -= video[i] * 0.7 }
            }
            let error = zip(s.recorded, expectedAudio).reduce(Float(0)) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) } / Float(original.count)
            check("video waveform removed without cutting user", error < 0.00001)
            FakeASR.text = heard
            check("short ending cleaned", try await s.finish() == expected)
            print("\(speakers ? "speakers" : "headphones"): known user audio blanked before \(before) ms, after \(after) ms")
        }
        // Real draft and check loops. The check must not reinsert words already removed from a draft.
        let s = Transcriber.Session(whisper: WhisperKit())
        s.drafter = AsrManager(); s.holdForMedia()
        var mic = noise(999, 96_000)
        for i in 0..<9600 { mic[i] = beforeKeyVideo[i] * 0.7 }
        for i in 0..<16_000 { mic[i + 9600] += video[i] }
        for i in 42_000..<48_000 { mic[i] = 0 }
        for i in 84_000..<96_000 { mic[i] = 0 }
        push(mic, to: s)
        FakeASR.text = "My first words stay"
        let calls = Calls()
        s.onDraft = { _, text in calls.draft(text) }
        s.onCheck = { _, text in calls.check(text) }
        s.streamDrafts(); s.stream(Chunker())
        try await Task.sleep(for: .milliseconds(500))
        check("no draft before media decision", calls.lock.withLock { calls.drafts.isEmpty })
        s.mediaEcho(video, through: 36_800, unreferencedPrefix: 9600); s.mediaSettled()
        try await Task.sleep(for: .milliseconds(1600))
        check("real first draft cleaned", calls.lock.withLock { calls.drafts.first == "My first words stay" })
        check("real first check cleaned", calls.lock.withLock { calls.checks.first == "My first words stay" })
        let alreadyUsed = s.recorded
        s.silence(upTo: alreadyUsed.count)
        check("late blanket cut cannot rewrite a ready draft", s.recorded == alreadyUsed)
        let lateCleanup = MediaAudio.removing(mic: alreadyUsed, played: video, preRoll: 9600)
        check("late media fit cannot replace a ready draft", !s.acceptMediaResult(lateCleanup, replacing: alreadyUsed.count) && s.recorded == alreadyUsed)
        s.cancel()

        for (draft, final, kept, deleted, typed) in [
            ("Already checked.", "Already checked.", "Already checked.", 0, ""),
            ("Same words", "Same words.", "Same words", 0, "."),
            ("Keep wrong ending", "Keep right ending", "Keep ", 12, "right ending"),
            ("👍🏽 Cafe\u{301} yes", "👍🏽 Cafe\u{301} no", "👍🏽 Cafe\u{301} ", 3, "no"),
            ("one  two", "one two.", "one ", 4, "two.")
        ] {
            Insert.reset(draft)
            let ok = await Insert.replaceDraft(draft, with: final, expectedBox: draft, in: Insert.element, while: { true })
            check("actual prefix adapter confirms whole result", ok && Insert.box == final)
            check("actual prefix adapter posts only changed suffix", Insert.deleted == deleted && Insert.typed == typed && final.hasPrefix(kept))
        }
        Insert.reset("Changed box")
        check("actual adapter refuses changed full box", !(await Insert.replaceDraft("draft", with: "checked", expectedBox: "draft", in: Insert.element, while: { true })) && Insert.attempts == 0)
        Insert.reset("Keep wrong words")
        check("actual adapter stops partial edit without retry", !(await Insert.replaceDraft("Keep wrong words", with: "Keep checked words", expectedBox: Insert.box, in: Insert.element, while: { Insert.deleted < 1 })) && Insert.deleted == 1 && Insert.attempts == 1 && Insert.typed.isEmpty)
        Insert.reset("Keep words")
        Insert.canConfirm = false
        // Since 1a82909 one exact read of the same focused box counts as landed after a stopped wait. Still one attempt.
        check("actual adapter accepts an exact box read and never retries", (await Insert.replaceDraft("Keep words", with: "Keep words.", expectedBox: Insert.box, in: Insert.element, while: { true })) && Insert.attempts == 1 && Insert.typed == ".")
        Insert.reset("Keep words")
        Insert.canConfirm = false; Insert.onConfirm = { Insert.box = "" }
        check("actual adapter needs the expected text and never retries", !(await Insert.replaceDraft("Keep words", with: "Keep words.", expectedBox: "Keep words", in: Insert.element, while: { true })) && Insert.attempts == 1 && Insert.typed == ".")

        for change in ["sent", "moved", "Escape"] {
            Insert.reset("Keep words")
            var ownsBox = true
            // The box no longer reads as expected once the wait stops (a send empties it, say), so nothing is confirmed.
            Insert.onConfirm = { ownsBox = false; Insert.box = "" }
            let edited = await Insert.replaceDraft("Keep words", with: "Keep words.", expectedBox: "Keep words", in: Insert.element, while: { ownsBox })
            check("actual asynchronous adapter refuses confirmation after \(change)", !edited && Insert.attempts == 1 && Insert.typed == ".")
        }
        Insert.onConfirm = nil

        // Actual Insert.text cancelled in AX confirmation or between posted chunks.
        for viaAX in [false, true] {
            Insert.reset("Original ")
            var recording = true
            Insert.axAccepts = viaAX
            if viaAX { Insert.onConfirm = { recording = false } }
            else { Insert.onTypeChunk = { recording = false } }
            let attempted = "These are words that span more than one typing chunk"
            let typed = await Insert.text(attempted, joining: 7, confirmed: true, while: { recording })
            check("Escape interrupts actual draft posting/confirm", !typed && Insert.unconfirmed)
            let posted = viaAX ? attempted : String(attempted.prefix(20))
            check("Escape retains exact posted attempt", Insert.draftAttempt?.draft.text == posted && Insert.box == "Original " + posted)
            let start = BoxPrint(role: "AXTextArea", identifier: nil, frame: nil, text: "Original ", title: "Chat")
            let match = DictationEnding.reconcileLateDraft(Insert.draftAttempt!.draft, confirmedDrafts: "", start: start, now: start,
                actual: Insert.box, cursor: Insert.selectedRange(Insert.element), sameElement: true, sameWindow: true,
                userEdited: false, inStartBox: true)
            check("Escape can prove exactly the posted text", match?.text == posted)
            let removed = await Insert.replaceDraft(match!.text, with: "", expectedBox: match!.box.text!, in: Insert.element, while: { true })
            check("Escape removes only proven own text", removed && Insert.box == "Original ")
        }
        Insert.onConfirm = nil; Insert.onTypeChunk = nil

        // A second Enter and a verified release wait until the current edit finishes posting.
        for reason in ["second Enter", "verified Return"] {
            Insert.reset("wrong")
            var returned = false
            Insert.onTypeChunk = {
                EditBoundary.shared.sendWhenSafe { returned = true }
                check("\(reason) waits until matching retype completes", !returned && Insert.box == "right")
            }
            Insert.onConfirm = { check("\(reason) precedes confirmation", returned) }
            _ = await Insert.replaceDraft("wrong", with: "right", expectedBox: "wrong", in: Insert.element, while: { true })
            check("\(reason) sends at safe boundary", returned)
        }
        Insert.onTypeChunk = nil; Insert.onConfirm = nil

        // An expired automatic Return must not turn into a send. A confirmed ending just before
        // that deadline can wait for the editor, provided it still owns the same field and caret.
        for elapsed in [EnterSend.cap, EnterSend.cap + EnterSend.backstop] {
            var expired = EnterSend()
            expired.arm(now: 1)
            _ = expired.keyDown(code: 36, flags: 0, own: false, repeated: false, now: 1)
            check("expired held Enter cannot post", expired.dropAtDeadline(id: 1, now: 1 + elapsed) && expired.release(id: 1) == nil)
        }
        var nearCap = EnterSend()
        nearCap.arm(now: 1)
        _ = nearCap.keyDown(code: 36, flags: 0, own: false, repeated: false, now: 1)
        check("verified ending extends the same pending Enter", nearCap.waitLonger(id: 1, now: 5.99) && !nearCap.dropAtDeadline(id: 1, now: 6.01))
        Insert.reset("Complete words.")
        let field = Insert.returnField()
        let target = Insert.verifiedReturnTarget("Complete words.")
        check("verified Return has full words at caret", field() && target?() == true)
        Insert.cursorOverride = NSRange(location: 0, length: 0)
        check("moving the caret invalidates a waiting Return", target?() == false && Insert.verifiedReturnTarget("Complete words.") == nil)
        Insert.cursorOverride = nil; Insert.context = ["another chat"]
        check("switching documents invalidates a waiting Return", !field() && target?() == false)
        Insert.context = ["same chat"]; Insert.box = "Complete"
        check("partial delivery has no Return destination", target?() == false && Insert.verifiedReturnTarget("Complete words.") == nil)
        Insert.box = "Complete words."; Insert.focusIsOriginal = false
        check("switching fields invalidates a waiting Return", !field() && target?() == false)
        Insert.focusIsOriginal = true
        check("the same verified target releases just once", target?() == true && nearCap.release(id: 1) == 36 && nearCap.release(id: 1) == nil)

        // The async listener grace catches held Enter; unknown typing and clicks still fail closed.
        var listenerReads = 0
        var mainTurn = false
        let mainJob = Task { @MainActor in mainTurn = true }
        let caught = await DraftSafety.resolveHardwareAsync(since: 1) {
            listenerReads += 1
            return .init(now: 2, keyDownAgo: 0, leftClickAgo: 10, rightClickAgo: 10,
                talkKeyDownTimes: listenerReads > 1 ? [2] : [], typingKeyDownAt: nil)
        }
        await mainJob.value
        check("listener grace catches late Enter evidence", caught.failure(since: 1) == nil && listenerReads == 2)
        check("listener grace yields the main actor", mainTurn)
        var unknownReads = 0
        let unknown = await DraftSafety.resolveHardwareAsync(since: 1) {
            unknownReads += 1
            return .init(now: 2, keyDownAgo: 0, leftClickAgo: 10, rightClickAgo: 10,
                talkKeyDownTimes: [], typingKeyDownAt: nil)
        }
        check("listener grace bounded to two waits", unknownReads == 3 && unknown.failure(since: 1) == .hardwareKey)
        var clickReads = 0
        let click = await DraftSafety.resolveHardwareAsync(since: 1) {
            clickReads += 1
            return .init(now: 2, keyDownAgo: 0, leftClickAgo: 0, rightClickAgo: 10,
                talkKeyDownTimes: [], typingKeyDownAt: nil)
        }
        check("listener never grants exemption to a click", clickReads == 1 && click.failure(since: 1) != nil)

        // The real confirmation wait and edit queue, with a blocking fake AX read on a worker.
        let edits = SerialEdits()
        var slowReadStarted = false, confirmedSlow = false, laterEditRan = false
        let pendingEdit = edits.enqueue {
            confirmedSlow = await EditWait.confirm(attempts: 1, while: { true }) {
                slowReadStarted = true
                return await Task.detached { Thread.sleep(forTimeInterval: 1.3); return true }.value
            }
        }
        check("fake AX confirmation started", try await until { slowReadStarted })
        let keyScheduled = ProcessInfo.processInfo.systemUptime
        var enter = EnterSend()
        enter.arm(now: keyScheduled)
        let response = await Task { @MainActor in
            let handled = ProcessInfo.processInfo.systemUptime
            return (handled - keyScheduled, enter.keyDown(code: 36, flags: 0, own: false, repeated: false, now: handled))
        }.value
        check("Enter handler runs within 50ms during 1300ms AX read", response.0 < 0.05)
        if case .hold = response.1 {} else { check("Enter held during confirmation", false) }
        check("Enter runs before AX completion", !confirmedSlow)
        let laterEdit = edits.enqueue { laterEditRan = true }
        check("later edit cannot overtake suspended AX confirmation", !laterEditRan)
        await pendingEdit.value
        await laterEdit.value
        check("confirmation and subsequent edit both complete in order", confirmedSlow && laterEditRan)
        var allowed = true
        let revoked = await EditWait.confirm(attempts: 1, while: { allowed }) {
            allowed = false; return true
        }
        check("confirmation cannot succeed after ownership revoked", !revoked)
        let invalidFocus = await EditWait.confirm(attempts: 20, while: { true }, read: { nil })
        check("changed focus ends confirmation immediately", !invalidFocus)
        print("simulated Enter handler delay \(Int(response.0 * 1000))ms during 1300ms fake AX read")

        // Actual Session routing, cleaned PCM, fallback, word processing and Escape.
        FakeASR.text = "um monika sends two reports"
        for (seconds, enabled, expectedFast) in [(12.0, true, true), (20.0, true, true), (20.1, true, false), (3.0, false, false)] {
            let short = Transcriber.Session(whisper: WhisperKit())
            if enabled { short.fastFinisher = AsrManager() }
            let audio = [Float](repeating: 0.1, count: Int(seconds * 16000))
            push(audio, to: short)
            let fastBefore = FakeASR.lock.withLock { FakeASR.fastAudio.count }
            let whisperBefore = FakeASR.count
            let text = try await short.finish()
            check("actual Session short/long/off engine route", (FakeASR.lock.withLock { FakeASR.fastAudio.count } > fastBefore) == expectedFast)
            check("fast finish avoids Whisper tail inference", FakeASR.count - whisperBefore == (expectedFast ? 0 : 1))
            check("fast result uses unchanged names then ums processing", Fillers.strip(Names(text: "monika = Monica").apply(text)) == "Monica sends two reports")
            short.cancel()
        }
        Transcriber.lastJob = 0
        let earlyFast = Transcriber.Session(whisper: WhisperKit())
        earlyFast.fastFinisher = AsrManager()
        FakeASR.text = "Whisper already checked this ending."
        let earlyBefore = FakeASR.count
        push(noise(777, 16000) + [Float](repeating: 0, count: 16000), to: earlyFast)
        earlyFast.stream(Chunker())
        check("ordinary early Whisper inference runs", try await until { FakeASR.count > earlyBefore })
        // Let the stream publish the completed fake result before stop cancels its nap.
        try await Task.sleep(for: .milliseconds(100))
        let earlyFastBefore = FakeASR.lock.withLock { FakeASR.fastAudio.count }
        let checkedBefore = FakeASR.count
        let earlyResult = try await earlyFast.finish()
        check("already checked Whisper beats enabled fast finish", earlyResult == "Whisper already checked this ending." && FakeASR.count == checkedBefore)
        check("already checked Whisper starts no fast inference", FakeASR.lock.withLock { FakeASR.fastAudio.count } == earlyFastBefore)
        check("early reuse numeric outcome logged", Log.recorded.contains { $0.hasPrefix("ending tail: reused=1 outcome=1 ") })
        earlyFast.cancel()
        Transcriber.lastJob = 10

        let cleanedFast = Transcriber.Session(whisper: WhisperKit())
        cleanedFast.fastFinisher = AsrManager()
        let fastPCM = noise(333, 32000)
        push(fastPCM, to: cleanedFast)
        cleanedFast.silence(upTo: 8000)
        let fastCleanedPCM = cleanedFast.recorded
        _ = try await cleanedFast.finish()
        check("fast final gets cleaned PCM byte for byte", FakeASR.lock.withLock { FakeASR.fastAudio.last == fastCleanedPCM } && fastCleanedPCM.prefix(8000).allSatisfy { $0 == 0 })
        cleanedFast.silence(upTo: 16000)
        check("fast consumption seals cleanup", cleanedFast.recorded == fastCleanedPCM)
        cleanedFast.cancel()
        let failedFast = Transcriber.Session(whisper: WhisperKit())
        failedFast.fastFinisher = AsrManager(); push(fastPCM, to: failedFast)
        FakeASR.fastFails = true
        let beforeFallback = FakeASR.count
        _ = try await failedFast.finish()
        check("fast failure checks remaining speech once with Whisper", FakeASR.count == beforeFallback + 1)
        FakeASR.fastFails = false
        failedFast.cancel()
        let emptyFast = Transcriber.Session(whisper: WhisperKit())
        emptyFast.fastFinisher = AsrManager(); push(fastPCM, to: emptyFast)
        FakeASR.fastEmpty = true
        let beforeEmptyFallback = FakeASR.count
        let emptyRecovered = try await emptyFast.finish()
        check("empty fast result cannot lose nonempty speech", !emptyRecovered.isEmpty && FakeASR.count == beforeEmptyFallback + 1)
        FakeASR.fastEmpty = false
        emptyFast.cancel()

        let joinedFast = Transcriber.Session(whisper: WhisperKit())
        joinedFast.drafter = AsrManager(); joinedFast.fastFinisher = AsrManager()
        let headAudio = noise(334, 96000) + [Float](repeating: 0, count: 16000)
        FakeASR.text = "Whisper checked head."
        joinedFast.streamDrafts(); joinedFast.stream(Chunker())
        push(headAudio, to: joinedFast)
        check("ordinary Whisper head commits before fast ending", try await until { joinedFast.written.count == 1 })
        let checkedSamples = FakeASR.lock.withLock { FakeASR.whisperAudio.last!.count }
        let newTail = noise(335, 8000)
        push(newTail, to: joinedFast)
        FakeASR.text = "Fast complete tail."
        let joinedResult = try await joinedFast.finish()
        check("fast ending preserves checked head and joins new tail", joinedResult == "Whisper checked head. Fast complete tail.")
        check("fast input starts at exact committed boundary", FakeASR.lock.withLock { FakeASR.fastAudio.last == Array((headAudio + newTail).dropFirst(checkedSamples)) })
        joinedFast.cancel()

        let longFast = Transcriber.Session(whisper: WhisperKit())
        longFast.fastFinisher = AsrManager()
        let longHead = [Float](repeating: 0.1, count: 21 * 16000) + [Float](repeating: 0, count: 16000)
        FakeASR.text = "Checked first piece."
        longFast.stream(Chunker(minSeconds: 20))
        push(longHead, to: longFast)
        check("over twenty seconds committed by Whisper", try await until { longFast.written.count == 1 })
        let longCut = FakeASR.lock.withLock { FakeASR.whisperAudio.last!.count }
        push(newTail, to: longFast)
        FakeASR.text = "Fast last piece."
        let longResult = try await longFast.finish()
        check("long talk uses fast only for unchecked ending", longResult == "Checked first piece. Fast last piece."
              && FakeASR.lock.withLock { FakeASR.fastAudio.last == Array((longHead + newTail).dropFirst(longCut)) })
        longFast.cancel()

        let quietFast = Transcriber.Session(whisper: WhisperKit())
        quietFast.fastFinisher = AsrManager()
        FakeASR.text = "Checked first piece."
        quietFast.stream(Chunker(minSeconds: 20))
        push(longHead, to: quietFast)
        check("quiet ending starts after a checked long head", try await until { quietFast.written.count == 1 })
        push([Float](repeating: 0.0015, count: 16_000), to: quietFast)
        FakeASR.fastEmpty = true
        FakeASR.text = "Quiet last piece."
        let quietResult = try await quietFast.finish()
        check("empty fast result sends subthreshold PCM to Whisper", quietResult == "Checked first piece. Quiet last piece.")
        FakeASR.fastEmpty = false
        quietFast.cancel()

        // Actual checked-head sessions. The synthetic engine answers are deliberately different.
        for (name, addedAudio, enabled, fastText, whisperText, action, fastCalls, whisperCalls, expected) in [
            ("silence", [Float](repeating: 0, count: 1024), true, "Yeah.", "Yeah.", "skip", 0, 0, ""),
            ("below digital silence floor", [Float](repeating: 0.00009, count: 1024), false, "Yeah.", "Yeah.", "skip", 0, 0, ""),
            ("low noise", noise(336, 1024).map { $0 * 0.012 }, true, "Yeah.", "", "whisper", 1, 1, ""),
            ("Whisper silence", noise(337, 3200), true, "yEaH!", "", "whisper", 1, 1, ""),
            ("Whisper confirms", noise(338, 3200), true, "yEaH!", "Yeah.", "keep", 1, 1, "yEaH!"),
            ("Whisper cleans", noise(339, 3200), true, "yEaH!", "[Silence]", "whisper", 1, 1, ""),
            ("fast phrase", noise(340, 3200), true, "Yeah, send it.", "No.", "keep", 1, 0, "Yeah, send it."),
            ("slow engine", noise(341, 3200), false, "", "So, yeah.", "whisper", 0, 1, "So, yeah."),
        ] {
            let ending = Transcriber.Session(whisper: WhisperKit())
            ending.drafter = AsrManager()
            if enabled { ending.fastFinisher = AsrManager() }
            ending.hints = "ending prompt"
            FakeASR.text = "Checked head."
            ending.streamDrafts(); ending.stream(Chunker())
            push(headAudio, to: ending)
            check("tail \(name) has a checked head", try await until { ending.written.count == 1 })
            let cutSamples = FakeASR.lock.withLock { FakeASR.whisperAudio.last!.count }
            push(addedAudio, to: ending)
            let tailPCM = Array((headAudio + addedAudio).dropFirst(cutSamples))
            FakeASR.fastText = fastText
            FakeASR.text = whisperText
            let beforeFast = FakeASR.lock.withLock { FakeASR.fastAudio.count }
            let beforeWhisper = FakeASR.count
            let beforeLog = Log.recorded.count
            let result = try await ending.finish()
            let actualFast = FakeASR.lock.withLock { Array(FakeASR.fastAudio.dropFirst(beforeFast)) }
            let actualWhisper = FakeASR.lock.withLock { Array(FakeASR.whisperAudio.dropFirst(beforeWhisper)) }
            check("tail \(name) exact engine calls and PCM",
                  actualFast == Array(repeating: tailPCM, count: fastCalls)
                  && actualWhisper == Array(repeating: tailPCM, count: whisperCalls))
            check("tail \(name) output and piece",
                  ending.lastTail == expected && result == (expected.isEmpty ? "Checked head." : "Checked head. " + expected))
            if whisperCalls != 0 {
                check("tail \(name) ordinary Whisper prompt", FakeASR.lock.withLock { FakeASR.lastEndingPrompt == "ending prompt" })
            }
            let logs = Log.recorded.dropFirst(beforeLog).filter { $0.hasPrefix("ending tail check:") }
            let seconds = String(format: "%.3f", Double(tailPCM.count) / Double(Chunker.rate))
            let filler = fastCalls == 1 && whisperCalls == 1
            let words = filler ? 1 : (fastCalls == 1 ? 3 : 0)
            let peak = String(format: "%.6f", Double(tailPCM.map { abs($0) }.max() ?? 0))
            let recheck = filler ? (expected.isEmpty ? "dropped" : "confirmed") : "none"
            let recheckSeconds = filler ? seconds : "0.000"
            let padSamples = whisperCalls == 1 && !filler && tailPCM.count <= Chunker.rate ? 20_000 - tailPCM.count : 0
            let padSeconds = String(format: "%.3f", Double(padSamples) / Double(Chunker.rate))
            check("tail \(name) one numeric decision log",
                  logs.count == 1
                  && logs[0].hasPrefix("ending tail check: speech=\(action == "skip" ? 0 : 1) tail_s=\(seconds) peak=\(peak) ")
                  && logs[0].range(of: #" rms=[0-9]+\.[0-9]{6} "#, options: .regularExpression) != nil
                  && logs[0].hasSuffix("fast_words=\(words) filler=\(filler ? 1 : 0) action=\(action) recheck=\(recheck) recheck_s=\(recheckSeconds) pad_s=\(padSeconds)"))
            FakeASR.fastText = nil
            ending.cancel()
        }
        try await endingReviewChecks()

        let cancelledFast = Transcriber.Session(whisper: WhisperKit())
        cancelledFast.fastFinisher = AsrManager(); push(fastPCM, to: cancelledFast)
        FakeASR.fastDelay = 100
        let fastCount = FakeASR.lock.withLock { FakeASR.fastAudio.count }
        let cancelledRun = Task { try await cancelledFast.finish() }
        check("fast inference started before Escape", try await until { FakeASR.lock.withLock { FakeASR.fastAudio.count > fastCount } })
        cancelledFast.cancel()
        do { _ = try await cancelledRun.value; check("Escape must suppress fast result", false) }
        catch { check("Escape suppresses fast result", error is CancellationError) }
        FakeASR.fastDelay = 0

        // Tail staging must never put non-cooperative inference ahead of foreground work.
        Transcriber.lastJob = 0
        // Exercise ordinary decoding and keep the one-second no-decode boundary in its own check.
        let tailAudio = noise(992, 8000) + [Float](repeating: 0, count: 8_160)
        func staged(_ session: Transcriber.Session) async throws -> Bool {
            let logStart = Log.recorded.count
            session.drafter = AsrManager()
            push(tailAudio, to: session)
            session.stream(Chunker())
            return try await until { Log.recorded.dropFirst(logStart).contains { $0.hasPrefix("ending tail staged:") } }
        }
        FakeASR.text = "Checked synthetic tail."
        FakeASR.delay = 300
        FakeASR.ignoreCancellation = true
        let preparedLogStart = Log.recorded.count
        let prepared = Transcriber.Session(whisper: WhisperKit())
        let beforeStage = FakeASR.count
        check("tail PCM staged before stop", try await staged(prepared))
        check("staging starts no non-cooperative engine job", FakeASR.count == beforeStage)
        check("staging cannot hold gate", try await Transcriber.gate.acquire() == 0)
        await Transcriber.gate.release()
        let quietTail = [Float](repeating: 0, count: 1600)
        push(quietTail, to: prepared)
        let finalStart = FakeASR.count
        let finalTask = Task { try await prepared.finish() }
        check("foreground check starts at stop", try await until { FakeASR.count == finalStart + 1 })
        check("foreground running at stop has not published", prepared.lastTail.isEmpty)
        let preparedResult = try await finalTask.value
        check("running foreground check awaited once", preparedResult == "Checked synthetic tail." && FakeASR.count == finalStart + 1)
        check("quiet capture extension included byte for byte", FakeASR.lock.withLock { FakeASR.whisperAudio.last == tailAudio + quietTail })
        check("awaited outcome and zero line wait logged", Log.recorded.contains { $0 == "ending check: in line 0ms outcome=4" })
        check("staged PCM never reported as checked result reuse", !Log.recorded.dropFirst(preparedLogStart).contains { $0.hasPrefix("ending tail: reused=1") })
        let preparedAudio = prepared.recorded
        prepared.silence(upTo: preparedAudio.count)
        check("foreground consumption seals later cleanup", prepared.recorded == preparedAudio)
        prepared.cancel()

        let resumed = Transcriber.Session(whisper: WhisperKit())
        let resumedStart = FakeASR.count
        check("tail staged before partial-frame resumption", try await staged(resumed))
        push([0.1] + [Float](repeating: 0, count: 16), to: resumed)
        FakeASR.text = "Checked new syllable."
        check("new speech starts no stale inference", FakeASR.count == resumedStart)
        check("resumed speech checked exactly once", try await resumed.finish() == "Checked new syllable." && FakeASR.count == resumedStart + 1)
        check("new syllable present in final engine input", FakeASR.lock.withLock { FakeASR.whisperAudio.last == tailAudio + [0.1] + [Float](repeating: 0, count: 16) })
        check("stale outcome and zero line wait logged", Log.recorded.contains { $0 == "ending check: in line 0ms outcome=2" })
        resumed.cancel()

        // Another accepted press creates its own Session. It must leave the finishing one intact.
        let finishing = Transcriber.Session(whisper: WhisperKit())
        check("tail staged before another session", try await staged(finishing))
        let anotherPress = Transcriber.Session(whisper: WhisperKit())
        push([0.2], to: anotherPress)
        anotherPress.cancel() // a disposable new tap, with no real keys
        let pressLog = Log.recorded.count
        let pressCount = FakeASR.count
        check("other press leaves ending check intact", try await finishing.finish() == "Checked new syllable." && FakeASR.count == pressCount + 1)
        check("other press preserves staged identity", Log.recorded.dropFirst(pressLog).contains { $0 == "ending check: in line 0ms outcome=4" })
        finishing.cancel()

        // Speculation cannot seal cleanup, even without a foreground draft having consumed audio.
        let cleaned = Transcriber.Session(whisper: WhisperKit())
        check("tail staged before confirmed cleanup", try await staged(cleaned))
        let cleanedStart = FakeASR.count
        cleaned.silence(upTo: 100)
        check("staged PCM does not seal confirmed cleanup", cleaned.recorded.prefix(100).allSatisfy { $0 == 0 } && cleaned.recorded[100] == tailAudio[100])
        check("cleanup generation starts no stale inference", FakeASR.count == cleanedStart)
        check("cleanup invalidation gets one foreground check", try await cleaned.finish() == "Checked new syllable." && FakeASR.count == cleanedStart + 1)
        check("engine consumes cleaned generation", FakeASR.lock.withLock { FakeASR.whisperAudio.last == cleaned.recorded })
        cleaned.cancel()

        let echoCleaned = Transcriber.Session(whisper: WhisperKit())
        check("tail staged before measured media result", try await staged(echoCleaned))
        var cleanedPCM = tailAudio
        for i in 0..<100 { cleanedPCM[i] = 0 }
        let echoCount = FakeASR.count
        let mediaResult = MediaAudio.Result(samples: cleanedPCM, certain: true, cleaned: true, match: 1,
                                            diagnostics: MediaAudio.Diagnostics())
        check("measured cleanup accepted after staging", echoCleaned.acceptMediaResult(mediaResult, replacing: tailAudio.count))
        check("measured cleanup replaced staged generation", echoCleaned.recorded == cleanedPCM)
        check("measured cleanup final check runs once", try await echoCleaned.finish() == "Checked new syllable." && FakeASR.count == echoCount + 1)
        check("measured cleanup checked byte for byte", FakeASR.lock.withLock { FakeASR.whisperAudio.last == cleanedPCM })
        check("measured cleanup sealed by foreground consumption", !echoCleaned.acceptMediaResult(mediaResult, replacing: tailAudio.count))
        echoCleaned.cancel()

        let escaped = Transcriber.Session(whisper: WhisperKit())
        check("tail staged before Escape", try await staged(escaped))
        let escapeCount = FakeASR.count
        escaped.cancel()
        do { _ = try await escaped.finish(); check("Escape cannot finish", false) }
        catch { check("Escape cannot publish or run fresh ASR", FakeASR.count == escapeCount && escaped.lastTail.isEmpty) }

        let discarding = Transcriber.Session(whisper: WhisperKit())
        check("tail staged before foreground discard", try await staged(discarding))
        let discardCount = FakeASR.count
        let discardingTask = Task { try await discarding.finish() }
        check("foreground engine running before Escape", try await until { FakeASR.count == discardCount + 1 })
        discarding.cancel(); discardingTask.cancel()
        do { _ = try await discardingTask.value; check("inflight Escape cannot finish", false) }
        catch { check("non-cooperative foreground cannot publish after Escape", discarding.lastTail.isEmpty) }
        check("discarded foreground was awaited without duplicate job", FakeASR.count == discardCount + 1)
        check("discarded foreground releases gate", try await Transcriber.gate.acquire() == 0)
        await Transcriber.gate.release()

        // A separate foreground request cannot queue behind staged tail work, even with a slow engine.
        let waitingTail = Transcriber.Session(whisper: WhisperKit())
        check("another session tail staged", try await staged(waitingTail))
        let foregroundLog = Log.recorded.count
        let foregroundCount = FakeASR.count
        let foreground = Transcriber.Session(whisper: WhisperKit())
        push(tailAudio, to: foreground)
        check("separate foreground completes", try await foreground.finish() == "Checked new syllable.")
        check("staged tail did not add an inference ahead of foreground", FakeASR.count == foregroundCount + 1)
        check("separate foreground has zero added gate wait", Log.recorded.dropFirst(foregroundLog).contains { $0 == "ending check: in line 0ms outcome=0" })
        foreground.cancel(); waitingTail.cancel()

        // A four-second ordinary draft check becomes due after a stage. No speculative job may precede it.
        let drafting = Transcriber.Session(whisper: WhisperKit())
        check("tail staged before ordinary draft check", try await staged(drafting))
        let draftChecks = FakeASR.count
        let checkLock = NSLock()
        var checkedRanges: [Range<Int>] = []
        drafting.onCheck = { range, _ in checkLock.withLock { checkedRanges.append(range) } }
        push(noise(993, 4 * Chunker.rate) + [Float](repeating: 0, count: 8000), to: drafting)
        drafting.streamDrafts()
        check("ordinary draft check completes after resumed speech", try await until { checkLock.withLock { !checkedRanges.isEmpty } })
        check("ordinary draft never queued behind a speculative inference", FakeASR.count == draftChecks + 1)
        check("ordinary check advances checked boundary", drafting.checkedUpTo > 0)
        drafting.cancel()
        // Wait for the existing normal loop to leave, without running real ASR.
        try await Transcriber.gate.acquire(); await Transcriber.gate.release()

        // Paired baseline and staged paths use the same slow cancellation-ignoring engine and PCM.
        for resumedSpeech in [false, true] {
            for repetition in 0..<3 {
                Transcriber.lastJob = 10 // no staging, otherwise the same draft-mode Session path
                let baseline = Transcriber.Session(whisper: WhisperKit())
                baseline.drafter = AsrManager(); push(tailAudio, to: baseline)
                baseline.stream(Chunker())
                if resumedSpeech { push([0.1], to: baseline) }
                let baseLog = Log.recorded.count, baseCalls = FakeASR.count
                let baseStart = ProcessInfo.processInfo.systemUptime
                let baseResult = try await baseline.finish()
                let baselineMS = Log.ms(ProcessInfo.processInfo.systemUptime - baseStart)
                check("baseline one slow check", FakeASR.count == baseCalls + 1)
                check("baseline zero line wait", Log.recorded.dropFirst(baseLog).contains { $0 == "ending check: in line 0ms outcome=0" })
                baseline.cancel()
                Transcriber.lastJob = 0
                let candidate = Transcriber.Session(whisper: WhisperKit())
                check("paired tail staged", try await staged(candidate))
                if resumedSpeech { push([0.1], to: candidate) }
                let candidateLog = Log.recorded.count, candidateCalls = FakeASR.count
                let candidateStart = ProcessInfo.processInfo.systemUptime
                let candidateResult = try await candidate.finish()
                let candidateMS = Log.ms(ProcessInfo.processInfo.systemUptime - candidateStart)
                check("paired output equals baseline", candidateResult == baseResult)
                check("paired final exactly one slow check", FakeASR.count == candidateCalls + 1)
                check("paired foreground queue wait no longer than baseline", Log.recorded.dropFirst(candidateLog).contains { $0.hasPrefix("ending check: in line 0ms outcome=") })
                // Allow scheduling jitter, not another 300 ms engine job. Queue-wait equality is exact above.
                check("paired finish has no extra slow engine duration", candidateMS <= baselineMS + 80)
                print("slow-engine control: resumed=\(resumedSpeech ? 1 : 0) run=\(repetition) baseline_ms=\(baselineMS) staged_ms=\(candidateMS) added_line_ms=0")
                candidate.cancel()
            }
        }
        let priorityGate = Transcriber.Gate()
        check("idle foreground gate wait is zero", try await priorityGate.acquire() == 0)
        let cancelledWaiter = Task {
            do { try await priorityGate.acquire(); await priorityGate.release(); return false }
            catch { return true }
        }
        cancelledWaiter.cancel()
        check("cancelled waiter leaves foreground queue", await cancelledWaiter.value)
        await priorityGate.release()
        check("cancelled waiter never strands gate", try await priorityGate.acquire() == 0)
        await priorityGate.release()
        FakeASR.ignoreCancellation = false
        FakeASR.delay = 0
        Transcriber.lastJob = 10

        // A measured 25 ms post-key startup gap is blanked; it no longer makes the whole dictation abstain.
        for i in 9600..<10000 { mic[i] = user[i] }
        for i in 0..<16_000 { mic[i + 10000] = user[i + 10000] + video[i] }
        let uncertain = Transcriber.Session(whisper: WhisperKit())
        push(mic, to: uncertain)
        uncertain.mediaEcho(video, unreferencedPrefix: 9600)
        let early = "Yesterday was sunny please tell me what send report"
        check("uncovered prefix kept", await uncertain.echoStripped(early) == early)
        check("startup gap permits typing", uncertain.settledForLoops)
        check("only measured startup gap blanked", uncertain.recorded.prefix(10000).allSatisfy { $0 == 0 }
              && uncertain.recorded[10000..<10480].contains { $0 != 0 })
        uncertain.cancel()
        let oneWord = Transcriber.Session(whisper: WhisperKit())
        push(mic, to: oneWord); oneWord.mediaEcho(video, unreferencedPrefix: 9600)
        check("one-word uncertain prefix keeps every word", await oneWord.echoStripped("Wait please tell me what happened") == "Wait please tell me what happened")
        check("matching user words still permit typing", oneWord.settledForLoops)
        oneWord.cancel()
        let failed = Transcriber.Session(whisper: WhisperKit())
        push(mic, to: failed)
        failed.mediaEcho([Float](repeating: 0, count: 5000))
        check("reference failure keeps words", await failed.echoStripped("My first words stay") == "My first words stay")
        check("reference failure permits typing", failed.settledForLoops)
        check("reference failure keeps original audio", failed.recorded == mic)
        failed.cancel()

        // D-1400 covers every helper reason, including a future reason the delivery layer does not know.
        // Deliberately supply blank candidate output: an unsure result must still retain the original mic.
        FakeASR.text = "User opening words stay"
        let reasons = [__UNSURE_REASONS__]
        var pending: [(String, Transcriber.Session, Calls)] = []
        func start(_ reason: String, _ s: Transcriber.Session) {
            let calls = Calls()
            s.onDraft = { _, text in calls.draft(text) }
            s.onCheck = { _, text in calls.check(text) }
            s.drafter = AsrManager(); s.streamDrafts(); s.stream(Chunker())
            pending.append((reason, s, calls))
        }
        for reason in reasons {
            let s = Transcriber.Session(whisper: WhisperKit())
            s.holdForMedia(); push(mic, to: s)
            var diagnostic = MediaAudio.Diagnostics(); diagnostic.reason = reason
            let result = MediaAudio.Result(samples: [Float](repeating: 0, count: mic.count), certain: false, cleaned: true, match: 0.2, diagnostics: diagnostic)
            check("unsure result accepted \(reason)", s.acceptMediaResult(result, replacing: mic.count))
            check("unsure keeps original \(reason)", s.recorded == mic && s.settledForLoops)
            check("unsure reason logged \(reason)", Log.recorded.contains { $0.contains("unsure, typed anyway") && $0.contains("reason=\(reason),") })
            start(reason, s)
        }
        for reason in ["chromePauseFailed", "unusableVideoReference", "pressEndedBeforeMediaDecision", "mediaCleanerUnavailable", "uncheckedVideo"] {
            let s = Transcriber.Session(whisper: WhisperKit())
            s.holdForMedia(); push(mic, to: s)
            s.mediaUnchecked(reason: reason); s.mediaSettled()
            check("unchecked keeps original \(reason)", s.recorded == mic && s.settledForLoops)
            check("unchecked logged \(reason)", Log.recorded.contains { $0.contains("unsure, typed anyway; reason=\(reason)") })
            start(reason, s)
        }
        let timeout = Transcriber.Session(whisper: WhisperKit())
        timeout.holdForMedia(at: Date().addingTimeInterval(-6)); push(mic, to: timeout)
        check("timeout releases typing", timeout.settledForLoops)
        timeout.mediaEcho(video, through: mic.count + 16000, unreferencedPrefix: 9600)
        timeout.silence(upTo: mic.count)
        check("late decision cannot blank timed-out audio", timeout.recorded == mic)
        start("timeout", timeout)

        let inFlight = Transcriber.Session(whisper: WhisperKit())
        inFlight.holdForMedia(); push(mic, to: inFlight)
        inFlight.mediaEcho(video, through: mic.count + 16000, unreferencedPrefix: 9600)
        inFlight.holdForMedia(at: Date().addingTimeInterval(-6))
        check("timeout releases in-flight preparation", inFlight.settledForLoops)
        check("timeout does not await late cleanup", await inFlight.echoStripped("User opening words stay") == "User opening words stay")
        start("inFlightTimeout", inFlight)

        let cancelled = Transcriber.Session(whisper: WhisperKit())
        cancelled.holdForMedia(); push(mic, to: cancelled)
        let cancelledCalls = Calls()
        cancelled.drafter = AsrManager()
        cancelled.onDraft = { _, text in cancelledCalls.draft(text) }
        cancelled.onCheck = { _, text in cancelledCalls.check(text) }
        cancelled.streamDrafts(); cancelled.stream(Chunker()); cancelled.cancel()
        cancelled.mediaUnchecked(reason: "chromePauseFailed")

        try await Task.sleep(for: .milliseconds(1600))
        for (reason, s, calls) in pending {
            check("draft typed for \(reason)", calls.lock.withLock { calls.drafts.contains("User opening words stay") })
            check("check typed for \(reason)", calls.lock.withLock { calls.checks.contains("User opening words stay") })
            check("final text delivered for \(reason)", try await s.finish().contains("User opening words stay"))
            check("all original audio retained for \(reason)", s.recorded == mic)
        }
        check("cancel still suppresses drafts and checks", cancelledCalls.lock.withLock { cancelledCalls.drafts.isEmpty && cancelledCalls.checks.isEmpty })

        for cancelByKey in [false, true] {
            var gesture = TalkKeyState()
            let pending = TalkCapture<[Float]>(maxFrames: 48_000)
            let target = Transcriber.Session(whisper: WhisperKit())
            let start = noise(444, 4000), gap = noise(445, 4000)
            _ = gesture.event(key: 63, down: true, at: 0)
            pending.append(start, frames: start.count)
            _ = gesture.event(key: 63, down: false, at: 0.1)
            pending.append(gap, frames: gap.count)
            check("pending tap never feeds engine", target.recorded.isEmpty)
            let action = cancelByKey ? gesture.otherKey(at: 0.2) : gesture.expireTap(at: 0.6)
            check("single tap or other-key cancellation is explicit", action == .cancel)
            pending.discard()
            check("cancelled first-tap audio is not delivered", !pending.activate { push($0, to: target) } && target.recorded.isEmpty)
            target.cancel()
        }
        var gesture = TalkKeyState()
        let pendingTap = TalkCapture<[Float]>(maxFrames: 48_000)
        let promoted = Transcriber.Session(whisper: WhisperKit())
        let firstTap = noise(446, 4000), gap = noise(447, 4000), secondTap = noise(448, 4000)
        _ = gesture.event(key: 63, down: true, at: 0)
        pendingTap.append(firstTap, frames: firstTap.count)
        _ = gesture.event(key: 63, down: false, at: 0.1)
        pendingTap.append(gap, frames: gap.count)
        check("double tap resumes original capture", gesture.event(key: 63, down: true, canBegin: false, at: 0.2) == .resume)
        pendingTap.append(secondTap, frames: secondTap.count)
        check("second release confirms same capture", gesture.event(key: 63, down: false, at: 0.3) == .handsFree)
        check("double tap replays first samples once", pendingTap.activate { push($0, to: promoted) } && promoted.recorded == firstTap + gap + secondTap)
        promoted.cancel()

        // A slow target must leave opening PCM buffered, not start a draft without its start-box protection.
        var targetWait = StartTargetWait(at: 0)
        let slowCapture = TalkCapture<[Float]>(maxFrames: 48_000)
        let slowSession = Transcriber.Session(whisper: WhisperKit())
        slowCapture.append(firstTap, frames: firstTap.count)
        check("slow target holds transcription past 300ms", targetWait.result(found: false, unchanged: true, at: 0.3) == .wait && slowSession.recorded.isEmpty)
        slowCapture.append(gap, frames: gap.count)
        check("slow target accepted at 1.4 seconds", targetWait.result(found: true, unchanged: true, at: 1.4) == .adopt)
        check("slow discovery retains all opening PCM once", slowCapture.activate { push($0, to: slowSession) } && slowSession.recorded == firstTap + gap)
        check("late target cannot replay opening PCM", targetWait.result(found: true, unchanged: true, at: 2) == .wait && !slowCapture.activate { push($0, to: slowSession) })
        slowSession.cancel()
        for byOtherKey in [true, false] {
            var delivery = DictationDelivery()
            delivery.begin(); delivery.confirm()
            let finishingA = delivery.current
            var key = TalkKeyState()
            _ = key.event(key: 63, down: true, at: 0)
            delivery.begin()
            _ = key.event(key: 63, down: false, at: 0.1)
            check("finishing tap cancellation classified", (byOtherKey ? key.otherKey(at: 0.2) : key.expireTap(at: 0.6)) == .cancel)
            check("finishing delivery survives pending tap", delivery.cancel(disposableTap: true) && delivery.current == finishingA)
        }

        // Recording keeps everything between the loudness decision and Chrome's eventual answer.
        let recording = Recording(continuous: true)
        recording.add([Float](repeating: 0.1, count: 4000), rate: 16000)
        recording.add([Float](repeating: 0.2, count: 9200), rate: 16000) // 575 ms answer gap
        check("Chrome answer gap captured", recording.mono16k().count == 13_200)
        await withCheckedContinuation { c in recording.waitForQuiet { _ in c.resume() } }
        check("quiet closes continuous recording", recording.isClosed && !recording.truncated)

        for duration in [0.05, 0.15, 0.299] {
            var key = TalkKeyState()
            _ = key.event(key: 63, down: true, at: 10)
            _ = key.event(key: 63, down: false, at: 10 + duration)
            check("quick tap never owns pause at 300 ms", !key.active && !key.handsFree)
        }
        print("quick tap: pause calls before 0, after 0; no delivered dictation by design")
        print("\(count) Session/Recording integration checks passed (synthetic ASR, no hardware)")
    }
}
'''

with tempfile.TemporaryDirectory(prefix="first-words-", dir=ROOT / ".build") as tmp:
    tmp = Path(tmp)
    source = tmp / "Harness.swift"
    helper = (ROOT / "Sources/VoiceCore/MediaAudio.swift").read_text()
    reasons = sorted(set(re.findall(r'unchanged\("([^"]+)"', helper)) - {"quietPreRollNoMeasuredEcho", "noMeasuredEcho"})
    reasons += ["middleBand", "futureUnknownReason"]
    tests = tests.replace("__WIRING_CHECKS__", str(len(wiring_checks)))
    tests = tests.replace("__UNSURE_REASONS__", ", ".join(json.dumps(reason) for reason in reasons))
    pause_checks = "\n".join((ROOT / ("Sources/redpen-voice-test/" + name)).read_text().replace("import VoiceCore", "") for name in ["BrowserDiscoveryChecks.swift", "BrowserPauseChecks.swift"])
    tests = tests.replace('        print("quick tap:', '        browserPauseChecks { name, ok, detail in check(name + detail, ok) }\n        print("quick tap:')
    finish_checks = (ROOT / "Sources/redpen-voice-test/FinishInBoxChecks.swift").read_text().replace("import VoiceCore", "")
    tests = tests.replace('        print("quick tap:', '        finishInBoxChecks(check)\n        print("quick tap:')
    bar_checks = (ROOT / "Sources/redpen-voice-test/BarClickChecks.swift").read_text().replace("import VoiceCore", "")
    tests = tests.replace('        print("quick tap:', '        barClickChecks(check)\n        print("quick tap:')
    click_adapter = (ROOT / "tools/bar-click-harness.swift").read_text().replace("__DRAFT_QUIET__", block(app_source, "private func draftQuiet("))
    click_adapter = click_adapter.replace("__DRAFT_BLOCKED__", "@discardableResult " + block(app_source, "private func draftBlocked("))
    tests = tests.replace('        print("quick tap:', '        await runBarClickAdapterChecks(check)\n        print("quick tap:')
    click_continue = block(insert_source, "static func canCompleteDraftAfterClick(")
    field_adapter = block(insert_source, "static func returnField()")
    return_adapter = block(insert_source, "static func verifiedReturnTarget(")
    typing_chunks = block(insert_source, "static func typingChunks(")
    undo_adapter = block(insert_source, "static func undoLast(")
    remember_adapter = block(insert_source, "static func remember(")
    source.write_text(bar_checks + "\n" + finish_checks + "\n" + pause_checks + "\n" + stubs.replace("__PRODUCTION_GATE__", gate).replace("__PRODUCTION_WHISPER_INPUT__", whisper_input) + session + "\n}\n" + recording + insert_stubs + replacement_adapter + "\n" + text_adapter + "\n" + finishing_adapter + "\n" + position_adapter + "\n" + takeback_adapter + "\n" + field_adapter + "\n" + return_adapter + "\n" + typing_chunks + "\n" + remember_adapter + "\n" + undo_adapter + "\n" + click_continue + "\n}\n" + click_adapter + "\n" + tests)
    core = ROOT / "Sources/VoiceCore"
    files = [core / name for name in ["BrowserMedia.swift", "BrowserActionReport.swift", "BrowserPauseOperation.swift", "BrowserResumeOperation.swift", "MediaPauseOwnership.swift", "MediaHold.swift", "MediaEcho.swift", "MediaAudio.swift", "MediaOpening.swift", "MediaGate.swift", "Chunker.swift", "DraftChunker.swift",
                                    "Silence.swift", "FocusGate.swift", "CheckedTail.swift", "EndingTail.swift", "BoxText.swift", "FinishInBox.swift", "Fit.swift", "TalkingWords.swift", "EnterSend.swift", "LongTalk.swift", "BoxMatch.swift", "DictationEnding.swift", "TalkKeyState.swift", "DictationDelivery.swift", "TalkTimingTrace.swift", "TalkCapture.swift", "StartTargetWait.swift", "FastFinish.swift", "EditWait.swift", "SerialEdits.swift", "EditBoundary.swift", "DraftSafety.swift", "OwnWindowClicks.swift", "DraftInput.swift", "Names.swift", "Fillers.swift", "InsertMemory.swift"]]
    subprocess.run(["xcrun", "swiftc", "-O", "-parse-as-library", "-swift-version", "5", str(source),
                    *map(str, files), "-o", str(tmp / "check")], cwd=ROOT, check=True)
    fixtures = ROOT / "tools/fixtures"
    subprocess.run([str(tmp / "check"), str(fixtures)], cwd=ROOT, check=True, env=os.environ)
