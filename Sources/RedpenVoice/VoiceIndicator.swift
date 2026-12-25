import AppKit

/// Appearance-only preferences. These never migrate or rewrite the dictation configuration.
enum VoiceIndicator {
    static let shapeKey = "VoiceIndicator.shape"
    static let colourKey = "VoiceIndicator.colour"
    static let defaultColour = "FF574B"
    enum Shape: String, CaseIterable { case ribbon, strokes, thread
        var title: String { rawValue.capitalized }
    }
    static func shape(_ defaults: UserDefaults) -> Shape {
        Shape(rawValue: defaults.string(forKey: shapeKey) ?? "") ?? .ribbon
    }
    static func colour(_ value: String) -> NSColor {
        let hex = value.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        let number = hex.count == 6 ? UInt32(hex, radix: 16) : nil
        let rgb = number ?? 0xFF574B
        return NSColor(srgbRed: CGFloat(rgb >> 16 & 255) / 255,
                       green: CGFloat(rgb >> 8 & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
    static func hex(_ colour: NSColor) -> String {
        guard let rgb = colour.usingColorSpace(.sRGB) else { return defaultColour }
        return String(format: "%02X%02X%02X", Int((rgb.redComponent * 255).rounded()),
                      Int((rgb.greenComponent * 255).rounded()), Int((rgb.blueComponent * 255).rounded()))
    }

    /// Lift dark picker colours toward white until they reach 4.5:1 against obsidian.
    /// The stored colour stays the picker value.
    static func legibleInk(_ colour: NSColor, on surface: NSColor) -> NSColor {
        guard let rgb = colour.usingColorSpace(.sRGB) else { return self.colour(defaultColour) }
        let floor = 4.5 * (luminance(surface) + 0.05) - 0.05
        guard luminance(rgb) < floor else { return rgb }
        var low: CGFloat = 0, high: CGFloat = 1
        for _ in 0..<12 {
            let middle = (low + high) / 2
            if luminance(lift(rgb, by: middle)) < floor { low = middle }
            else { high = middle }
        }
        return lift(rgb, by: high)
    }

    static func luminance(_ rgb: NSColor) -> CGFloat {
        func linear(_ component: CGFloat) -> CGFloat {
            component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
    }

    private static func lift(_ rgb: NSColor, by amount: CGFloat) -> NSColor {
        NSColor(srgbRed: rgb.redComponent + (1 - rgb.redComponent) * amount,
                green: rgb.greenComponent + (1 - rgb.greenComponent) * amount,
                blue: rgb.blueComponent + (1 - rgb.blueComponent) * amount, alpha: 1)
    }

    /// Amplitude follows the mic, with a continuous low phase during pauses.
    static func points(shape: Shape, stroke: Int, level: CGFloat, phase: Double,
                       reducedMotion: Bool, resting: Bool = false) -> [CGPoint] {
        let strength = reducedMotion ? 0.36 : sqrt(min(1, max(0, level.isFinite ? level : 0)))
        let amplitude: CGFloat = resting ? 0.25 : reducedMotion ? 6 : 1.9 + strength * 12.2
        let motion = reducedMotion || !phase.isFinite ? 0 : phase
        let width: CGFloat = resting ? 84 : 106
        return (0...64).map { i in
            let u = CGFloat(i) / 64
            let x = (u - 0.5) * width
            switch shape {
            case .ribbon:
                let envelope = pow(sin(u * .pi), 0.78)
                let wave = 0.64 * sin(u * 13 - motion * 4.2) +
                    0.25 * sin(u * 22 - motion * 3 + 0.85) +
                    0.11 * sin(u * 7.2 - motion * 1.9 + 1.9)
                return CGPoint(x: x, y: amplitude * envelope * wave)
            case .strokes:
                let index = CGFloat(stroke - 1)
                let spacing = resting ? 22 : 22 + 4 * strength
                let lean: CGFloat = resting ? 5 : 4
                let h = (resting ? 3 : 4.8 + 8.2 * strength) * (stroke == 1 ? 1.18 : 0.82)
                let drift = resting ? 0 : sin(motion * 3.4 - CGFloat(stroke) * 0.95) * (0.5 + amplitude * 0.20)
                return CGPoint(x: index * spacing + (2 * u - 1) * lean, y: (1 - 2 * u) * h + drift)
            case .thread:
                let envelope = pow(sin(u * .pi), 1.15)
                let strand: CGFloat = stroke == 0 ? 1 : -1
                let wave = sin(u * 14 - motion * 3.6 + CGFloat(stroke) * 0.72)
                return CGPoint(x: x, y: strand * (resting ? 0.9 : 1.5 + amplitude * 0.75) * envelope * wave)
            }
        }
    }
}
