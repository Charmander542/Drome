import SwiftUI
import UIKit

/// Synced lyrics with duet left/right alignment.
/// Layout stays fixed (same font size for every line) so highlighting and
/// auto-scroll never shove neighboring lines around.
extension EnvironmentValues {
    /// False while Now Playing keeps the lyrics alive behind the Song tab:
    /// display links pause, and the sheet re-anchors (without animating)
    /// when it's shown again — so switching tabs doesn't rebuild it and
    /// scroll it from the top.
    @Entry var lyricsVisible: Bool = true
}

struct LyricsView: View {
    let song: Song
    @Environment(\.lyricsVisible) private var isVisible

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var player: PlayerEngine
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var document: LyricsDocument?
    @State private var isLoading = true
    @State private var error: String?
    @State private var activeIndex: Int = 0
    /// Scroll can lead the sung line so the coming line is already centered
    /// (Apple Music / Spotify feel). Word lighting still keys off `activeIndex`.
    @State private var scrollIndex: Int = 0
    @State private var userOffsetMs: Int = 0
    /// Global Bluetooth / speaker lag from Settings (display-only; not seek).
    @State private var routeLagMs: Int = LyricsPreferences.routeLagMs
    /// Listen-to-align: next line tap sets the per-song offset instead of seeking.
    @State private var alignMode = false
    @State private var alignFlash: String?
    /// Last presentation time, kept off `@State` so a 60 Hz poll does not
    /// rebuild the lyric sheet. Only a line change writes view state.
    @State private var playhead = PlayheadScratch()
    @State private var userScrolling = false
    @State private var reenableFollowTask: Task<Void, Never>?
    @State private var lastScrolledIndex: Int = -1
    /// How far ahead of a line stamp we start scrolling it into place.
    /// Slightly longer than the scroll animation so the ease finishes near the stamp.
    private let scrollLeadMs = 400
    /// Auto-scroll ease between lyric lines (not a spring — springs felt late vs vocal).
    private let lineScrollDuration: Double = 0.34
    /// Active-line scale / chrome ease when focus moves line → line.
    private let lineFocusDuration: Double = 0.28
    /// True after a scrub/seek jump — auto-scroll snaps once without animating
    /// through every line between the old and new playhead.
    @State private var scrubSuppressScroll = false
    @State private var wasSeekInFlight = false
    /// Bumped when a seek settles so we re-anchor even if `activeIndex` was
    /// already updated while scroll was suppressed.
    @State private var seekSnapToken = 0
    /// True while a foreground snap is writing scrollIndex — skip the animated
    /// onChange(scrollIndex) path so only the instant seekSnapToken scroll runs.
    @State private var snapPending = false
    /// Stamp/source fingerprint the stored nudge was loaded for.
    @State private var offsetStampKey: String = ""
    /// Karaoke mode is on: the sung line fills word by word instead of
    /// fading each word in.
    @State private var karaokeSweep = false
    /// When someone is singing, per song (karaoke's separated vocals).
    @State private var vocalActivity: [String: [VocalSegment]] = [:]

    private enum LineState {
        case past, active, upcoming
    }

    /// Presentation time + per-song nudge + global route lag.
    /// No `AVAudioSession.outputLatency` — `karaokeElapsed()` is presentation time.
    private func syncElapsedMs() -> Int {
        LyricsClock.syncMilliseconds(
            presentationSeconds: player.karaokeElapsed(),
            userOffsetMs: userOffsetMs,
            routeLagMs: routeLagMs)
    }

    /// Holds the previous playhead without publishing a SwiftUI update.
    private final class PlayheadScratch {
        var lastMs: Int = -1
    }

    var body: some View {
        Group {
            if isLoading && document == nil {
                LoadingStateView(message: "Loading lyrics…")
            } else if let error, document == nil {
                ErrorStateView(message: error) { Task { await load(force: true) } }
            } else if let document, !document.lines.isEmpty {
                lyricsBody(document)
            } else if isLoading {
                LoadingStateView(message: "Loading lyrics…")
            } else {
                EmptyStateView(
                    title: "No lyrics yet",
                    systemImage: "text.quote",
                    message: "Checked Navidrome and LRCLIB. The background indexer fills this over time.")
            }
        }
        .task(id: song.id) {
            activeIndex = 0
            scrollIndex = 0
            lastScrolledIndex = -1
            userScrolling = false
            scrubSuppressScroll = false
            wasSeekInFlight = false
            playhead.lastMs = -1
            offsetStampKey = ""
            userOffsetMs = 0
            alignMode = false
            alignFlash = nil
            routeLagMs = LyricsPreferences.routeLagMs
            await load(force: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: LyricsPreferences.routeLagDidChange)) { _ in
            routeLagMs = LyricsPreferences.routeLagMs
            refreshLineIndex()
        }
        // AV often refines duration after the first buffer — re-align LRCLIB
        // stamps once the live length settles so mid-song words stay locked.
        .onChange(of: player.duration) { _, newDuration in
            guard newDuration > 1, let doc = document, doc.source.hasPrefix("lrclib") else { return }
            let aligned = realignToPlayhead(doc)
            if aligned.lines.map(\.startMs) != doc.lines.map(\.startMs)
                || aligned.matchedDurationSec != doc.matchedDurationSec {
                document = aligned
            }
        }
        .onChange(of: userOffsetMs) { _, _ in
            refreshLineIndex()
        }
        .onChange(of: player.seekSettledToken) { _, _ in
            // Seek can finish while paused — no Timeline tick would clear suppress.
            refreshLineIndex()
        }
        .onChange(of: document?.timingStamp) { _, _ in
            applyOffsetForCurrentDocument()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                snapToPlayerNow()
            }
        }
        .onChange(of: isVisible) { _, visible in
            // Kept alive behind the Song tab: jump (no animation) to where
            // the song is now, before the sheet fades in.
            if visible { snapToPlayerNow() }
        }
        // Belt-and-suspenders with scenePhase — some iOS versions deliver
        // willEnterForeground before `.active`, and karaoke must not wait.
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.willEnterForegroundNotification)
        ) { _ in
            snapToPlayerNow()
        }
        // Line changes only. Word lights live inside the current line so this
        // sheet is not rebuilt on every frame.
        .background {
            TimelineView(
                .animation(
                    minimumInterval: 1.0 / 60.0,
                    paused: scenePhase == .background || !isVisible
                        || (!player.isPlaying && !player.isSeekInFlight))
            ) { timeline in
                Color.clear
                    .onChange(of: timeline.date) { _, _ in
                        refreshLineIndex()
                    }
                    .onAppear {
                        // Restart the display tick after the view returns.
                        snapToPlayerNow()
                        refreshLineIndex()
                    }
            }
        }
    }

    /// Re-anchor highlights from `AVPlayer.currentTime` — no cached/soft clock.
    /// Runs on scenePhase `.active`, willEnterForeground, and TimelineView appear
    /// so the first frame after returning matches the song time (no ~1 s catch-up).
    private func snapToPlayerNow() {
        let ms = syncElapsedMs()
        // Clear jump-suppress so a stale lastMs from background does not treat
        // the real playhead as a scrub and delay scroll for 350 ms.
        scrubSuppressScroll = false
        wasSeekInFlight = false
        reenableFollowTask?.cancel()
        playhead.lastMs = ms
        lastScrolledIndex = -1
        snapPending = true
        seekSnapToken &+= 1
        guard let document, document.synced else {
            snapPending = false
            return
        }
        activeIndex = activeLineIndex(at: ms, in: document)
        scrollIndex = scrollLineIndex(at: ms, in: document)
    }

    private func refreshLineIndex() {
        let ms = syncElapsedMs()
        let seeking = player.isSeekInFlight
        let previous = playhead.lastMs
        if previous >= 0 {
            let jumpMs = abs(ms - previous)
            if seeking {
                // Follow the optimistic seek target immediately (no scroll chase
                // through every line between old and new).
                scrubSuppressScroll = true
                wasSeekInFlight = true
                lastScrolledIndex = -1
            } else if wasSeekInFlight {
                // Seek finished — one instant re-anchor at the new line.
                wasSeekInFlight = false
                scrubSuppressScroll = false
                lastScrolledIndex = -1
                snapPending = true
                seekSnapToken &+= 1
            } else if jumpMs > 1_400 {
                // Large playhead jump without an in-flight seek flag (remote / clamp).
                scrubSuppressScroll = true
                lastScrolledIndex = -1
                reenableFollowTask?.cancel()
                reenableFollowTask = Task {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    guard !Task.isCancelled else { return }
                    scrubSuppressScroll = false
                    lastScrolledIndex = -1
                    snapPending = true
                    seekSnapToken &+= 1
                }
            }
        } else if seeking {
            scrubSuppressScroll = true
            wasSeekInFlight = true
            lastScrolledIndex = -1
        }
        playhead.lastMs = ms

        guard let document, document.synced else { return }
        let idx = activeLineIndex(at: ms, in: document)
        if idx != activeIndex {
            activeIndex = idx
        }
        // While a seek is in flight, pin scroll to the heard line (no scroll-lead
        // preview) so we don't center the *next* lyric before audio lands.
        let scrollTo = seeking
            ? idx
            : scrollLineIndex(at: ms, in: document)
        if scrollTo != scrollIndex {
            scrollIndex = scrollTo
        }
    }

    /// When LRCLIB’s timed master differs slightly from the file actually
    /// playing, re-scale once against `player.duration`.
    ///
    /// `matchedDurationSec` is the timebase the stamps already live on (master
    /// or a prior library-duration align) — never re-stretch from the raw
    /// LRCLIB length after `LyricsService` has already scaled.
    private func realignToPlayhead(_ document: LyricsDocument) -> LyricsDocument {
        guard document.source.hasPrefix("lrclib"),
              let fromSec = document.matchedDurationSec, fromSec > 0,
              player.duration > 1
        else { return document }
        let toSec = Int((player.duration).rounded())
        guard toSec > 0, abs(toSec - fromSec) > 0 else { return document }
        let scaled = LRCParser.scale(
            document.lines,
            fromDurationMs: fromSec * 1000,
            toDurationMs: toSec * 1000)
        guard scaled.map(\.startMs) != document.lines.map(\.startMs) else {
            // Within the no-op band — still remember the live duration so a
            // later duration refine doesn’t try to scale from a stale master.
            var copy = document
            copy.matchedDurationSec = toSec
            return copy
        }
        return LyricsDocument(
            lines: scaled,
            synced: document.synced,
            source: document.source,
            timingOffsetMs: document.timingOffsetMs,
            matchedDurationSec: toSec,
            wordTiming: document.wordTiming,
            alignedMarker: document.alignedMarker,
            lrclibId: document.lrclibId)
    }

    private func lyricsBody(_ document: LyricsDocument) -> some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                // Eager VStack (not Lazy) keeps measured heights stable for smooth scrollTo.
                VStack(spacing: 0) {
                    let voiceEnds = karaokeSweep && document.synced
                        ? lineVoiceEnds(document)
                        : [:]
                    let gaps = karaokeSweep && document.synced
                        ? Dictionary(
                            LRCParser.breaks(
                                lines: document.lines,
                                finishedMs: voiceEnds.isEmpty ? nil : { voiceEnds[$0] }
                            ).map { ($0.afterIndex, $0) },
                            uniquingKeysWith: { first, _ in first })
                        : [:]
                    if let intro = gaps[-1] {
                        BreakDots(
                            gap: intro,
                            isNear: activeIndex == 0,
                            userOffsetMs: userOffsetMs,
                            routeLagMs: routeLagMs)
                    }
                    ForEach(Array(document.lines.enumerated()), id: \.element.id) { index, line in
                        KaraokeLine(
                            line: line,
                            state: lineState(index: index, active: activeIndex, synced: document.synced),
                            userOffsetMs: userOffsetMs,
                            routeLagMs: routeLagMs,
                            focusDuration: lineFocusDuration,
                            sweep: karaokeSweep,
                            voiceEndMs: voiceEnds[index],
                            lineCapMs: nextStartMs(after: index, in: document)
                        )
                        .id(line.id)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if alignMode {
                                applyTapSync(line: line, index: index)
                            } else {
                                seekToLine(line, index: index)
                            }
                        }
                        if let gap = gaps[index] {
                            BreakDots(
                                gap: gap,
                                isNear: activeIndex == index || activeIndex == index + 1,
                                userOffsetMs: userOffsetMs,
                                routeLagMs: routeLagMs)
                        }
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 4)
                .padding(.bottom, 160)
                .frame(maxWidth: .infinity)
            }
            .onReceive(session.singAlong.$isEnabled) { karaokeSweep = $0 }
            .onReceive(session.singAlong.$activity) { vocalActivity = $0 }
            .simultaneousGesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { value in
                        guard !userScrolling else { return }
                        // Finger moving up through the list = reading ahead.
                        if value.translation.height < -8 || abs(value.translation.width) > 20 {
                            userScrolling = true
                            reenableFollowTask?.cancel()
                        }
                    }
                    .onEnded { _ in
                        guard userScrolling else { return }
                        reenableFollowTask?.cancel()
                        reenableFollowTask = Task {
                            try? await Task.sleep(nanoseconds: 2_800_000_000)
                            guard !Task.isCancelled else { return }
                            userScrolling = false
                            lastScrolledIndex = -1
                        }
                    }
            )
            .onChange(of: scrollIndex) { _, newValue in
                let animate = !snapPending && !scrubSuppressScroll && !player.isSeekInFlight
                snapPending = false
                scrollToActive(
                    proxy: proxy,
                    document: document,
                    index: newValue,
                    animated: animate)
            }
            .onChange(of: seekSnapToken) { _, _ in
                scrollToActive(
                    proxy: proxy,
                    document: document,
                    index: scrollIndex,
                    animated: false)
                // Same-line snaps never hit the scrollIndex path that clears
                // snapPending — clear on the next turn so later line changes animate.
                DispatchQueue.main.async { snapPending = false }
            }
            .onChange(of: document.lines.first?.id) { _, _ in
                // New document identity (reload) — keep current playhead line,
                // never snap to the top of the sheet.
                lastScrolledIndex = -1
                let ms = syncElapsedMs()
                let idx = document.synced
                    ? activeLineIndex(at: ms, in: document)
                    : activeIndex
                activeIndex = idx
                scrollIndex = document.synced ? scrollLineIndex(at: ms, in: document) : idx
                scrollToActive(proxy: proxy, document: document, index: scrollIndex, animated: false)
            }
            .onAppear {
                scrollToActive(proxy: proxy, document: document, index: scrollIndex, animated: false)
            }
        }
        .overlay(alignment: .bottom) {
            if document.synced {
                VStack(spacing: 8) {
                    if alignMode {
                        Text(alignFlash ?? "Tap the line you’re hearing")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(DromeTheme.accent.opacity(0.92), in: Capsule())
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                    syncChrome(document)
                }
                .animation(.easeOut(duration: 0.2), value: alignMode)
                .animation(.easeOut(duration: 0.2), value: alignFlash)
            } else {
                Text(sourceLabel(document.source))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.white.opacity(0.4))
                    .padding(.bottom, 10)
            }
        }
    }

    private func syncChrome(_ document: LyricsDocument) -> some View {
        // Word-synced tracks need finer nudges (0.05 s); line karaoke stays at ±0.5 s.
        let stepMs = document.wordTiming == .measured ? 50 : 500
        let wordSynced = document.wordTiming == .measured
        return HStack(spacing: 10) {
            Button {
                nudgeOffset(by: -stepMs)
            } label: {
                Image(systemName: "minus.circle.fill")
                    .font(.title3)
                    .foregroundStyle(Color.white.opacity(0.75))
                    .frame(minWidth: 40, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Running early")
            .accessibilityHint(
                wordSynced
                    ? "Delay the highlight by 0.05 seconds when lyrics appear ahead of the vocal"
                    : "Delay the highlight when lyrics appear ahead of the vocal")

            VStack(spacing: 2) {
                Text(offsetLabel(wordSynced: wordSynced))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.85))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if let timing = timingLabel(document) {
                    Text(timing)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(
                            document.wordTiming == .measured
                                ? DromeTheme.accent.opacity(0.9)
                                : Color.white.opacity(0.55))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                if routeLagMs > 0, !dynamicTypeSize.isAccessibilitySize {
                    Text("Lag +\(routeLagMs)ms")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.white.opacity(0.45))
                        .lineLimit(1)
                } else if !dynamicTypeSize.isAccessibilitySize {
                    Text(sourceLabel(document.source))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.white.opacity(0.4))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
            .onLongPressGesture {
                userOffsetMs = 0
                Self.saveOffset(
                    0,
                    serverKey: session.account.serverKey,
                    songId: song.id,
                    source: document.source,
                    stamp: document.timingStamp)
                refreshLineIndex()
            }
            .accessibilityHint("Long press to reset sync")

            Button {
                nudgeOffset(by: stepMs)
            } label: {
                Image(systemName: "plus.circle.fill")
                    .font(.title3)
                    .foregroundStyle(Color.white.opacity(0.75))
                    .frame(minWidth: 40, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Running late")
            .accessibilityHint(
                wordSynced
                    ? "Advance the highlight by 0.05 seconds when lyrics lag behind the vocal"
                    : "Advance the highlight when lyrics lag behind the vocal")

            Button {
                alignMode.toggle()
                alignFlash = nil
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } label: {
                Text(alignMode ? "Done" : "Align")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(alignMode ? DromeTheme.accent : Color.white.opacity(0.85))
                    .padding(.horizontal, 10)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(alignMode ? "Cancel align" : "Listen and align")
            .accessibilityHint("Tap Align, then tap the lyric line you’re hearing to fix sync")

            Button {
                Task { await load(force: true) }
            } label: {
                Image(systemName: "arrow.clockwise.circle.fill")
                    .font(.title3)
                    .foregroundStyle(Color.white.opacity(0.55))
                    .frame(minWidth: 40, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Reload lyrics")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.bottom, 12)
        .modifier(LyricsSyncChromeScroller(enabled: dynamicTypeSize.isAccessibilitySize))
    }

    /// Listen-to-align: lock the tapped line’s stamp to the current playhead.
    private func applyTapSync(line: LRCParser.Line, index: Int) {
        let start = line.startMs ?? line.words.first?.startMs
        guard let start else { return }
        // Heard now at P; keep global route lag and solve per-song nudge so
        // P + nudge + routeLag ≈ line start.
        let presentationMs = LyricsClock.syncMilliseconds(
            presentationSeconds: player.karaokeElapsed(),
            userOffsetMs: 0,
            routeLagMs: 0)
        let next = LyricsClock.tapSyncOffsetMs(
            lineStartMs: start,
            presentationMs: presentationMs + routeLagMs)
        userOffsetMs = next
        Self.saveOffset(
            next,
            serverKey: session.account.serverKey,
            songId: song.id,
            source: document?.source,
            stamp: document?.timingStamp)
        activeIndex = index
        scrollIndex = index
        lastScrolledIndex = index
        alignMode = false
        let label = next == 0 ? "Synced" : String(format: "Synced %+.0fms", Double(next))
        alignFlash = label
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        refreshLineIndex()
        Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if alignFlash == label { alignFlash = nil }
        }
    }

    private func offsetLabel(wordSynced: Bool) -> String {
        if userOffsetMs == 0 { return "Sync" }
        if wordSynced {
            return String(format: "%+dms", userOffsetMs)
        }
        let seconds = Double(userOffsetMs) / 1000.0
        return String(format: "%+.1fs", seconds)
    }

    private func nudgeOffset(by delta: Int) {
        // Clamp to ±8s — beyond that the match is probably wrong.
        userOffsetMs = min(8_000, max(-8_000, userOffsetMs + delta))
        Self.saveOffset(
            userOffsetMs,
            serverKey: session.account.serverKey,
            songId: song.id,
            source: document?.source,
            stamp: document?.timingStamp)
        refreshLineIndex()
    }

    /// Reload or clear the per-song nudge when the timing stamp changes.
    private func applyOffsetForCurrentDocument() {
        guard let document else { return }
        let key = "\(session.account.serverKey)|\(song.id)|\(document.timingStamp)"
        guard key != offsetStampKey else { return }
        offsetStampKey = key
        userOffsetMs = Self.loadOffset(
            serverKey: session.account.serverKey,
            songId: song.id,
            source: document.source,
            stamp: document.timingStamp)
    }

    private func scrollToActive(proxy: ScrollViewProxy, document: LyricsDocument, index: Int, animated: Bool) {
        guard document.synced, !userScrolling else { return }
        // While scrubbing, update highlights but don't chase the list — a seek
        // that flickers through 0 would yank the sheet to the first line.
        if scrubSuppressScroll || player.isSeekInFlight {
            return
        }
        guard document.lines.indices.contains(index) else { return }
        guard index != lastScrolledIndex else { return }
        lastScrolledIndex = index
        let id = document.lines[index].id
        if animated {
            // Ease between lines — short enough to stay with the vocal, long
            // enough that adjacent lines don't snap into place.
            withAnimation(.easeInOut(duration: lineScrollDuration)) {
                proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: 0.38))
            }
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: 0.38))
            }
        }
    }

    /// Per line, when the voice singing its last word stops (lyrics
    /// timebase), from the separated vocals. Empty without a timeline.
    private func lineVoiceEnds(_ document: LyricsDocument) -> [Int: Int] {
        guard let segments = vocalActivity[song.id], !segments.isEmpty else { return [:] }
        // Lyrics light when presentation + nudge reaches a stamp, so a stamp
        // is heard at (stamp - nudge) on the audio's timeline.
        let nudge = userOffsetMs + routeLagMs
        var out: [Int: Int] = [:]
        for (index, line) in document.lines.enumerated() {
            guard let last = line.lastSungWord,
                  let end = LyricsClock.voiceEndMs(afterMs: last.startMs - nudge, in: segments)
            else { continue }
            out[index] = end + nudge
        }
        return out
    }

    private func nextStartMs(after index: Int, in document: LyricsDocument) -> Int? {
        document.lines[(index + 1)...].first(where: { $0.startMs != nil })?.startMs
    }

    private func lineState(index: Int, active: Int, synced: Bool) -> LineState {
        guard synced else { return .upcoming }
        if index < active { return .past }
        if index == active { return .active }
        return .upcoming
    }

    /// Jump playback to the tapped line's stamp. Uses `seekExact` so streaming
    /// buffers can't clamp a mid-song lyric into a random early second.
    private func seekToLine(_ line: LRCParser.Line, index: Int) {
        let start = line.startMs ?? line.words.first?.startMs
        guard let start else { return }
        userScrolling = false
        reenableFollowTask?.cancel()
        // Pin UI to the tapped line immediately; PlayerEngine publishes the
        // optimistic seek target so refreshLineIndex won't yank us back.
        scrubSuppressScroll = true
        wasSeekInFlight = true
        lastScrolledIndex = -1
        activeIndex = index
        scrollIndex = index
        snapPending = true
        seekSnapToken &+= 1
        // Undo the sync nudge so audio lands where this stamp was authored.
        let seekTo = max(0, Double(start - userOffsetMs) / 1000.0)
        playhead.lastMs = LyricsClock.syncMilliseconds(
            presentationSeconds: seekTo,
            userOffsetMs: userOffsetMs,
            routeLagMs: routeLagMs)
        if session.connect?.isRemote == true {
            Task {
                await session.connect?.sendRemote(ConnectCommandType.seek, seekTo: seekTo)
            }
        } else {
            player.seekExact(to: seekTo)
        }
    }

    private func activeLineIndex(at elapsedMs: Int, in document: LyricsDocument) -> Int {
        // Heard stamp + mid-break focus for scale / past-upcoming chrome.
        // Word lighting still waits on each cue’s start.
        LRCParser.currentLineIndex(lines: document.lines, atMs: elapsedMs)
    }

    /// Scroll target may lead the sung line so the next lyric is centered
    /// just before it starts — without advancing word karaoke early.
    private func scrollLineIndex(at elapsedMs: Int, in document: LyricsDocument) -> Int {
        let heard = LRCParser.activeLineIndex(lines: document.lines, atMs: elapsedMs)
        if heard + 1 < document.lines.count,
           let nextStart = document.lines[heard + 1].startMs,
           nextStart > elapsedMs,
           nextStart - elapsedMs <= scrollLeadMs {
            return heard + 1
        }
        return activeLineIndex(at: elapsedMs, in: document)
    }

    private func sourceLabel(_ source: String) -> String {
        switch source {
        case "navidrome", "navidrome.v2", "navidrome.v3", "navidrome.v4", "navidrome.v5",
             "sidecar", "sidecar.v1", "offline", "offline.v1":
            return "From your library"
        case "lrclib", "lrclib.v2", "lrclib.v3", "lrclib.v4", "lrclib.v5", "lrclib.v6":
            return "From LRCLIB"
        default: return ""
        }
    }

    private func timingLabel(_ document: LyricsDocument) -> String? {
        guard document.synced else { return nil }
        switch document.wordTiming {
        case .measured: return "Word-synced"
        case .approximated: return "Approx. word timing"
        case .none: return nil
        }
    }

    private func load(force: Bool) async {
        // Keep showing the current sheet while refreshing — blanking the view
        // reset scroll to the top and felt like the lyric connection "broke".
        let showSpinner = document == nil
        if showSpinner { isLoading = true }
        error = nil
        defer { isLoading = false }
        let fetched: LyricsDocument?
        if force {
            fetched = await session.lyricsService.refetch(for: song)
        } else {
            fetched = await session.lyricsService.lyrics(for: song)
        }
        if let fetched {
            let aligned = realignToPlayhead(fetched)
            lastScrolledIndex = -1
            document = aligned
            applyOffsetForCurrentDocument()
            if aligned.synced {
                let ms = syncElapsedMs()
                activeIndex = activeLineIndex(at: ms, in: aligned)
                scrollIndex = scrollLineIndex(at: ms, in: aligned)
            }
        } else if document == nil {
            document = nil
        }
    }

    private static func offsetKey(serverKey: String, songId: String) -> String {
        "drome.lyricsSyncOffset.\(serverKey).\(songId)"
    }

    private static func loadOffset(
        serverKey: String,
        songId: String,
        source: String?,
        stamp: String
    ) -> Int {
        let key = offsetKey(serverKey: serverKey, songId: songId)
        guard let stored = UserDefaults.standard.dictionary(forKey: key) else {
            // Legacy unscoped Int — migrate once, then drop.
            let legacyKey = "drome.lyricsSyncOffset.\(songId)"
            let legacy = UserDefaults.standard.integer(forKey: legacyKey)
            if legacy != 0 {
                saveOffset(
                    legacy,
                    serverKey: serverKey,
                    songId: songId,
                    source: source,
                    stamp: stamp)
                UserDefaults.standard.removeObject(forKey: legacyKey)
            }
            return legacy
        }
        let ms = stored["ms"] as? Int ?? 0
        guard ms != 0 else { return 0 }
        if let savedStamp = stored["stamp"] as? String {
            // Reset only when the stamp fingerprint changes (companion rewrite).
            if savedStamp != stamp {
                return 0
            }
            return ms
        }
        // Migrated {ms, source} without stamp — keep once, then persist stamp.
        saveOffset(ms, serverKey: serverKey, songId: songId, source: source, stamp: stamp)
        return ms
    }

    private static func saveOffset(
        _ ms: Int,
        serverKey: String,
        songId: String,
        source: String?,
        stamp: String?
    ) {
        let key = offsetKey(serverKey: serverKey, songId: songId)
        if ms == 0 {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            var payload: [String: Any] = ["ms": ms]
            if let source {
                payload["source"] = source
            }
            if let stamp, !stamp.isEmpty {
                payload["stamp"] = stamp
            }
            UserDefaults.standard.set(payload, forKey: key)
        }
    }

    // MARK: - Break

    /// Karaoke: three dots in an instrumental break. They light one by one
    /// across the break, breathe while it lasts, and fade out just before
    /// the next line so you know the singing is coming back. Always takes
    /// the same height so the sheet doesn't shift when a break starts.
    private struct BreakDots: View {
        let gap: LRCParser.Break
        /// Only the break next to the sung line runs the display link.
        let isNear: Bool
        let userOffsetMs: Int
        let routeLagMs: Int

        @EnvironmentObject private var player: PlayerEngine
        @Environment(\.scenePhase) private var scenePhase
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.lyricsVisible) private var isVisible

        /// Fade-out before the next line starts.
        private static let outroMs = 450.0

        var body: some View {
            Group {
                if isNear {
                    TimelineView(
                        .animation(
                            minimumInterval: 1.0 / 30.0,
                            paused: scenePhase == .background || !isVisible || !player.isPlaying)
                    ) { context in
                        dots(atMs: LyricsClock.syncMilliseconds(
                            presentationSeconds: player.karaokeElapsed(),
                            userOffsetMs: userOffsetMs,
                            routeLagMs: routeLagMs),
                             date: context.date)
                    }
                } else {
                    dots(atMs: nil, date: .distantPast)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 30)
            .padding(.vertical, 4)
            .accessibilityHidden(true)
        }

        private func dots(atMs: Int?, date: Date) -> some View {
            let length = Double(max(gap.endMs - gap.startMs, 1))
            let inBreak = atMs.map { $0 >= gap.startMs && $0 < gap.endMs } ?? false
            let progress = atMs.map { min(max(Double($0 - gap.startMs) / length, 0), 1) } ?? 0
            let remaining = atMs.map { Double(gap.endMs - $0) } ?? 0
            // 1 → 0 over the last moments of the break.
            let outro = inBreak ? min(max(remaining / Self.outroMs, 0), 1) : 1
            let phase = date.timeIntervalSinceReferenceDate
            let breathe = inBreak && !reduceMotion ? 1 + 0.12 * sin(phase * 2 * .pi / 2.2) : 1
            return HStack(spacing: 9) {
                ForEach(0..<3, id: \.self) { i in
                    let lit = inBreak ? min(max(progress * 3 - Double(i), 0), 1) : 0
                    Circle()
                        .fill(Color.white.opacity(0.22 + 0.78 * lit))
                        .frame(width: 11, height: 11)
                }
            }
            .scaleEffect(breathe * (0.6 + 0.4 * outro), anchor: .leading)
            .opacity(inBreak ? outro : 0.35)
            .padding(.leading, 2)
        }
    }

    // MARK: - Line

    private struct KaraokeLine: View {
        let line: LRCParser.Line
        let state: LineState
        let userOffsetMs: Int
        var routeLagMs: Int = 0
        var focusDuration: Double = 0.28
        /// Fill each word left to right over its sung time (karaoke mode).
        var sweep: Bool = false
        /// When the voice actually stops after the last word, if measured.
        var voiceEndMs: Int? = nil
        /// The next line's start — the last word never fills past it.
        var lineCapMs: Int? = nil

        @EnvironmentObject private var player: PlayerEngine
        @Environment(\.scenePhase) private var scenePhase
        @Environment(\.lyricsVisible) private var isVisible

        /// Same size for every line — only opacity / scale change, so neighbors don't jump.
        /// Uncapped so AX3 and AX5 are actually different sizes.
        @ScaledMetric(relativeTo: .title2) private var scaledBase: CGFloat = 24
        @ScaledMetric(relativeTo: .caption) private var markerSize: CGFloat = 15
        @Environment(\.dynamicTypeSize) private var dynamicTypeSize
        private var baseSize: CGFloat { scaledBase }

        var body: some View {
            VStack(alignment: stackAlignment, spacing: 3) {
                if let label = line.singerLabel {
                    Text(label)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(labelColor)
                        .opacity(state == .upcoming ? 0.35 : 1)
                }

                words
                    .frame(
                        maxWidth: dynamicTypeSize.isAccessibilitySize
                            ? .infinity
                            : (line.side == .group ? 300 : 270),
                        alignment: frameAlignment)
            }
            .frame(maxWidth: .infinity, alignment: frameAlignment)
            .padding(.leading, line.side == .secondary ? 28 : 0)
            .padding(.trailing, line.side == .primary ? 28 : 0)
            // Scale does not affect layout — keeps scroll positions stable.
            // Ease (not spring): spring settle made the active line feel late vs the vocal.
            .scaleEffect(state == .active ? 1.05 : 1.0, anchor: scaleAnchor)
            .animation(.easeOut(duration: focusDuration), value: state)
        }

        @ViewBuilder
        private var words: some View {
            if !line.words.isEmpty {
                if state == .active {
                    // Only the sung line tracks the display link.
                    TimelineView(
                        .animation(
                            minimumInterval: 1.0 / 60.0,
                            paused: scenePhase == .background || !isVisible
                                || (!player.isPlaying && !player.isSeekInFlight))
                    ) { _ in
                        let atMs = LyricsClock.syncMilliseconds(
                            presentationSeconds: player.karaokeElapsed(),
                            userOffsetMs: userOffsetMs,
                            routeLagMs: routeLagMs)
                        if sweep {
                            sweepRun(atMs: atMs)
                                .textRenderer(KaraokeSweepRenderer(
                                    unlitOpacity: LyricsClock.unsungOpacity,
                                    feather: baseSize * 0.6))
                                .multilineTextAlignment(textAlignment)
                                .transaction { $0.animation = nil }
                        } else {
                            wordRun(atMs: atMs)
                                .multilineTextAlignment(textAlignment)
                                .transaction { $0.animation = nil }
                        }
                    }
                } else {
                    // Same word layout as the active run so focus handoff doesn't
                    // reflow glyphs when leaving / approaching the sung line.
                    staticWordRun(opacity: state == .past ? 0.58 : LyricsClock.unsungOpacity)
                        .multilineTextAlignment(textAlignment)
                }
            } else {
                Text(line.text.isEmpty ? " " : line.text)
                    .font(.system(size: baseSize, weight: .semibold))
                    .foregroundStyle(baseColor)
                    .multilineTextAlignment(textAlignment)
            }
        }

        /// One `Text` so wrapping stays natural. Each word eases in on its stamp
        /// (`LyricsClock` lead + arrival) and stays lit — no trailing dim, no glyph sweep.
        private func wordRun(atMs: Int) -> Text {
            line.words.enumerated().reduce(Text("")) { partial, item in
                let word = item.element
                let gap = item.offset == 0 ? "" : " "
                let opacity = LyricsClock.wordOpacity(elapsedMs: word.elapsed(atMs: atMs))
                let piece = Text(gap + word.text)
                    .font(.system(
                        size: word.marker ? markerSize : baseSize,
                        weight: word.marker ? .semibold : .semibold))
                    .foregroundColor(Color.white.opacity(opacity))
                return partial + piece
            }
        }

        /// Karaoke: every word is drawn full white and tagged with how far
        /// through it the singer is; `KaraokeSweepRenderer` draws the unsung
        /// part dim and the sung part bright with a soft edge between.
        /// Same glyphs and spacing as `wordRun`, so wrapping doesn't change.
        private func sweepRun(atMs: Int) -> Text {
            let words = line.words
            return words.enumerated().reduce(Text("")) { partial, item in
                let (index, word) = item
                let gap = Text(index == 0 ? "" : " ")
                    .font(.system(size: baseSize, weight: .semibold))
                var piece = Text(word.text)
                    .font(.system(size: word.marker ? markerSize : baseSize, weight: .semibold))
                if word.marker {
                    let opacity = LyricsClock.wordOpacity(elapsedMs: word.elapsed(atMs: atMs))
                    piece = piece.foregroundColor(Color.white.opacity(opacity))
                } else {
                    let progress = LyricsClock.wordSweep(
                        elapsedMs: word.elapsed(atMs: atMs),
                        durationMs: LyricsClock.sweepDurationMs(
                            words: words, index: index,
                            voiceEndMs: voiceEndMs, lineCapMs: lineCapMs))
                    piece = piece
                        .foregroundColor(.white)
                        .customAttribute(KaraokeSweepProgress(value: progress))
                }
                return partial + gap + piece
            }
        }

        /// Inactive lines keep the per-word Text shape so scale/color ease cleanly.
        private func staticWordRun(opacity: Double) -> Text {
            line.words.enumerated().reduce(Text("")) { partial, item in
                let word = item.element
                let gap = item.offset == 0 ? "" : " "
                let piece = Text(gap + word.text)
                    .font(.system(
                        size: word.marker ? markerSize : baseSize,
                        weight: .semibold))
                    .foregroundColor(Color.white.opacity(opacity))
                return partial + piece
            }
        }

        private var stackAlignment: HorizontalAlignment {
            switch line.side {
            case .primary: return .leading
            case .secondary: return .trailing
            case .group: return .center
            }
        }

        private var frameAlignment: Alignment {
            switch line.side {
            case .primary: return .leading
            case .secondary: return .trailing
            case .group: return .center
            }
        }

        private var scaleAnchor: UnitPoint {
            switch line.side {
            case .primary: return .leading
            case .secondary: return .trailing
            case .group: return .center
            }
        }

        private var textAlignment: TextAlignment {
            switch line.side {
            case .primary: return .leading
            case .secondary: return .trailing
            case .group: return .center
            }
        }

        private var labelColor: Color {
            switch state {
            case .active: return DromeTheme.accent
            case .past: return Color.white.opacity(0.55)
            case .upcoming: return Color.white.opacity(0.35)
            }
        }

        private var baseColor: Color {
            switch state {
            case .active: return .white
            // Past stays clearly brighter than upcoming so finished lines read as done.
            case .past: return Color.white.opacity(0.58)
            case .upcoming: return Color.white.opacity(0.24)
            }
        }
    }
}

/// Lets the sync pill grow with Dynamic Type and scroll sideways instead of
/// staying locked at accessibility1.
private struct LyricsSyncChromeScroller: ViewModifier {
    var enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            ScrollView(.horizontal, showsIndicators: false) {
                content
                    .fixedSize(horizontal: true, vertical: false)
            }
            .dromeIgnoreMiniPlayerScrollMargin()
        } else {
            content
        }
    }
}

/// How far through a word the singer is (0…1), attached to that word's
/// glyphs for `KaraokeSweepRenderer`.
private struct KaraokeSweepProgress: TextAttribute {
    var value: Double
}

/// Draws tagged words dim, then the sung part bright through a gradient
/// mask whose edge moves left to right, so each word fills as it's sung
/// and the soft edge carries on into the next. Untagged runs draw as-is.
private struct KaraokeSweepRenderer: TextRenderer {
    var unlitOpacity: Double
    /// Width of the soft edge, in points.
    var feather: CGFloat

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line {
                guard let progress = run[KaraokeSweepProgress.self]?.value else {
                    context.draw(run)
                    continue
                }
                if progress >= 1 {
                    context.draw(run)
                    continue
                }
                var dim = context
                dim.opacity = unlitOpacity
                dim.draw(run)
                guard progress > 0 else { continue }

                let bounds = run.typographicBounds.rect
                // Edge travels from just before the word to just past it, so
                // 0 shows nothing lit and 1 is fully lit with no fade left.
                let edge = bounds.minX - feather
                    + (bounds.width + 2 * feather) * CGFloat(progress)
                var lit = context
                lit.clipToLayer { mask in
                    mask.fill(
                        Path(bounds.insetBy(dx: -feather, dy: -feather)),
                        with: .linearGradient(
                            Gradient(colors: [.black, .clear]),
                            startPoint: CGPoint(x: edge - feather, y: bounds.midY),
                            endPoint: CGPoint(x: edge + feather, y: bounds.midY)))
                }
                lit.draw(run)
            }
        }
    }
}
