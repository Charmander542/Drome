import SwiftUI
import UIKit

/// Full-screen audiobook player.
///
/// Layout follows the dedicated audiobook apps: the scrubber covers the
/// *current chapter* (elapsed / −remaining), with "time left in book" — at the
/// current speed — under it. Chapter skip sits outside the ±seconds buttons,
/// and the tool row holds speed, sleep, bookmark, contents and output.
struct AudiobookNowPlayingView: View {
    @EnvironmentObject private var player: AudiobookPlayer
    /// Injected as `player.clock` from MainTabView (shadows the music clock).
    @EnvironmentObject private var clock: PlaybackClock
    @EnvironmentObject private var sleepTimer: SleepTimerController
    @EnvironmentObject private var session: AppSession
    @Environment(\.dromeAccent) private var accent
    var onClose: (() -> Void)?

    @State private var isSeeking = false
    @State private var seekTime: TimeInterval = 0
    @State private var dismissY: CGFloat = 0
    @State private var isDismissDragging = false
    @State private var showSpeed = false
    @State private var showSleep = false
    @State private var showContents = false
    @State private var showOutput = false
    @State private var toast: Toast?
    @State private var noteTarget: AudiobookBookmark?
    @State private var noteText = ""
    @State private var backdropFront = NowPlayingBackdrop.Layer()
    @State private var backdropBack = NowPlayingBackdrop.Layer()
    @State private var backdropFrontOpacity: Double = 1

    private struct Toast: Equatable {
        var text: String
        var bookmarkID: UUID?
    }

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
                    scrubber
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
                endOfTrackTitle: "End of chapter")
                .environmentObject(sleepTimer)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showContents) {
            AudiobookContentsSheet()
                .environmentObject(player)
                .environmentObject(clock)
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
        .alert("Bookmark note", isPresented: Binding(
            get: { noteTarget != nil },
            set: { if !$0 { noteTarget = nil } }
        )) {
            TextField("What happened here?", text: $noteText)
            Button("Save") {
                if var mark = noteTarget {
                    mark.note = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
                    player.updateBookmark(mark)
                }
                noteTarget = nil
            }
            Button("Cancel", role: .cancel) { noteTarget = nil }
        }
        .accessibilityIdentifier("drome.audiobook.nowplaying")
    }

    private var anySheet: Bool {
        showSpeed || showSleep || showContents || showOutput || noteTarget != nil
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
                player.stop()
                close()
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
        .accessibilityHint("Shows chapters and bookmarks")
    }

    // MARK: Scrubber (current chapter)

    private var chapterBounds: (start: TimeInterval, end: TimeInterval) {
        if let chapter = player.currentChapter, (player.loaded?.chapters.count ?? 0) > 1 {
            return (chapter.start, max(chapter.end, chapter.start + 0.1))
        }
        return (0, max(player.loaded?.duration ?? 0, 0.1))
    }

    private var scrubber: some View {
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
                    // Bookmarks inside this chapter.
                    ForEach(player.bookmarks.filter { $0.position >= bounds.start && $0.position < bounds.end }) { mark in
                        let x = CGFloat((mark.position - bounds.start) / length) * w
                        Capsule()
                            .fill(accent)
                            .frame(width: 3, height: 12)
                            .offset(x: max(0, min(w - 3, x - 1.5)))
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
            .accessibilityLabel("Chapter position")
            .accessibilityValue("\(Formatters.playbackTime(inChapter)) of \(Formatters.playbackTime(length))")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: player.skipForward()
                case .decrement: player.skipBackward()
                @unknown default: break
                }
            }

            HStack {
                Text(Formatters.playbackTime(inChapter))
                Spacer()
                Text("−" + Formatters.playbackTime(max(0, length - inChapter)))
            }
            .font(.caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(Color.white.opacity(0.6))

            Text(speed == 1
                 ? AudiobookFormat.remaining(bookLeft) + " in book"
                 : AudiobookFormat.remaining(bookLeft / speed) + " in book at " + AudiobookFormat.speed(speed))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.white.opacity(0.85))
        }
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
            tool(label: "Bookmark", symbol: "bookmark", highlighted: false,
                 accessibility: "Add bookmark") {
                addBookmark()
            }
            tool(label: "Contents", symbol: "list.bullet", highlighted: false,
                 accessibility: "Chapters and bookmarks") {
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

    // MARK: Bookmark toast

    private func addBookmark() {
        guard let mark = player.addBookmark() else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let text = "Bookmarked at \(Formatters.playbackTime(mark.position))"
        toast = Toast(text: text, bookmarkID: mark.id)
        dismissToastLater(text)
    }

    private func flash(_ text: String) {
        toast = Toast(text: text, bookmarkID: nil)
        dismissToastLater(text)
    }

    private func dismissToastLater(_ text: String) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_200_000_000)
            if toast?.text == text { toast = nil }
        }
    }

    @ViewBuilder
    private var toastView: some View {
        if let toast {
            HStack(spacing: 12) {
                Text(toast.text)
                    .font(.footnote.weight(.semibold))
                if let id = toast.bookmarkID {
                    Button("Add Note") {
                        if let mark = player.bookmarks.first(where: { $0.id == id }) {
                            noteText = mark.note
                            noteTarget = mark
                        }
                        self.toast = nil
                    }
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(accent)
                }
            }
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

// MARK: - Contents sheet (chapters + bookmarks)

struct AudiobookContentsSheet: View {
    enum Tab: String, CaseIterable { case chapters = "Chapters", bookmarks = "Bookmarks" }

    @EnvironmentObject private var player: AudiobookPlayer
    @EnvironmentObject private var clock: PlaybackClock
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dromeAccent) private var accent
    @State private var tab: Tab = .chapters
    @State private var editing: AudiobookBookmark?
    @State private var editText = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                switch tab {
                case .chapters: chapters
                case .bookmarks: bookmarks
                }
            }
            .navigationTitle(player.loaded?.book.title ?? "Contents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                if tab == .bookmarks {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            player.addBookmark()
                        } label: {
                            Image(systemName: "bookmark.badge.plus")
                        }
                        .accessibilityLabel("Add bookmark here")
                    }
                }
            }
            .alert("Edit note", isPresented: Binding(
                get: { editing != nil },
                set: { if !$0 { editing = nil } }
            )) {
                TextField("Note", text: $editText)
                Button("Save") {
                    if var mark = editing {
                        mark.note = editText.trimmingCharacters(in: .whitespacesAndNewlines)
                        player.updateBookmark(mark)
                    }
                    editing = nil
                }
                Button("Cancel", role: .cancel) { editing = nil }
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

    @ViewBuilder
    private var bookmarks: some View {
        if player.bookmarks.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "bookmark")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("No bookmarks yet")
                    .font(.headline)
                Text("Tap Bookmark on the player to mark a moment. Add a note so you remember why.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(player.bookmarks) { mark in
                    Button {
                        player.seek(to: mark.position)
                        if !player.isPlaying { player.resume() }
                        dismiss()
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "bookmark.fill")
                                .foregroundStyle(accent)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(mark.note.isEmpty ? "Untitled bookmark" : mark.note)
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(mark.note.isEmpty ? .secondary : .primary)
                                    .multilineTextAlignment(.leading)
                                Text([Formatters.playbackTime(mark.position), mark.chapterTitle]
                                        .compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(mark.created.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            player.deleteBookmark(mark)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        Button {
                            editText = mark.note
                            editing = mark
                        } label: {
                            Label("Note", systemImage: "square.and.pencil")
                        }
                        .tint(.gray)
                    }
                    .contextMenu {
                        Button {
                            editText = mark.note
                            editing = mark
                        } label: {
                            Label("Edit Note", systemImage: "square.and.pencil")
                        }
                        Button(role: .destructive) {
                            player.deleteBookmark(mark)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
            .listStyle(.plain)
        }
    }
}
