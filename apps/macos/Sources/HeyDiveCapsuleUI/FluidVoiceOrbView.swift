import SwiftUI

public struct VoicePalette {
    public let primary: Color
    public let secondary: Color
    public let glow: Color

    public static func forVoice(_ voiceId: String) -> VoicePalette {
        switch voiceId.lowercased() {
        case "marin":
            return VoicePalette(
                primary: Color(red: 0.20, green: 0.83, blue: 0.60),
                secondary: Color(red: 0.02, green: 0.71, blue: 0.83),
                glow: Color(red: 0.20, green: 0.83, blue: 0.60)
            )
        case "cove":
            return VoicePalette(
                primary: Color(red: 0.22, green: 0.74, blue: 0.97),
                secondary: Color(red: 0.39, green: 0.40, blue: 0.95),
                glow: Color(red: 0.22, green: 0.74, blue: 0.97)
            )
        case "shimmer":
            return VoicePalette(
                primary: Color(red: 0.75, green: 0.52, blue: 0.99),
                secondary: Color(red: 0.96, green: 0.45, blue: 0.71),
                glow: Color(red: 0.75, green: 0.52, blue: 0.99)
            )
        case "ash":
            return VoicePalette(
                primary: Color(red: 0.96, green: 0.62, blue: 0.04),
                secondary: Color(red: 0.94, green: 0.27, blue: 0.27),
                glow: Color(red: 0.96, green: 0.62, blue: 0.04)
            )
        case "coral":
            return VoicePalette(
                primary: Color(red: 0.98, green: 0.44, blue: 0.52),
                secondary: Color(red: 0.98, green: 0.57, blue: 0.24),
                glow: Color(red: 0.98, green: 0.44, blue: 0.52)
            )
        case "sage":
            return VoicePalette(
                primary: Color(red: 0.29, green: 0.87, blue: 0.50),
                secondary: Color(red: 0.08, green: 0.72, blue: 0.65),
                glow: Color(red: 0.29, green: 0.87, blue: 0.50)
            )
        case "echo":
            return VoicePalette(
                primary: Color(red: 0.38, green: 0.65, blue: 0.98),
                secondary: Color(red: 0.51, green: 0.55, blue: 0.97),
                glow: Color(red: 0.38, green: 0.65, blue: 0.98)
            )
        default: // alloy
            return VoicePalette(
                primary: Color(red: 0.89, green: 0.91, blue: 0.94),
                secondary: Color(red: 0.58, green: 0.64, blue: 0.72),
                glow: Color(red: 0.78, green: 0.84, blue: 0.92)
            )
        }
    }
}

/// 60fps fluid aurora voice orb rendered with SwiftUI TimelineView + Canvas.
/// Reacts organically to audio levels during calls and harmonic pulsing during voice preview.
public struct FluidVoiceOrbView: View {
    public var voiceId: String
    public var isScreenMode: Bool
    public var audioLevel: Double
    public var isActive: Bool
    public var isPreviewing: Bool
    public var size: CGFloat

    public init(
        voiceId: String,
        isScreenMode: Bool = false,
        audioLevel: Double = 0,
        isActive: Bool = false,
        isPreviewing: Bool = false,
        size: CGFloat = 22
    ) {
        self.voiceId = voiceId
        self.isScreenMode = isScreenMode
        self.audioLevel = audioLevel
        self.isActive = isActive
        self.isPreviewing = isPreviewing
        self.size = size
    }

    private var palette: VoicePalette {
        if isScreenMode {
            return VoicePalette(
                primary: Color(red: 0.22, green: 0.78, blue: 0.99),
                secondary: Color(red: 0.35, green: 0.52, blue: 0.98),
                glow: Color(red: 0.22, green: 0.78, blue: 0.99)
            )
        }
        return VoicePalette.forVoice(voiceId)
    }

    public var body: some View {
        let p = palette
        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let harmonic = isPreviewing ? (0.35 + 0.35 * sin(t * 7.5) * sin(t * 3.1)) : 0
            let energy = min(1.0, max(isActive ? 0.14 : 0.04, max(audioLevel, harmonic)))
            let pulse = 1.0 + energy * (isActive || isPreviewing ? 0.16 : 0.05) * (0.7 + 0.3 * sin(t * 3.4))

            ZStack {
                // Soft outer ambient halo
                Circle()
                    .fill(p.glow.opacity(0.28 + energy * 0.32))
                    .frame(width: size * 1.18 * pulse, height: size * 1.18 * pulse)
                    .blur(radius: size * 0.24)

                // Core fluid canvas with 3 counter-rotating luminous lobes
                Canvas { ctx, canvasSize in
                    let w = canvasSize.width
                    let h = canvasSize.height
                    let cx = w * 0.5
                    let cy = h * 0.5
                    let r = min(w, h) * 0.44 * pulse

                    ctx.clip(to: Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)))

                    // Deep obsidian-tinted core gradient
                    let bg = Gradient(colors: [p.secondary.opacity(0.85), p.primary.opacity(0.95)])
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)),
                        with: .radialGradient(bg, center: CGPoint(x: cx, y: cy), startRadius: 0, endRadius: r * 1.15)
                    )

                    // Fluid organic lobes
                    let lobeOffsets: [(Double, Double, Double, Color)] = [
                        (1.3, 0.24, 0.58, p.primary),
                        (-1.7, 0.26, 0.52, p.secondary),
                        (2.4, 0.20, 0.46, Color.white.opacity(0.65))
                    ]
                    for (speed, orbit, radiusRatio, color) in lobeOffsets {
                        let angle = t * speed
                        let amp = r * (orbit + energy * 0.16)
                        let lx = cx + cos(angle) * amp
                        let ly = cy + sin(angle * 1.15) * amp
                        let lr = r * (radiusRatio + energy * 0.18)
                        let rect = CGRect(x: lx - lr, y: ly - lr, width: lr * 2, height: lr * 2)
                        let grad = Gradient(colors: [color.opacity(0.88), color.opacity(0.0)])
                        ctx.fill(
                            Path(ellipseIn: rect),
                            with: .radialGradient(grad, center: CGPoint(x: lx, y: ly), startRadius: 0, endRadius: lr)
                        )
                    }

                    // Specular top-left glass reflection crescent
                    let specRect = CGRect(x: cx - r * 0.62, y: cy - r * 0.78, width: r * 1.24, height: r * 0.74)
                    ctx.fill(
                        Path(ellipseIn: specRect),
                        with: .linearGradient(
                            Gradient(colors: [Color.white.opacity(0.55), Color.white.opacity(0.0)]),
                            startPoint: CGPoint(x: cx, y: specRect.minY),
                            endPoint: CGPoint(x: cx, y: specRect.maxY)
                        )
                    )
                }
                .frame(width: size * 1.12, height: size * 1.12)
                .overlay(
                    Circle()
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.55), Color.white.opacity(0.08)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: max(0.5, size * 0.03)
                        )
                        .frame(width: size * 0.98 * pulse, height: size * 0.98 * pulse)
                )
            }
            .frame(width: size, height: size)
        }
        .animation(.easeInOut(duration: 0.45), value: voiceId)
        .animation(.easeInOut(duration: 0.35), value: isScreenMode)
    }
}

/// Animated 3-bar mini equalizer shown inside voice chips while previewing.
public struct MiniEqualizerView: View {
    public var color: Color

    public init(color: Color) {
        self.color = color
    }

    public var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            HStack(spacing: 1.8) {
                ForEach(0..<3, id: \.self) { i in
                    let h = 4.0 + 7.5 * abs(sin(t * 6.8 + Double(i) * 1.25))
                    Capsule(style: .continuous)
                        .fill(color)
                        .frame(width: 2.2, height: h)
                }
            }
            .frame(width: 12, height: 12)
        }
    }
}
