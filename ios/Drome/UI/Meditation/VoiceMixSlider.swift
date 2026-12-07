import SwiftUI
import UIKit

/// Continuous voice-level control for layered sessions.
///
/// - The thumb follows your finger 1:1 with no steps and no animation lag;
///   the player glides the audio behind it.
/// - Dragging moves the value *relative* to where you grabbed it, so
///   touching down never jumps the level.
/// - Slide your finger up or down away from the track for fine control
///   (half, quarter, then a tenth of the speed), like scrubbing in Music.
/// - A tap on the track glides to that spot.
struct VoiceMixSlider: View {
    /// 0 = background only, 1 = full voice.
    let value: Double
    let tint: Color
    let ink: Color
    let onChange: (Double) -> Void

    @State private var dragStartValue: Double?
    @State private var lastX: CGFloat = 0
    @State private var working: Double?
    @State private var fineLabel: String?
    @State private var edgeHapticArmed = true
    private let haptics = UISelectionFeedbackGenerator()

    private var shown: Double { working ?? value }

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Label("Music only", systemImage: "music.note")
                Spacer()
                Text(fineLabel ?? "Voice \(Int((shown * 100).rounded()))%")
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Spacer()
                Label("Full voice", systemImage: "person.wave.2.fill")
                    .labelStyle(TrailingIconLabelStyle())
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(ink.opacity(0.75))

            GeometryReader { geo in
                let width = geo.size.width
                let thumb: CGFloat = 30
                let usable = max(1, width - thumb)
                let x = CGFloat(shown) * usable
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(ink.opacity(0.18))
                        .frame(height: 10)
                    Capsule()
                        .fill(tint)
                        .frame(width: x + thumb / 2, height: 10)
                    Circle()
                        .fill(Color.white)
                        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                        .overlay {
                            Image(systemName: "waveform")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(tint)
                        }
                        .frame(width: thumb, height: thumb)
                        .scaleEffect(dragStartValue == nil ? 1 : 1.12)
                        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: dragStartValue == nil)
                        .offset(x: x)
                }
                .frame(height: 44)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .onChanged { drag in
                            if dragStartValue == nil {
                                dragStartValue = shown
                                lastX = drag.location.x
                                working = shown
                                haptics.prepare()
                            }
                            let dx = drag.location.x - lastX
                            lastX = drag.location.x
                            let distance = abs(drag.location.y - 22)
                            let scale: Double
                            switch distance {
                            case ..<50: scale = 1; fineLabel = nil
                            case ..<110: scale = 0.5; fineLabel = "Half-speed adjust"
                            case ..<170: scale = 0.25; fineLabel = "Quarter-speed adjust"
                            default: scale = 0.1; fineLabel = "Fine adjust"
                            }
                            let next = min(1, max(0, (working ?? value) + Double(dx / usable) * scale))
                            working = next
                            onChange(next)
                            if next == 0 || next == 1 {
                                if edgeHapticArmed {
                                    haptics.selectionChanged()
                                    edgeHapticArmed = false
                                }
                            } else {
                                edgeHapticArmed = true
                            }
                        }
                        .onEnded { drag in
                            // A tap (no real movement) glides to that spot.
                            if abs(drag.translation.width) < 3, abs(drag.translation.height) < 3 {
                                let target = min(1, max(0, Double((drag.location.x - thumb / 2) / usable)))
                                onChange(target)
                                withAnimation(.easeOut(duration: 0.2)) { working = target }
                            }
                            dragStartValue = nil
                            fineLabel = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                if dragStartValue == nil { working = nil }
                            }
                        }
                )
            }
            .frame(height: 44)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Voice level")
        .accessibilityValue("\(Int((shown * 100).rounded())) percent")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onChange(min(1, value + 0.05))
            case .decrement: onChange(max(0, value - 0.05))
            @unknown default: break
            }
        }
    }
}

private struct TrailingIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.title
            configuration.icon
        }
    }
}
