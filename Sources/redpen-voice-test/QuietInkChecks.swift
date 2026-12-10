import VoiceCore

func quietInkChecks(_ check: (String, Bool) -> Void) {
    check("quietInk.fixedFilaments", QuietInkMotion.restingWidth == 88 && QuietInkMotion.filamentWidth == 96)
    check("quietInk.activeFrameInterval", QuietInkMotion.frameInterval == 1.0 / 60)
    let initial = QuietInkMotion.settled(at: 0, reducedMotion: false)
    let settling = QuietInkMotion.settled(at: 0.12, reducedMotion: false)
    let settled = QuietInkMotion.settled(at: 0.25, reducedMotion: false)
    check("quietInk.dampedSettle", initial == 0 && settling > initial && settling < settled && settled == 1)
    let earlyBead = QuietInkMotion.bead(at: 0.5, reducedMotion: false)
    let lateBead = QuietInkMotion.bead(at: 1.1, reducedMotion: false)
    check("quietInk.beadGlides", QuietInkMotion.bead(at: 0.12, reducedMotion: false) == nil &&
          (earlyBead ?? 1) < (lateBead ?? 0))
    check("quietInk.reducedMotionFinishing", QuietInkMotion.settled(at: 0, reducedMotion: true) == 1 &&
          QuietInkMotion.bead(at: 0.5, reducedMotion: true) == nil)

    for handsFree in [false, true] {
        func done(_ age: Double, reduced: Bool = false) -> QuietInkMotion.Completion {
            QuietInkMotion.completion(at: age, handsFree: handsFree, reducedMotion: reduced)
        }
        let name = handsFree ? "handsFree" : "hold"
        let duration = QuietInkMotion.completionDuration(handsFree: handsFree)
        let half = done(duration / 2)
        check("quietInk.\(name).gather", done(0).filamentWidth == 96 && done(0).dropRadius == 0 &&
              half.filamentWidth == 0 && half.dropRadius == 4)
        check("quietInk.\(name).ringCount", half.ripples.count == (handsFree ? 2 : 1))
        check("quietInk.\(name).fitsWithoutClipping", half.ripples.allSatisfy {
            $0.radius + $0.width / 2 < QuietInkMotion.completionHeight / 2
        })
        check("quietInk.\(name).durationAndFade", duration == (handsFree ? 0.95 : 0.70) &&
              done(duration).opacity == 0 && done(duration).ripples.isEmpty)
        check("quietInk.\(name).reducedMotion", done(0, reduced: true).dropRadius == 4 &&
              done(duration / 2, reduced: true).ripples.isEmpty)
    }
}
