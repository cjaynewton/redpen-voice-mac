import VoiceCore

func endingTailChecks(_ report: (String, Bool, String) -> Void) {
    func check(_ name: String, _ passed: Bool) { report(name, passed, "") }
    let head = tone(5)
    let silence = EndingTail(head + [Float](repeating: 0, count: 8_544), from: head.count)
    check("endingTail.silence", silence.action == .skip)
    let room = EndingTail(head + tone(0.591).map { $0 * 0.004 }, from: head.count)
    check("endingTail.roomNoiseReachesEngine", room.action == .whisper)
    let belowFloor = EndingTail(head + [Float](repeating: 0.00009, count: 480), from: head.count)
    check("endingTail.belowDigitalSilenceFloor", belowFloor.action == .skip)
    let atFloor = EndingTail(head + [Float](repeating: 0.0001, count: 480), from: head.count)
    check("endingTail.atDigitalSilenceFloor", atFloor.action == .whisper)
    check("endingTail.emptyAfterCut", EndingTail(head, from: head.count).action == .skip)
    check("endingTail.wholeDictation", EndingTail(hush(0.5), from: 0).action == .whisper)
    let word = EndingTail(head + hush(0.1) + tone(0.15).map { $0 * 0.2 }, from: head.count)
    check("endingTail.quieterWord", word.hasSpeech && word.action == .whisper)
    let partial = EndingTail(head + tone(0.02), from: head.count)
    check("endingTail.finalPartialFrame", partial.hasSpeech && partial.action == .whisper)
    var clipped = [Float](repeating: 0, count: 472)
    clipped[clipped.count - 1] = 0.01
    let lastPeak = EndingTail(head + clipped, from: head.count)
    check("endingTail.lastPeakMatters", lastPeak.hasSpeech && lastPeak.action == .whisper)
    check("endingTail.partialFrameLevelsLogged", lastPeak.logLine.contains("peak=0.010000 rms=0.000460"))
    let sustained = EndingTail(head + [Float](repeating: 0.002, count: 480), from: head.count)
    check("endingTail.quietSustainedSignalReachesEngine", sustained.hasSpeech && sustained.action == .whisper)
    let unclear = EndingTail(head + [.nan], from: head.count)
    check("endingTail.nonFiniteGoesToEngine", unclear.action == .whisper)
    for filler in [" Yeah. ", "YES?", "yEp!", "Okay…", "(OK)", "“ MM ”", "Mm‑hmm.", "UH–HUH!"] {
        var tail = word
        check("endingTail.verifyFiller.\(filler)", !tail.keepFast(filler) && tail.action == .whisper)
    }
    for phrase in ["Yeah, send it.", "So, yeah.", "Yes. Yeah.", "Yeah, okay."] {
        var tail = word
        check("endingTail.keepPhrase.\(phrase)", tail.keepFast(phrase) && tail.action == .keep)
    }
    let boundary = head + tone(1.5)
    var at = EndingTail(boundary, from: head.count)
    var over = EndingTail(boundary + [0.3], from: head.count)
    check("endingTail.fillerAtLimit", !at.keepFast("Yeah."))
    check("endingTail.fillerOverLimit", over.keepFast("Yeah."))
    check("endingTail.numericLog", silence.logLine == "ending tail check: speech=0 tail_s=0.534 peak=0.000000 rms=0.000000 fast_words=0 filler=0 action=skip recheck=none recheck_s=0.000 pad_s=0.000")
}
