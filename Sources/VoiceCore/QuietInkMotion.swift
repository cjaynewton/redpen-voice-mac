import Foundation
import CoreGraphics

/// Timing and geometry shared by the native HUD and its deterministic checks.
public enum QuietInkMotion {
    public static let frameInterval = 1.0 / 60
    public static let visibilityDuration = 0.12
    public static let restingSize = CGSize(width: 118, height: 22)
    public static let talkingSize = CGSize(width: 152, height: 46)
    public static let finishingSize = CGSize(width: 132, height: 34)
    public static let controlsSize = CGSize(width: 382, height: 54)
    public static let noticeSize = CGSize(width: 404, height: 54)

    public static let detailsFadeDuration = 0.08
    public static let doneEntrance = 0.065
    public static let doneFadeStart = 0.19
    public static let doneDuration = 0.34
    public static let doneRestDelay = 0.06

    public struct DoneAppearance {
        public let mint: CGFloat
        public let checkScale: CGFloat
        public let opacity: CGFloat
    }

    public static func doneAppearance(age: Double, reducedMotion: Bool) -> DoneAppearance {
        let mint = reducedMotion ? 1 : easeOut(age / doneEntrance)
        let fade = (age - doneFadeStart) / (doneDuration - doneFadeStart)
        let opacity = age >= doneDuration ? 0 : reducedMotion ? 1 : 1 - eased(fade)
        return DoneAppearance(mint: mint, checkScale: 0.8 + 0.2 * mint, opacity: opacity)
    }

    public static func scanPosition(age: Double, reducedMotion: Bool) -> CGFloat? {
        guard !reducedMotion else { return nil }
        return 0.5 - 0.44 * cos(max(0, age) * 3.5 + 0.35)
    }

    public static func easeOut(_ progress: Double) -> CGFloat {
        CGFloat(1 - pow(1 - unit(progress), 3))
    }

    public static func eased(_ progress: Double) -> CGFloat { CGFloat(smooth(progress)) }
    public static let restingWidth: CGFloat = 88
    public static let filamentWidth: CGFloat = 96
    public static let completionHeight: CGFloat = 72

    public static func listeningLevel(_ current: CGFloat, toward target: CGFloat, elapsed: Double) -> CGFloat {
        let response = target > current ? 0.028 : 0.165
        return current + (target - current) * CGFloat(1 - exp(-elapsed / response))
    }

    public static func completionDuration(handsFree: Bool) -> Double {
        handsFree ? 0.95 : 0.70
    }

    public static func settled(at age: Double, reducedMotion: Bool) -> CGFloat {
        if reducedMotion || age >= 0.25 { return 1 }
        // The reference spring (140 stiffness, 16 damping) sampled over its first rise.
        let t = max(0, age) * 1.2
        let frequency = sqrt(140.0 - 64.0)
        return CGFloat(unit(1 - exp(-8 * t) * (cos(frequency * t) + 8 / frequency * sin(frequency * t))))
    }

    public static func bead(at age: Double, reducedMotion: Bool) -> CGFloat? {
        guard !reducedMotion, age >= 0.25 else { return nil }
        let cycle = ((age - 0.25) / 1.1).truncatingRemainder(dividingBy: 1)
        return CGFloat(smooth(cycle))
    }

    public struct Ripple {
        public let radius: CGFloat
        public let opacity: CGFloat
        public let width: CGFloat
    }

    public struct Completion {
        public let filamentWidth: CGFloat
        public let dropRadius: CGFloat
        public let opacity: CGFloat
        public let ripples: [Ripple]
    }

    public static func completion(at age: Double, handsFree: Bool, reducedMotion: Bool) -> Completion {
        let u = unit(age / completionDuration(handsFree: handsFree))
        if reducedMotion {
            return Completion(filamentWidth: 0, dropRadius: 4, opacity: u < 1 ? 1 : 0, ripples: [])
        }
        let gathered = smooth(u / (handsFree ? 0.28 : 0.36))
        let fadeStart = handsFree ? 0.78 : 0.72
        let opacity = CGFloat(1 - smooth((u - fadeStart) / (1 - fadeStart)))
        let rings = handsFree
            ? [ripple(u, start: 0.24, span: 0.46, reach: 29), ripple(u, start: 0.41, span: 0.46, reach: 27)]
            : [ripple(u, start: 0.30, span: 0.48, reach: 25)]
        return Completion(filamentWidth: filamentWidth * (1 - CGFloat(gathered)),
                          dropRadius: 4 * CGFloat(smooth((u - 0.24) / 0.14)), opacity: opacity,
                          ripples: rings.compactMap { $0 })
    }

    private static func ripple(_ u: Double, start: Double, span: Double, reach: CGFloat) -> Ripple? {
        let t = (u - start) / span
        guard t > 0, t < 1 else { return nil }
        return Ripple(radius: 5 + reach * CGFloat(1 - pow(1 - t, 3)),
                      opacity: CGFloat(0.80 * (1 - t)), width: 1.5 - CGFloat(t) * 0.75)
    }

    private static func unit(_ x: Double) -> Double { min(1, max(0, x)) }
    private static func smooth(_ x: Double) -> Double {
        let t = unit(x)
        return t * t * (3 - 2 * t)
    }
}
