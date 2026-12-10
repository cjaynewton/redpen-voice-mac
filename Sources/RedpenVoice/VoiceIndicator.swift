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

    /// Matches the accepted preview at 116 x 40 points. Amplitude is microphone-driven;
    /// phase only gives that amplitude a smooth flow. Quiet input holds a still, fine mark.
    static func points(shape: Shape, stroke: Int, level: CGFloat, phase: Double,
                       reducedMotion: Bool) -> [CGPoint] {
        let strength = sqrt(min(1, max(0, level.isFinite ? level : 0)))
        let amplitude: CGFloat = reducedMotion ? 6 : 1.2 + strength * 15.5
        let motion = reducedMotion || strength < 0.035 || !phase.isFinite
            ? 0 : phase.truncatingRemainder(dividingBy: 20 * .pi)
        return (0...64).map { i in
            let u = CGFloat(i) / 64
            let x = 58 + (u - 0.5) * 100
            switch shape {
            case .ribbon:
                let envelope = pow(sin(u * .pi), 0.78)
                let wave = 0.66 * sin(u * 13.5 - motion * 4.2) +
                    0.24 * sin(u * 23 - motion * 3.1 + 0.8) +
                    0.10 * sin(u * 7.5 - motion * 2 + 1.9)
                return CGPoint(x: x, y: 20 + amplitude * envelope * wave)
            case .strokes:
                let sx = 58 + CGFloat(stroke - 1) * 22 + (u - 0.5) * 9
                let h = 2 + amplitude * (stroke == 1 ? 0.87 : 0.59)
                return CGPoint(x: sx + sin(u * .pi), y: 20 + (1 - 2 * u) * h)
            case .thread:
                let envelope = pow(sin(u * .pi), 1.25)
                let strand: CGFloat = stroke == 0 ? 1 : -1
                let wave = sin(u * 15 - motion * 3.8 + CGFloat(stroke) * 0.65)
                return CGPoint(x: 58 + (u - 0.5) * 86,
                               y: 20 + strand * (1 + amplitude * 0.72) * envelope * wave)
            }
        }
    }
}
