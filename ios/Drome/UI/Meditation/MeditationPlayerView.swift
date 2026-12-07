import SwiftUI

/// Full-screen session player: one calm color field, the art breathing in
/// the middle, big round play button, ±15 s, a thin scrubber, and — for
/// layered sessions — the voice slider.
struct MeditationPlayerView: View {
    var onClose: () -> Void

    @EnvironmentObject private var player: MeditationPlayer
    @EnvironmentObject private var library: MeditationLibrary
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let session = player.session {
            content(session)
        } else {
            Color.clear.onAppear(perform: onClose)
        }
    }

    private func content(_ session: MeditationSession) -> some View {
        let palette = MeditationPalette.forSession(session)
        return ZStack {
            LinearGradient(
                colors: [palette.backdrop, palette.backdrop.opacity(0.82), Color.black.opacity(palette.isNight ? 0.55 : 0.28)],
                startPoint: .top, endPoint: .bottom)
                .background(Color.black)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar(session)
                Spacer(minLength: 12)
                ZStack {
                    BreathingHalo(color: palette.orb, active: player.isPlaying && !reduceMotion)
                    MeditationArtwork(session: session, cornerRadius: 30, pixelSize: 900)
                        .frame(width: 236, height: 236)
                        .shadow(color: .black.opacity(0.22), radius: 24, y: 12)
                }
                .frame(height: 300)

                VStack(spacing: 6) {
                    Text(session.title)
                        .font(.system(.title2, design: .rounded).weight(.bold))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                    Text(subtitle(session))
                        .font(.subheadline.weight(.medium))
                        .opacity(0.8)
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 28)
                .padding(.top, 8)

                Spacer(minLength: 16)

                if player.didFinish {
                    FinishedCard(
                        session: session,
                        stats: library.stats,
                        tint: palette.backdrop,
                        onAgain: { player.play(session, from: 0) },
                        onDone: {
                            player.stop()
                            onClose()
                        })
                        .padding(.horizontal, 20)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                } else if player.isPreparing {
                    PreparingView(progress: player.prepareProgress, layered: session.isLayered)
                        .padding(.bottom, 24)
                } else {
                    MeditationScrubber(player: player, clock: player.clock)
                        .padding(.horizontal, 28)
                    transport(palette)
                        .padding(.top, 18)
                }

                if session.isLayered && !player.didFinish {
                    VoiceMixSlider(
                        value: player.voiceLevel,
                        tint: palette.backdrop,
                        ink: .white,
                        onChange: { player.setVoiceLevel($0) })
                        .padding(16)
                        .background(RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(Color.white.opacity(0.14)))
                        .padding(.horizontal, 20)
                        .padding(.top, 22)
                }

                if let error = player.errorMessage {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .padding(10)
                        .background(Capsule().fill(Color.black.opacity(0.3)))
                        .padding(.top, 12)
                }
                Spacer(minLength: 24)
            }
            .animation(.easeInOut(duration: 0.3), value: player.didFinish)
            .animation(.easeInOut(duration: 0.3), value: player.isPreparing)
        }
        .preferredColorScheme(.dark)
    }

    private func subtitle(_ session: MeditationSession) -> String {
        let length = MeditationFormat.minutes(player.duration > 0 ? player.duration : session.duration)
        if let teacher = session.displayTeacher, teacher != session.packTitle {
            return "\(teacher) · \(length)"
        }
        return session.title == session.packTitle ? length : "\(session.packTitle) · \(length)"
    }

    private func topBar(_ session: MeditationSession) -> some View {
        HStack {
            Button(action: onClose) {
                Image(systemName: "chevron.down")
                    .font(.body.weight(.bold))
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Color.white.opacity(0.16)))
            }
            .accessibilityLabel("Close player")
            Spacer()
            Text(session.isSleep ? "SLEEP" : "MEDITATE")
                .font(.caption.weight(.heavy))
                .tracking(2)
                .opacity(0.8)
            Spacer()
            Menu {
                Button(role: .destructive) {
                    player.stop()
                    onClose()
                } label: {
                    Label("End Session", systemImage: "xmark")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.bold))
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Color.white.opacity(0.16)))
            }
            .accessibilityLabel("More")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    private func transport(_ palette: MeditationPalette) -> some View {
        HStack(spacing: 44) {
            Button { player.skipBackward() } label: {
                Image(systemName: "gobackward.15")
                    .font(.system(size: 28, weight: .semibold))
                    .frame(width: 56, height: 56)
            }
            .accessibilityLabel("Back 15 seconds")

            Button { player.playPause() } label: {
                ZStack {
                    Circle().fill(Color.white).frame(width: 86, height: 86)
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 34, weight: .bold))
                        .foregroundStyle(palette.backdrop)
                        .offset(x: player.isPlaying ? 0 : 3)
                }
                .shadow(color: .black.opacity(0.18), radius: 12, y: 6)
            }
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

            Button { player.skipForward() } label: {
                Image(systemName: "goforward.15")
                    .font(.system(size: 28, weight: .semibold))
                    .frame(width: 56, height: 56)
            }
            .accessibilityLabel("Forward 15 seconds")
        }
        .foregroundStyle(.white)
        .buttonStyle(.plain)
    }
}

/// Soft rings that slowly grow and shrink behind the art — breathe along.
private struct BreathingHalo: View {
    let color: Color
    let active: Bool
    @State private var inhale = false

    var body: some View {
        ZStack {
            Circle().fill(color.opacity(0.16)).frame(width: 330, height: 330)
                .scaleEffect(inhale ? 1.0 : 0.82)
            Circle().fill(color.opacity(0.22)).frame(width: 290, height: 290)
                .scaleEffect(inhale ? 1.0 : 0.86)
        }
        .onAppear { if active { start() } }
        .onChange(of: active) { _, on in
            if on {
                start()
            } else {
                withAnimation(.easeInOut(duration: 1.2)) { inhale = false }
            }
        }
        .accessibilityHidden(true)
    }

    private func start() {
        // ~5 s in, ~5 s out: a slow, comfortable breath.
        withAnimation(.easeInOut(duration: 5).repeatForever(autoreverses: true)) {
            inhale = true
        }
    }
}

/// Thin progress bar with times; drag to scrub, the seek lands on release.
private struct MeditationScrubber: View {
    let player: MeditationPlayer
    @ObservedObject var clock: PlaybackClock
    @State private var scrub: Double?

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !clock.isPlaying || scrub != nil)) { context in
            let total = max(1, clock.duration)
            let elapsed = scrub.map { $0 * total } ?? min(total, clock.displayElapsed(at: context.date))
            VStack(spacing: 8) {
                GeometryReader { geo in
                    let fraction = min(1, max(0, elapsed / total))
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.25)).frame(height: scrub == nil ? 4 : 8)
                        Capsule().fill(Color.white)
                            .frame(width: max(4, geo.size.width * fraction), height: scrub == nil ? 4 : 8)
                    }
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { drag in
                                scrub = min(1, max(0, Double(drag.location.x / geo.size.width)))
                            }
                            .onEnded { _ in
                                if let scrub { player.seek(to: scrub * total) }
                                scrub = nil
                            })
                    .animation(.easeOut(duration: 0.15), value: scrub == nil)
                }
                .frame(height: 24)
                HStack {
                    Text(MeditationFormat.clock(elapsed))
                    Spacer()
                    Text("-" + MeditationFormat.clock(max(0, total - elapsed)))
                }
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.8))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Progress")
        .accessibilityValue("\(MeditationFormat.clock(clock.elapsed)) of \(MeditationFormat.clock(clock.duration))")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: player.skipForward()
            case .decrement: player.skipBackward()
            @unknown default: break
            }
        }
    }
}

private struct PreparingView: View {
    let progress: Double
    let layered: Bool

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle().stroke(Color.white.opacity(0.22), lineWidth: 6)
                Circle()
                    .trim(from: 0, to: max(0.02, progress))
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.3), value: progress)
                Text("\(Int(progress * 100))%")
                    .font(.subheadline.weight(.bold).monospacedDigit())
            }
            .frame(width: 72, height: 72)
            Text(layered ? "Getting the voice and music ready…" : "Getting your session ready…")
                .font(.subheadline.weight(.medium))
                .opacity(0.85)
        }
        .foregroundStyle(.white)
    }
}

private struct FinishedCard: View {
    let session: MeditationSession
    let stats: MeditationStats
    let tint: Color
    let onAgain: () -> Void
    let onDone: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Text(session.isSleep ? "Sleep well." : "Well done.")
                .font(.system(.largeTitle, design: .rounded).weight(.bold))
            HStack(spacing: 12) {
                StatBubble(value: "\(stats.totalMinutes)", label: "total minutes")
                StatBubble(value: "\(stats.streak())", label: stats.streak() == 1 ? "day streak" : "days in a row")
                StatBubble(value: "\(stats.sessionsFinished)", label: "sessions")
            }
            HStack(spacing: 12) {
                Button(action: onAgain) {
                    Label("Again", systemImage: "arrow.counterclockwise")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Capsule().fill(Color.white.opacity(0.18)))
                }
                Button(action: onDone) {
                    Text("Done")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .foregroundStyle(tint)
                        .background(Capsule().fill(Color.white))
                }
            }
            .font(.headline)
            .buttonStyle(.plain)
        }
        .foregroundStyle(.white)
    }
}

struct StatBubble: View {
    let value: String
    let label: String
    var ink: Color = .white

    var body: some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.system(.title2, design: .rounded).weight(.bold))
                .monospacedDigit()
            Text(label)
                .font(.caption2.weight(.semibold))
                .opacity(0.75)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .foregroundStyle(ink)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(ink.opacity(0.12)))
    }
}
