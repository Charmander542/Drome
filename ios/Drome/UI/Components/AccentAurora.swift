import SwiftUI

/// Boop's drifting accent wash, after Aura's: four soft glows in shades of the
/// live accent colour on black. Sign-in and the first-run tour both sit on it,
/// so they pick up the glow the launch intro fades out on. Reduce Motion gets
/// a still wash.
///
/// It never changes the size of the screen it sits behind: the glows are
/// 300–460pt, and laid out directly they widened sign-in past the screen (its
/// fields ended up 9pt from the edges instead of 28pt).
struct AccentAurora: View {
    /// The entrance beat: the glows grow in from smaller once this turns true.
    var appeared: Bool

    @ObservedObject private var accentStore = AccentStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Color.black
            .overlay {
                if reduceMotion {
                    stillWash
                } else {
                    TimelineView(.animation) { timeline in
                        drifting(at: timeline.date.timeIntervalSinceReferenceDate)
                    }
                    .animation(.easeInOut(duration: 0.45), value: accentStore.preset)
                    .animation(.easeInOut(duration: 0.45), value: accentStore.customRGB)
                }
            }
            .clipped()
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }

    private func drifting(at t: TimeInterval) -> some View {
        // Same accent family only — darker / brighter shades, no extra hues.
        let colors = shades
        return ZStack {
            Ellipse()
                .fill(
                    RadialGradient(
                        colors: [colors.0.opacity(0.7), colors.0.opacity(0.2), .clear],
                        center: .center, startRadius: 20, endRadius: 220
                    )
                )
                .frame(width: 440, height: 440)
                .offset(
                    x: -80 + CGFloat(sin(t * 0.4)) * 30,
                    y: -200 + CGFloat(cos(t * 0.3)) * 25
                )
                .scaleEffect(appeared ? 1.15 + CGFloat(sin(t * 0.5)) * 0.05 : 0.6)

            Ellipse()
                .fill(
                    RadialGradient(
                        colors: [colors.1.opacity(0.5), colors.1.opacity(0.15), .clear],
                        center: .center, startRadius: 30, endRadius: 200
                    )
                )
                .frame(width: 380, height: 380)
                .offset(
                    x: 100 + CGFloat(cos(t * 0.35)) * 25,
                    y: 50 + CGFloat(sin(t * 0.45)) * 30
                )
                .scaleEffect(appeared ? 1.1 + CGFloat(cos(t * 0.4)) * 0.05 : 0.6)

            Ellipse()
                .fill(
                    RadialGradient(
                        colors: [colors.2.opacity(0.4), colors.2.opacity(0.1), .clear],
                        center: .center, startRadius: 10, endRadius: 180
                    )
                )
                .frame(width: 360, height: 360)
                .offset(
                    x: -40 + CGFloat(sin(t * 0.5)) * 20,
                    y: 250 + CGFloat(cos(t * 0.35)) * 20
                )
                .scaleEffect(appeared ? 1.2 + CGFloat(sin(t * 0.3)) * 0.06 : 0.6)

            Ellipse()
                .fill(
                    RadialGradient(
                        colors: [Color.white.opacity(0.14), .clear],
                        center: .center, startRadius: 10, endRadius: 150
                    )
                )
                .frame(width: 300, height: 300)
                .offset(
                    x: CGFloat(cos(t * 0.6)) * 60,
                    y: -50 + CGFloat(sin(t * 0.4)) * 50
                )
                .scaleEffect(appeared ? 1.0 : 0.4)
        }
        .blur(radius: 65)
    }

    private var stillWash: some View {
        let colors = shades
        return ZStack {
            Ellipse()
                .fill(
                    RadialGradient(
                        colors: [colors.0.opacity(0.55), colors.0.opacity(0.12), .clear],
                        center: .center, startRadius: 20, endRadius: 240
                    )
                )
                .frame(width: 460, height: 460)
                .offset(x: -70, y: -210)
            Ellipse()
                .fill(
                    RadialGradient(
                        colors: [colors.1.opacity(0.35), .clear],
                        center: .center, startRadius: 30, endRadius: 200
                    )
                )
                .frame(width: 380, height: 380)
                .offset(x: 110, y: 40)
        }
        .blur(radius: 70)
        .scaleEffect(appeared ? 1.08 : 0.7)
    }

    /// Accent only — darker / brighter of the live theme, no page companion hues.
    private var shades: (Color, Color, Color) {
        let rgb = accentRGBComponents
        let r = rgb[0], g = rgb[1], b = rgb[2]
        return (
            Color(red: r, green: g, blue: b),
            Color(red: min(r * 0.72, 1), green: min(g * 0.55, 1), blue: min(b * 0.45, 1)),
            Color(red: min(r * 1.05 + 0.08, 1), green: min(g * 0.95 + 0.12, 1), blue: min(b * 0.7 + 0.08, 1))
        )
    }

    /// Stable RGB for aurora math — system Color presets don’t expose components.
    private var accentRGBComponents: [Double] {
        switch accentStore.preset {
        case .custom:
            let rgb = accentStore.customRGB
            return rgb.count == 3 ? rgb : DromeAccentColor.defaultCustomRGB
        case .amber: return [0.95, 0.65, 0.22]
        case .pink: return [1.0, 0.45, 0.65]
        case .red: return [1.0, 0.27, 0.27]
        case .orange: return [1.0, 0.58, 0.2]
        case .yellow: return [1.0, 0.84, 0.2]
        case .green: return [0.3, 0.78, 0.4]
        case .teal: return [0.25, 0.72, 0.72]
        case .blue: return [0.28, 0.55, 1.0]
        case .indigo: return [0.42, 0.4, 0.9]
        case .purple: return [0.72, 0.4, 0.9]
        }
    }
}
