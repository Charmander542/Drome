import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Full-screen audiobook player.
///
/// Layout follows the dedicated audiobook apps: the scrubber covers the
/// *current chapter* (elapsed / −remaining), with "time left in book" — at the
/// current speed — under it. Chapter skip sits outside the ±seconds buttons,
/// and the tool row holds speed, sleep, chapters and output.
///
/// Only `AudiobookScrubber` watches the clock (it ticks twice a second).
/// Watching it here redrew the whole screen on every tick, which made the
/// open "…" menu flicker.
struct AudiobookNowPlayingView: View {
    @EnvironmentObject private var player: AudiobookPlayer
    @EnvironmentObject private var sleepTimer: SleepTimerController
    @EnvironmentObject private var session: AppSession
    @Environment(\.dromeAccent) private var accent
    var onClose: (() -> Void)?

    /// Set by the scrubber while a finger is on it, so a drag on the bar
    /// doesn't also pull the player down.
    @State private var isSeeking = false
    @State private var dismissY: CGFloat = 0
    @State private var isDismissDragging = false
    @State private var showSpeed = false
    @State private var showSleep = false
    @State private var showContents = false
    @State private var showOutput = false
    @State private var toast: String?
    @State private var backdropFront = NowPlayingBackdrop.Layer()
    @State private var backdropBack = NowPlayingBackdrop.Layer()
    @State private var backdropFrontOpacity: Double = 1

    var body: some View {
        GeometryReader { geo in
            let width = max(0, geo.size.width)
            let topInset = Self.windowTopInset
            let artSide = min(width - 56, max(180, (geo.size.height - topInset) * 0.38))

            ZStack {
                NowPlayingBackdrop.Body(front: backdropFront, back: backdropBack,
                                        frontOpacity: backdropFrontOpacity)
                    .frame(width: width, height: geo.size.height)
                    .clipped()
                    .accessibilityHidden(true)

                VStack(spacing: 0) {
                    chrome(topInset: topInset)
                    Spacer(minLength: 8)
                    cover(side: artSide)
                    Spacer(minLength: 18)
                    titles
                        .padding(.horizontal, 28)
                    Spacer(minLength: 16)
                    AudiobookScrubber(isSeeking: $isSeeking)
                        .padding(.horizontal, 28)
                    Spacer(minLength: 14)
                    transport
                        .padding(.horizontal, 20)
                    Spacer(minLength: 14)
                    tools
                        .padding(.horizontal, 24)
                        .padding(.bottom, max(20, Self.windowBottomInset + 4))
                }
                .frame(width: width)
            }
        }
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        .offset(y: dismissY)
        .simultaneousGesture(dismissGesture, including: anySheet ? .none : .all)
        .overlay(alignment: .top) { toastView }
        .animation(.easeInOut(duration: 0.2), value: toast)
        .onAppear { syncBackdrop(animated: false) }
        .onChange(of: player.loaded?.book.coverArt) { _, _ in syncBackdrop(animated: true) }
        .sheet(isPresented: $showSpeed) {
            AudiobookSpeedSheet()
                .presentationDetents([.height(380)])
                .presentationDragIndicator(.visible)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showSleep) {
            SleepTimerSheet(
                onSet: { minutes in
                    flash(minutes > 0 ? "Sleep in \(minutes) min" : "Sleep at end of chapter")
                },
                onCleared: { flash("Sleep timer off") },
                endOfTrackTitle: "End of chapter",
                showsBedtime: true)
                .environmentObject(sleepTimer)
                .sleepSheetPresentation()
        }
        .sheet(isPresented: $showContents) {
            AudiobookContentsSheet()
                .environmentObject(player)
                .environmentObject(player.clock)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showOutput) {
            AudioOutputSheet()
                .environmentObject(session)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .accessibilityIdentifier("drome.audiobook.nowplaying")
    }

    private var anySheet: Bool {
        showSpeed || showSleep || showContents || showOutput
    }

    // MARK: Chrome

    private func chrome(topInset: CGFloat) -> some View {
        VStack(spacing: 6) {
            Capsule()
                .fill(Color.white.opacity(0.45))
                .frame(width: 36, height: 5)
                .padding(.top, max(6, topInset - 4))
            HStack {
                Button {
                    close()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Close player")
                Spacer()
                VStack(spacing: 1) {
                    Text("AUDIOBOOK")
                        .font(DromeTheme.overlineFont)
                        .foregroundStyle(Color.white.opacity(0.5))
                    Text(player.loaded?.book.title ?? "")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.white.opacity(0.85))
                        .lineLimit(1)
                }
                Spacer()
                moreMenu
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
        }
    }

    private var moreMenu: some View {
        Menu {
            Menu("Skip Back") {
                Picker("Skip Back", selection: $player.skipBackSeconds) {
                    ForEach(AudiobookPlayer.skipPresets, id: \.self) { Text("\(Int($0)) seconds").tag($0) }
                }
            }
            Menu("Skip Forward") {
                Picker("Skip Forward", selection: $player.skipForwardSeconds) {
                    ForEach(AudiobookPlayer.skipPresets, id: \.self) { Text("\(Int($0)) seconds").tag($0) }
                }
            }
            Toggle("Smart Rewind", isOn: $player.smartRewind)
            Divider()
            Button(role: .destructive) {
                // Take the player away first, then stop the book. Stopping
                // while it's still up animated its emptied cover and titles
                // (the mini player's spring) as it left.
                let book = player
                close()
                DispatchQueue.main.async { book.stop() }
            } label: {
                Label("Close Book", systemImage: "xmark.circle")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel("Player settings")
    }

    // MARK: Cover + titles

    private func cover(side: CGFloat) -> some View {
        RemoteImage(
            url: session.client.coverArtURL(id: player.loaded?.book.coverArt, size: 1000),
            placeholderSymbol: "book.closed.fill",
            holdImageWhileLoading: true)
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: .black.opacity(0.45), radius: 24, y: 14)
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.white.opacity(0.08), lineWidth: 1)
            }
            .scaleEffect(player.isPlaying ? 1 : 0.94)
            .animation(.spring(response: 0.4, dampingFraction: 0.8), value: player.isPlaying)
            .accessibilityLabel("Book cover")
    }

    private var titles: some View {
        let chapterCount = player.loaded?.chapters.count ?? 0
        return Button {
            showContents = true
        } label: {
            VStack(spacing: 4) {
                Text(player.currentChapter?.title ?? player.loaded?.book.title ?? "")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .id(player.chapterIndex)
                    .transition(.opacity)
                Text(chapterCount > 1
                     ? "\(player.loaded?.book.displayAuthor ?? "") · Chapter \(player.chapterIndex + 1) of \(chapterCount)"
                     : (player.loaded?.book.displayAuthor ?? ""))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.white.opacity(0.65))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.easeInOut(duration: 0.25), value: player.chapterIndex)
        .accessibilityHint("Shows chapters")
    }

    // MARK: Transport

    private var transport: some View {
        HStack(spacing: 0) {
            transportButton("backward.end.fill", size: .title3, label: "Previous chapter") {
                player.previousChapter()
            }
            Spacer(minLength: 0)
            transportButton(skipSymbol("gobackward", player.skipBackSeconds), size: .title,
                            label: "Back \(Int(player.skipBackSeconds)) seconds") {
                player.skipBackward()
            }
            Spacer(minLength: 0)
            Button {
                player.playPause()
            } label: {
                ZStack {
                    Circle().fill(Color.white).frame(width: 76, height: 76)
                    if player.isLoading {
                        ProgressView().tint(.black)
                    } else {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 30, weight: .bold))
                            .foregroundStyle(.black)
                            .offset(x: player.isPlaying ? 0 : 2)
                    }
                }
            }
            .buttonStyle(ScaleButtonStyle())
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            .accessibilityIdentifier("drome.audiobook.nowplaying.play")
            Spacer(minLength: 0)
            transportButton(skipSymbol("goforward", player.skipForwardSeconds), size: .title,
                            label: "Forward \(Int(player.skipForwardSeconds)) seconds") {
                player.skipForward()
            }
            Spacer(minLength: 0)
            transportButton("forward.end.fill", size: .title3, label: "Next chapter") {
                player.nextChapter()
            }
            .disabled((player.loaded?.chapters.count ?? 0) <= player.chapterIndex + 1)
        }
        .foregroundStyle(.white)
    }

    private func transportButton(_ symbol: String, size: Font, label: String,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(size)
                .frame(width: 56, height: 56)
                .contentShape(Rectangle())
        }
        .buttonStyle(ScaleButtonStyle())
        .accessibilityLabel(label)
    }

    /// SF Symbols only ship numbered skip glyphs for common lengths.
    private func skipSymbol(_ base: String, _ seconds: Double) -> String {
        let n = Int(seconds)
        return [5, 10, 15, 30, 45, 60, 75, 90].contains(n) ? "\(base).\(n)" : base
    }

    // MARK: Tools

    private var tools: some View {
        HStack(alignment: .top, spacing: 0) {
            tool(label: AudiobookFormat.speed(player.playbackSpeed),
                 symbol: "gauge.with.dots.needle.67percent",
                 highlighted: player.playbackSpeed != 1, accessibility: "Playback speed") {
                showSpeed = true
            }
            tool(label: sleepLabel, symbol: sleepTimer.isActive ? "moon.zzz.fill" : "moon.zzz",
                 highlighted: sleepTimer.isActive, accessibility: "Sleep timer") {
                showSleep = true
            }
            tool(label: "Chapters", symbol: "list.bullet", highlighted: false,
                 accessibility: "Chapters") {
                showContents = true
            }
            tool(label: "Output", symbol: session.connect?.isRemote == true ? "speaker.wave.2.fill" : "airplayaudio",
                 highlighted: session.connect?.isRemote == true, accessibility: "Audio output") {
                showOutput = true
            }
        }
    }

    private var sleepLabel: String {
        guard sleepTimer.isActive else { return "Sleep" }
        if sleepTimer.isEndOfTrack { return "Chapter end" }
        guard let endsAt = sleepTimer.endsAt else { return "Sleep" }
        let minutes = max(1, Int(ceil(endsAt.timeIntervalSinceNow / 60)))
        return "\(minutes) min"
    }

    private func tool(label: String, symbol: String, highlighted: Bool, accessibility: String,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.body.weight(.semibold))
                    .frame(height: 22)
                Text(label)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(highlighted ? accent : Color.white.opacity(0.7))
            .frame(maxWidth: .infinity, minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibility)
        .accessibilityValue(label)
    }

    // MARK: Toast

    private func flash(_ text: String) {
        toast = text
        dismissToastLater(text)
    }

    private func dismissToastLater(_ text: String) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_200_000_000)
            if toast == text { toast = nil }
        }
    }

    @ViewBuilder
    private var toastView: some View {
        if let toast {
            Text(toast)
                .font(.footnote.weight(.semibold))
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.top, Self.windowTopInset + 44)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    // MARK: Backdrop

    private func syncBackdrop(animated: Bool) {
        let url = session.client.coverArtURL(id: player.loaded?.book.coverArt, size: 300)
        guard url != backdropFront.url else { return }
        Task { @MainActor in
            let wash = await NowPlayingBackdrop.washColor(for: url)
            if !animated || backdropFront.url == nil {
                backdropBack = .init()
                backdropFront = .init(url: url, wash: wash)
                backdropFrontOpacity = 1
                return
            }
            backdropBack = backdropFront
            backdropFront = .init(url: url, wash: wash)
            backdropFrontOpacity = 0
            withAnimation(.easeInOut(duration: 0.85)) { backdropFrontOpacity = 1 }
        }
    }

    // MARK: Dismiss

    private var dismissGesture: some Gesture {
        DragGesture(minimumDistance: 20, coordinateSpace: .global)
            .onChanged { value in
                guard !isSeeking else { return }
                let dy = value.translation.height
                if !isDismissDragging {
                    guard dy > 14, dy >= abs(value.translation.width) else { return }
                    isDismissDragging = true
                }
                var txn = Transaction()
                txn.disablesAnimations = true
                withTransaction(txn) { dismissY = max(0, dy) }
            }
            .onEnded { value in
                guard isDismissDragging else { return }
                isDismissDragging = false
                let y = max(0, value.translation.height)
                if y > 140 || value.predictedEndTranslation.height > 260 {
                    withAnimation(.easeIn(duration: 0.2)) { dismissY = UIScreen.main.bounds.height }
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        close()
                    }
                } else {
                    withAnimation(.interactiveSpring(response: 0.32, dampingFraction: 0.86)) { dismissY = 0 }
                }
            }
    }

    private func close() {
        var txn = Transaction()
        txn.disablesAnimations = true
        withTransaction(txn) { onClose?() }
    }

    private static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
    }

    private static var windowTopInset: CGFloat {
        let inset = keyWindow?.safeAreaInsets.top ?? 0
        return inset > 0 ? inset : 59
    }

    private static var windowBottomInset: CGFloat {
        keyWindow?.safeAreaInsets.bottom ?? 20
    }
}

/// Scrubber, times and time left, for the current chapter or the whole book.
/// The only part of the book player that redraws with the clock.
private struct AudiobookScrubber: View {
    @Binding var isSeeking: Bool

    @EnvironmentObject private var player: AudiobookPlayer
    /// Injected as `player.clock` from MainTabView (shadows the music clock).
    @EnvironmentObject private var clock: PlaybackClock
    /// Shared with the mini player, which follows the same choice.
    @AppStorage("audiobook.wholeBookScrubber") private var wholeBookScrubber = false
    @State private var seekTime: TimeInterval = 0

    /// Multi-chapter books only: tap the times to switch the bar between the
    /// chapter and the whole book.
    private var hasChapters: Bool { (player.loaded?.chapters.count ?? 0) > 1 }
    private var showsWholeBook: Bool { wholeBookScrubber || !hasChapters }

    private var chapterBounds: (start: TimeInterval, end: TimeInterval) {
        if !wholeBookScrubber, let chapter = player.currentChapter, hasChapters {
            return (chapter.start, max(chapter.end, chapter.start + 0.1))
        }
        return (0, max(player.loaded?.duration ?? 0, 0.1))
    }

    var body: some View {
        let bounds = chapterBounds
        let length = bounds.end - bounds.start
        let live = clock.elapsed
        let shown = isSeeking ? seekTime : live
        let inChapter = min(max(0, shown - bounds.start), length)
        let fraction = length > 0 ? inChapter / length : 0
        let bookLeft = max(0, (player.loaded?.duration ?? 0) - shown)
        let speed = max(0.25, player.playbackSpeed)

        return VStack(spacing: 8) {
            GeometryReader { geo in
                let w = max(0, geo.size.width)
                let fill = w * fraction
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.18)).frame(height: isSeeking ? 8 : 5)
                    Capsule().fill(Color.white).frame(width: max(5, fill), height: isSeeking ? 8 : 5)
                    // Chapter starts, when the bar spans the whole book.
                    if wholeBookScrubber, hasChapters, length > 0,
                       let chapters = player.loaded?.chapters, chapters.count <= 120 {
                        ForEach(chapters.dropFirst()) { chapter in
                            Rectangle()
                                .fill(Color.black.opacity(0.45))
                                .frame(width: 1.5, height: isSeeking ? 8 : 5)
                                .offset(x: CGFloat(chapter.start / length) * w)
                        }
                    }
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard w > 0 else { return }
                            let x = min(max(0, value.location.x), w)
                            seekTime = bounds.start + (x / w) * length
                            if !isSeeking { isSeeking = true }
                        }
                        .onEnded { value in
                            guard w > 0 else { return }
                            let x = min(max(0, value.location.x), w)
                            let target = bounds.start + (x / w) * length
                            seekTime = target
                            player.seek(to: target)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { isSeeking = false }
                        }
                )
                .animation(.easeOut(duration: 0.15), value: isSeeking)
            }
            .frame(height: 24)
            .accessibilityElement()
            .accessibilityLabel(showsWholeBook ? "Book position" : "Chapter position")
            .accessibilityValue("\(Formatters.playbackTime(inChapter)) of \(Formatters.playbackTime(length))")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: player.skipForward()
                case .decrement: player.skipBackward()
                @unknown default: break
                }
            }

            Button {
                guard hasChapters else { return }
                UISelectionFeedbackGenerator().selectionChanged()
                withAnimation(.easeInOut(duration: 0.2)) { wholeBookScrubber.toggle() }
            } label: {
                HStack {
                    Text(Formatters.playbackTime(inChapter))
                    Spacer()
                    if hasChapters {
                        Text(wholeBookScrubber ? "BOOK" : "CHAPTER")
                            .font(.caption2.weight(.heavy))
                            .tracking(1)
                            .foregroundStyle(Color.white.opacity(0.4))
                    }
                    Spacer()
                    Text("−" + Formatters.playbackTime(max(0, length - inChapter)))
                }
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(Color.white.opacity(0.6))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(hasChapters
                                ? (wholeBookScrubber ? "Showing book time" : "Showing chapter time")
                                : "Time")
            .accessibilityHint(hasChapters ? "Switches between chapter and book time" : "")

            Text(footnote(bookLeft: bookLeft, speed: speed, shown: shown))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.white.opacity(0.85))
        }
    }

    /// Under the bar: what's left of the book (chapter view) or of the
    /// chapter (book view), at the current speed.
    private func footnote(bookLeft: TimeInterval, speed: Double, shown: TimeInterval) -> String {
        let suffix = speed == 1 ? "" : " at " + AudiobookFormat.speed(speed)
        if wholeBookScrubber, hasChapters, let chapter = player.currentChapter {
            let chapterLeft = max(0, chapter.end - shown)
            return AudiobookFormat.remaining(chapterLeft / speed) + " in chapter" + suffix
        }
        return AudiobookFormat.remaining(bookLeft / speed) + " in book" + suffix
    }

}

private struct ScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - Speed sheet

struct AudiobookSpeedSheet: View {
    @EnvironmentObject private var player: AudiobookPlayer
    @Environment(\.dromeAccent) private var accent

    private let presets: [Double] = [0.8, 1.0, 1.2, 1.5, 1.75, 2.0]

    var body: some View {
        sheetContent.macSheetSize(width: 400, height: 380)
    }

    @ViewBuilder
    private var sheetContent: some View {
        VStack(spacing: 20) {
            Text("Playback Speed")
                .font(.headline)
                .padding(.top, 20)

            Text(AudiobookFormat.speed(player.playbackSpeed))
                .font(.system(size: 44, weight: .bold, design: .rounded).monospacedDigit())
                .contentTransition(.numericText())
                .animation(.snappy, value: player.playbackSpeed)

            HStack(spacing: 14) {
                stepButton("minus", delta: -0.05)
                Slider(value: Binding(
                    get: { player.playbackSpeed },
                    set: { player.playbackSpeed = (($0 * 20).rounded() / 20) }
                ), in: 0.5...3.0)
                .tint(accent)
                stepButton("plus", delta: 0.05)
            }
            .padding(.horizontal, 20)

            HStack(spacing: 8) {
                ForEach(presets, id: \.self) { speed in
                    let selected = abs(player.playbackSpeed - speed) < 0.001
                    Button {
                        player.playbackSpeed = speed
                    } label: {
                        Text(AudiobookFormat.speed(speed))
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .foregroundStyle(selected ? DromeTheme.contrastingInk(on: accent) : .white)
                            .background(Capsule().fill(selected ? accent : Color.white.opacity(0.1)))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)

            Text("Remembered for this book")
                .font(.caption)
                .foregroundStyle(.tertiary)

            if let finish = finishTime {
                Text("At this speed you'll finish around \(finish)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private var finishTime: String? {
        guard let loaded = player.loaded else { return nil }
        let left = max(0, loaded.duration - player.position) / max(0.25, player.playbackSpeed)
        guard left > 60 else { return nil }
        if left > 20 * 3600 { return AudiobookFormat.length(left) + " from now" }
        let date = Date().addingTimeInterval(left)
        return date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated,
                              time: .shortened)
    }

    private func stepButton(_ symbol: String, delta: Double) -> some View {
        Button {
            let next = ((player.playbackSpeed + delta) * 20).rounded() / 20
            player.playbackSpeed = min(3.0, max(0.5, next))
        } label: {
            Image(systemName: symbol)
                .font(.body.weight(.bold))
                .frame(width: 40, height: 40)
                .background(Circle().fill(Color.white.opacity(0.1)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(delta > 0 ? "Faster" : "Slower")
    }
}

// MARK: - Contents sheet (chapters)

struct AudiobookContentsSheet: View {
    @EnvironmentObject private var player: AudiobookPlayer
    @EnvironmentObject private var clock: PlaybackClock
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dromeAccent) private var accent

    var body: some View {
        sheetContent.macSheetSize()
    }

    @ViewBuilder
    private var sheetContent: some View {
        NavigationStack {
            chapters
            .navigationTitle(player.loaded?.book.title ?? "Contents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private var chapters: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(player.loaded?.chapters ?? []) { chapter in
                    let current = chapter.index == player.chapterIndex
                    let done = clock.elapsed >= chapter.end - 1 && !current
                    Button {
                        player.seek(to: chapter.start)
                        if !player.isPlaying { player.resume() }
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(chapter.title)
                                    .font(.body.weight(current ? .semibold : .regular))
                                    .foregroundStyle(current ? accent : (done ? .secondary : .primary))
                                    .multilineTextAlignment(.leading)
                                Text("\(Formatters.playbackTime(chapter.start)) · \(AudiobookFormat.length(chapter.duration))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            if current {
                                Image(systemName: "waveform")
                                    .foregroundStyle(accent)
                                    .symbolEffect(.variableColor.iterative, isActive: player.isPlaying)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                    .id(chapter.index)
                }
            }
            .listStyle(.plain)
            .onAppear { proxy.scrollTo(player.chapterIndex, anchor: .center) }
        }
    }
}
