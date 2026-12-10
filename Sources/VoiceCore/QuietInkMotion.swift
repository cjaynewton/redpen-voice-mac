import Foundation
import CoreGraphics

/// Timing and geometry shared by the native HUD and its deterministic checks.
public enum QuietInkMotion {
    public static let frameInterval = 1.0 / 60
    public static let restingWidth: CGFloat = 88
    public static let filamentWidth: CGFloat = 96
    public static let completionHeight: CGFloat = 72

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
