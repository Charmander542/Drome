import SwiftUI

/// Full-screen session player. A calm drawn backdrop (nested arches by day,
/// a crescent and sparkles at night), the title, the Ambiance ↔ Voice
/// slider for layered sessions, one big play button, then a thin scrubber
/// and a bottom row with AirPlay, the sleep timer and download.
struct MeditationPlayerView: View {
    var onClose: () -> Void

    @EnvironmentObject private var player: MeditationPlayer
    @EnvironmentObject private var library: MeditationLibrary
    @EnvironmentObject private var sleepTimer: SleepTimerController
    @EnvironmentObject private var downloads: DownloadManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showSleep = false
    @State private var toast: String?
    @State private var dismissY: CGFloat = 0
    @State private var isDismissDragging = false
    @State private var isDismissClosing = false
    @State private var screenHeight: CGFloat = 800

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
            MeditationPlayerBackdrop(
                palette: palette,
                seed: session.id,
                night: palette.isNight,
                animate: player.isPlaying && !reduceMotion)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar(session)

                Spacer(minLength: 20)

                VStack(spacing: 10) {
                    Text(kicker(session))
                        .font(.subheadline.weight(.semibold))
                        .opacity(0.8)
                        .lineLimit(1)
                    Text(session.title)
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .minimumScaleFactor(0.7)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 32)
                .shadow(color: .black.opacity(0.15), radius: 8, y: 2)

                if !player.didFinish {
                    if session.isLayered {
                        VoiceMixSlider(
                            value: player.voiceLevel,
                            ink: .white,
                            onChange: { player.setVoiceLevel($0) })
                            .padding(.horizontal, 36)
                            .padding(.top, 30)
                    } else {
                        lengthPill(session)
                            .padding(.top, 18)
                    }
                }

                if let error = player.errorMessage {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.black.opacity(0.3)))
                        .padding(.top, 14)
                        .padding(.horizontal, 24)
                }

                Spacer(minLength: 24)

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
                        .padding(.horizontal, 24)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    Spacer(minLength: 24)
                } else {
                    transport(palette)
                    Spacer(minLength: 24)
                    MeditationScrubber(player: player, clock: player.clock)
                        .padding(.horizontal, 28)
                        .opacity(player.isPreparing ? 0.4 : 1)
                        .disabled(player.isPreparing)
                }

                bottomRow(session)
                    .padding(.top, 18)
                    .padding(.bottom, 8)
            }
            .animation(.easeInOut(duration: 0.3), value: player.didFinish)
        }
        .overlay(alignment: .top) {
            if let toast {
                Text(toast)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Color.black.opacity(0.45)))
                    .padding(.top, 60)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toast)
        .offset(y: dismissY)
        .simultaneousGesture(dismissGesture)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { screenHeight = $0 }
        .preferredColorScheme(.dark)
        .onChange(of: player.didFinish) { _, finished in
            // "End of session" timers are spent once the session ends.
            if finished { sleepTimer.consumeNaturalTrackEnd() }
        }
        .sheet(isPresented: $showSleep) {
            SleepTimerSheet(
                onSet: { minutes in
                    flash(minutes > 0 ? "Sleep in \(minutes) min" : "Stops when the session ends")
                },
                onCleared: { flash("Sleep timer off") },
                endOfTrackTitle: "End of session")
                .environmentObject(sleepTimer)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    private func kicker(_ session: MeditationSession) -> String {
        if let teacher = session.displayTeacher, teacher != session.packTitle, session.title == session.packTitle {
            return teacher
        }
        if session.title != session.packTitle { return session.packTitle }
        return session.isSleep ? "Sleep" : "Meditation"
    }

    @ViewBuilder
    private func lengthPill(_ session: MeditationSession) -> some View {
        let length = player.duration > 0 ? player.duration : session.duration
        if session.hasLengths {
            // Same session in other lengths: pick one right here.
            Menu {
                ForEach(session.allLengths) { option in
                    Button {
                        guard option.id != session.id else { return }
                        player.play(option, exactLength: true)
                    } label: {
                        if option.id == session.id {
                            Label(MeditationFormat.minutes(option.duration), systemImage: "checkmark")
                        } else {
                            Text(MeditationFormat.minutes(option.duration))
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "clock")
                    Text(MeditationFormat.minutes(session.duration))
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.bold))
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.white.opacity(0.22)))
            }
            .accessibilityLabel("Length \(MeditationFormat.minutes(session.duration)). Change length")
        } else {
            Label(MeditationFormat.minutes(length), systemImage: "clock")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.white.opacity(0.14)))
                .accessibilityLabel("Length \(MeditationFormat.minutes(length))")
        }
    }

    // MARK: Top

    // MARK: Swipe down to close (same feel as the other players)

    private var dismissGesture: some Gesture {
        DragGesture(minimumDistance: 20, coordinateSpace: .global)
            .onChanged { value in
                guard !isDismissClosing else { return }
                let dy = value.translation.height
                if !isDismissDragging {
                    // Vertical pulls only — the scrubber and voice slider drag sideways.
                    guard dy > 14, dy >= abs(value.translation.width) else { return }
                    isDismissDragging = true
                }
                var txn = Transaction()
                txn.disablesAnimations = true
                withTransaction(txn) { dismissY = max(0, dy) }
            }
            .onEnded { value in
                guard !isDismissClosing, isDismissDragging else { return }
                isDismissDragging = false
                let y = max(0, value.translation.height)
                let threshold = min(160, screenHeight * 0.18)
                let flicked = value.predictedEndTranslation.height > threshold * 1.55 && y > 28
                if y > threshold || flicked {
                    slideClosed()
                } else {
                    withAnimation(.interactiveSpring(response: 0.32, dampingFraction: 0.86)) {
                        dismissY = 0
                    }
                }
            }
    }

    /// Slide the player off the bottom, then take it away without a second animation.
    private func slideClosed() {
        guard !isDismissClosing else { return }
        isDismissClosing = true
        withAnimation(.easeIn(duration: 0.2)) { dismissY = screenHeight + 40 }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 200_000_000)
            onClose()
        }
    }

    private func topBar(_ session: MeditationSession) -> some View {
        HStack {
            Menu {
                Button(role: .destructive) {
                    player.stop()
                    onClose()
                } label: {
                    Label("End Session", systemImage: "stop.fill")
                }
                if library.progress(for: session) != nil {
                    Button {
                        library.resetProgress(session)
                    } label: {
                        Label("Start Over Next Time", systemImage: "arrow.counterclockwise")
                    }
                }
            } label: {
                circleIcon("ellipsis")
            }
            .accessibilityLabel("More")
            Spacer()
            Button(action: slideClosed) {
                circleIcon("xmark")
            }
            .accessibilityLabel("Close player")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    private func circleIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.body.weight(.bold))
            .frame(width: 42, height: 42)
            .background(Circle().fill(Color.white.opacity(0.14)))
    }

    // MARK: Transport

    private func transport(_ palette: MeditationPalette) -> some View {
        HStack(spacing: 34) {
            Button { player.skipBackward() } label: {
                Image(systemName: "gobackward.15")
                    .font(.system(size: 24, weight: .semibold))
                    .frame(width: 52, height: 52)
            }
            .accessibilityLabel("Back 15 seconds")

            Button { player.playPause() } label: {
                ZStack {
                    Circle()
                        .fill(Color(white: 0.92))
                        .frame(width: 112, height: 112)
                    if player.isPreparing {
                        ProgressView()
                            .controlSize(.large)
                            .tint(palette.isNight ? palette.backdrop : .black.opacity(0.7))
                    } else {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 40, weight: .bold))
                            .foregroundStyle(Color(white: 0.16))
                    }
                }
                .shadow(color: .black.opacity(0.2), radius: 16, y: 8)
            }
            .accessibilityLabel(player.isPreparing ? "Loading" : (player.isPlaying ? "Pause" : "Play"))

            Button { player.skipForward() } label: {
                Image(systemName: "goforward.15")
                    .font(.system(size: 24, weight: .semibold))
                    .frame(width: 52, height: 52)
            }
            .accessibilityLabel("Forward 15 seconds")
        }
        .foregroundStyle(.white.opacity(0.9))
        .buttonStyle(.plain)
    }

    // MARK: Bottom row

    private func bottomRow(_ session: MeditationSession) -> some View {
        HStack {
            AirPlayRoutePicker()
                .frame(width: 44, height: 44)
                .accessibilityLabel("Audio output")
            Spacer()
            sleepButton
            Spacer()
            downloadButton(session)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 28)
    }

    private var sleepButton: some View {
        Button { showSleep = true } label: {
            TimelineView(.periodic(from: .now, by: 15)) { _ in
                HStack(spacing: 8) {
                    Image(systemName: sleepTimer.isActive ? "moon.zzz.fill" : "moon.zzz")
                    Text(sleepLabel)
                        .monospacedDigit()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(sleepTimer.isActive ? Color(white: 0.16) : .white)
                .padding(.horizontal, 16)
                .frame(height: 40)
                .background(Capsule().fill(sleepTimer.isActive ? Color(white: 0.92) : Color.white.opacity(0.14)))
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Sleep timer")
        .accessibilityValue(sleepTimer.remainingLabel ?? "Off")
    }

    private var sleepLabel: String {
        guard sleepTimer.isActive else { return "Sleep Timer" }
        if sleepTimer.isEndOfTrack { return "End of session" }
        guard let endsAt = sleepTimer.endsAt else { return "Sleep Timer" }
        let minutes = max(1, Int(ceil(endsAt.timeIntervalSinceNow / 60)))
        if minutes >= 60 {
            let h = minutes / 60, m = minutes % 60
            return m == 0 ? "\(h) hr" : "\(h) hr \(m) min"
        }
        return "\(minutes) min"
    }

    @ViewBuilder
    private func downloadButton(_ session: MeditationSession) -> some View {
        let ids = session.songs.map(\.id)
        let downloaded = ids.allSatisfy { downloads.isDownloaded($0) }
        let inFlight = ids.contains { downloads.liveProgress.contains($0) }
        Button {
            if downloaded {
                for id in ids { downloads.remove(songId: id) }
                flash("Download removed")
            } else if inFlight {
                downloads.cancel(songIds: ids)
                flash("Download canceled")
            } else {
                downloads.download(session.songs, albumId: session.packID, albumName: session.packTitle)
                flash("Downloading for offline")
            }
        } label: {
            Group {
                if inFlight && !downloaded {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: downloaded ? "arrow.down.circle.fill" : "arrow.down.circle")
                        .font(.title3.weight(.semibold))
                }
            }
            .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(downloaded ? "Remove download" : (inFlight ? "Cancel download" : "Download"))
    }

    private func flash(_ text: String) {
        toast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            if toast == text { toast = nil }
        }
    }
}

// MARK: - Backdrop

/// Our own calm scene for the player: day sessions get nested arches rising
/// from the bottom; sleep sessions get a big crescent and four-point
/// sparkles that slowly twinkle while playing.
struct MeditationPlayerBackdrop: View {
    let palette: MeditationPalette
    let seed: String
    let night: Bool
    let animate: Bool

    var body: some View {
        ZStack {
            LinearGradient(
                colors: night
                    ? [palette.skyTop, palette.backdrop, palette.hillFront]
                    : [palette.backdrop, palette.hillBack],
                startPoint: .top, endPoint: .bottom)
            TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !animate)) { context in
                Canvas { ctx, size in
                    let t = context.date.timeIntervalSinceReferenceDate
                    if night {
                        drawNight(&ctx, size: size, t: animate ? t : 0)
                    } else {
                        drawDay(&ctx, size: size, t: animate ? t : 0)
                    }
                }
            }
            // Keep the controls readable near the bottom.
            LinearGradient(colors: [.clear, .black.opacity(night ? 0.35 : 0.22)],
                           startPoint: .center, endPoint: .bottom)
        }
        .background(Color.black)
        .accessibilityHidden(true)
    }

    private func drawDay(_ ctx: inout GraphicsContext, size: CGSize, t: TimeInterval) {
        // Nested arches like a doorway into the distance.
        let bands = 6
        let maxWidth = size.width * 1.25
        let baseY = size.height * 0.30
        let breathe = sin(t * 2 * .pi / 10) * 0.012   // ~10 s breath
        for i in 0..<bands {
            let f = CGFloat(i) / CGFloat(bands)
            let w = maxWidth * (1 - f * 0.78) * (1 + breathe)
            let x = (size.width - w) / 2
            let top = baseY + f * size.height * 0.16
            var arch = Path()
            arch.move(to: CGPoint(x: x, y: size.height + 2))
            arch.addLine(to: CGPoint(x: x, y: top + w / 2))
            arch.addArc(center: CGPoint(x: size.width / 2, y: top + w / 2), radius: w / 2,
                        startAngle: .degrees(180), endAngle: .degrees(360), clockwise: false)
            arch.addLine(to: CGPoint(x: x + w, y: size.height + 2))
            arch.closeSubpath()
            let color = i.isMultiple(of: 2) ? palette.skyBottom : palette.hillFront
            ctx.fill(arch, with: .color(color.opacity(0.16 + Double(f) * 0.12)))
        }
    }

    private func drawNight(_ ctx: inout GraphicsContext, size: CGSize, t: TimeInterval) {
        // Crescent: a disc with an offset disc cut out, plus a faint glow.
        let r = size.width * 0.34
        let drift = sin(t * 2 * .pi / 14) * 4
        let center = CGPoint(x: size.width * 0.5, y: size.height * 0.24 + drift)
        let glow = Path(ellipseIn: CGRect(x: center.x - r * 1.5, y: center.y - r * 1.5, width: r * 3, height: r * 3))
        ctx.fill(glow, with: .radialGradient(
            Gradient(colors: [palette.orb.opacity(0.14), .clear]),
            center: center, startRadius: r * 0.6, endRadius: r * 1.5))
        ctx.drawLayer { layer in
            layer.fill(Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)),
                       with: .color(palette.orb.opacity(0.32)))
            layer.blendMode = .destinationOut
            let cut = CGPoint(x: center.x + r * 0.42, y: center.y - r * 0.18)
            layer.fill(Path(ellipseIn: CGRect(x: cut.x - r * 0.92, y: cut.y - r * 0.92, width: r * 1.84, height: r * 1.84)),
                       with: .color(.black))
        }

        // Sparkles, placed the same way every time for this session.
        var rng = SeededRandom(seed: MeditationPalette.stableHash(seed))
        for i in 0..<14 {
            let x = CGFloat(rng.next()) * size.width
            let y = CGFloat(rng.next()) * size.height * 0.62
            let s = 3 + CGFloat(rng.next()) * (i < 3 ? 9 : 4)
            let phase = rng.next() * 2 * .pi
            let twinkle = 0.55 + 0.45 * sin(t * 1.1 + phase)
            ctx.fill(sparkle(at: CGPoint(x: x, y: y), size: s), with: .color(palette.orb.opacity(0.65 * twinkle)))
        }
    }

    private func sparkle(at p: CGPoint, size s: CGFloat) -> Path {
        var path = Path()
        let inner = s * 0.22
        for k in 0..<8 {
            let angle = Double(k) * .pi / 4 - .pi / 2
            let radius = k.isMultiple(of: 2) ? s : inner
            let point = CGPoint(x: p.x + CGFloat(cos(angle)) * radius, y: p.y + CGFloat(sin(angle)) * radius)
            if k == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        return path
    }
}

private struct SeededRandom {
    var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 0x9E3779B97F4A7C15 : seed }
    /// 0..<1
    mutating func next() -> Double {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Double(state % 1_000_000) / 1_000_000
    }
}

// MARK: - Scrubber

/// Thin track with a round knob; elapsed and total underneath. Drag to
/// scrub — the seek lands on release.
private struct MeditationScrubber: View {
    let player: MeditationPlayer
    @ObservedObject var clock: PlaybackClock
    @State private var scrub: Double?

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !clock.isPlaying || scrub != nil)) { context in
            let total = max(1, clock.duration)
            let elapsed = scrub.map { $0 * total } ?? min(total, clock.displayElapsed(at: context.date))
            VStack(spacing: 6) {
                GeometryReader { geo in
                    let fraction = min(1, max(0, elapsed / total))
                    let knob: CGFloat = scrub == nil ? 14 : 22
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.28)).frame(height: 3)
                        Capsule().fill(Color.white)
                            .frame(width: max(3, geo.size.width * fraction), height: 3)
                        Circle().fill(Color.white)
                            .frame(width: knob, height: knob)
                            .shadow(color: .black.opacity(0.2), radius: 4, y: 1)
                            .offset(x: geo.size.width * fraction - knob / 2)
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
                    .animation(.spring(response: 0.25, dampingFraction: 0.75), value: scrub == nil)
                }
                .frame(height: 28)
                HStack {
                    Text(MeditationFormat.clock(elapsed))
                    Spacer()
                    Text(MeditationFormat.clock(total))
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

// MARK: - Finished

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
