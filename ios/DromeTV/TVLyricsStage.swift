import SwiftUI

/// Aura-style lyrics beside the cover: one sharp line in focus, its
/// neighbors dimmed and blurred above and below. The sung line fills word
/// by word like the phone's karaoke, and instrumental breaks show three
/// dots that light across the gap.
struct TVLyricsStage: View {
    let song: Song

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var player: PlayerEngine

    @State private var document: LyricsDocument?
    @State private var rows: [TVLyricRow] = []
    /// Row each lyric line maps to (blank lines map to the row before them).
    @State private var rowForLine: [Int] = []
    @State private var focusRow = 0
    @State private var placed = false
    @State private var routeLagMs = LyricsPreferences.routeLagMs

    /// Where the focused line sits, as a fraction of the stage height.
    private static let focusAnchor = UnitPoint(x: 0, y: 0.42)
    private static let moveAnimation = Animation.spring(response: 0.62, dampingFraction: 0.9)

    var body: some View {
        ZStack {
            if let document, !rows.isEmpty {
                lyrics(document)
                // Cheap 10 Hz ticker that only moves the focus; the sung line
                // runs its own 60 Hz clock for the word sweep.
                TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                    Color.clear
                        .onChange(of: focus(in: document)) { _, new in
                            focusRow = new
                        }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .task(id: song.id) {
            document = nil
            rows = []
            placed = false
            routeLagMs = LyricsPreferences.routeLagMs
            guard let doc = await session.lyricsService.lyrics(for: song) else { return }
            let layout = Self.layout(doc)
            rowForLine = layout.map
            rows = layout.rows
            document = doc
            focusRow = focus(in: doc)
        }
    }

    // MARK: Stage

    private func lyrics(_ document: LyricsDocument) -> some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 34) {
                        Color.clear.frame(height: geo.size.height * 0.5)
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                            rowView(row, distance: index - focusRow, document: document)
                                .id(row.id)
                        }
                        Color.clear.frame(height: geo.size.height * 0.7)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollDisabled(true)
                .mask(edgeFade)
                .onChange(of: focusRow, initial: true) { _, new in
                    guard rows.indices.contains(new) else { return }
                    let id = rows[new].id
                    if placed {
                        withAnimation(Self.moveAnimation) {
                            proxy.scrollTo(id, anchor: Self.focusAnchor)
                        }
                    } else {
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            proxy.scrollTo(id, anchor: Self.focusAnchor)
                        }
                        placed = true
                    }
                }
            }
        }
    }

    private var edgeFade: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .white], startPoint: .top, endPoint: .bottom)
                .frame(height: 170)
            Color.white
            LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: 230)
        }
    }

    @ViewBuilder
    private func rowView(_ row: TVLyricRow, distance: Int, document: LyricsDocument) -> some View {
        let d = abs(distance)
        Group {
            switch row {
            case .line(let index):
                TVLyricLine(
                    line: document.lines[index],
                    focused: d == 0,
                    sweep: document.synced,
                    lineCapMs: nextStartMs(after: index, in: document),
                    routeLagMs: routeLagMs)
            case .gap(let gap):
                TVBreakDots(gap: gap, focused: d == 0, routeLagMs: routeLagMs)
            }
        }
        .scaleEffect(d == 0 ? 1 : 0.93, anchor: row.anchor(document))
        .blur(radius: Self.blur(d))
        .opacity(Self.opacity(distance))
        .animation(.easeInOut(duration: 0.5), value: distance)
    }

    /// Past lines fade a touch faster than upcoming ones, so you can read
    /// ahead without the stage feeling busy.
    private static func opacity(_ distance: Int) -> Double {
        switch distance {
        case 0: return 1
        case -1: return 0.26
        case 1: return 0.32
        case -2: return 0.13
        case 2: return 0.17
        case -3, 3: return 0.06
        default: return 0
        }
    }

    private static func blur(_ distance: Int) -> CGFloat {
        switch distance {
        case 0: return 0
        case 1: return 3.5
        case 2: return 7
        case 3, 4: return 11
        default: return 0 // invisible — skip the blur pass
        }
    }

    // MARK: Timing

    private func focus(in document: LyricsDocument) -> Int {
        guard !rows.isEmpty, !rowForLine.isEmpty else { return 0 }
        if document.synced {
            let atMs = LyricsClock.syncMilliseconds(
                presentationSeconds: player.karaokeElapsed(),
                userOffsetMs: 0,
                routeLagMs: routeLagMs)
            if let gapRow = rows.firstIndex(where: { $0.contains(atMs: atMs) }) {
                return gapRow
            }
            let line = LRCParser.currentLineIndex(lines: document.lines, atMs: atMs)
            return rowForLine[min(max(line, 0), rowForLine.count - 1)]
        }
        // Unsynced: drift through the lines with the song.
        let durationMs = Int(max(player.duration, TimeInterval(song.duration ?? 0)) * 1000)
        guard durationMs > 0, document.lines.count > 1 else { return 0 }
        let fraction = min(max(player.karaokeElapsed() * 1000 / Double(durationMs), 0), 0.999)
        let line = Int(fraction * Double(document.lines.count))
        return rowForLine[min(line, rowForLine.count - 1)]
    }

    private func nextStartMs(after index: Int, in document: LyricsDocument) -> Int? {
        guard index + 1 < document.lines.count else { return nil }
        return document.lines[(index + 1)...].first(where: { $0.startMs != nil })?.startMs
    }

    /// Rows to draw: sung lines plus a dots row for each long instrumental
    /// break. Blank stamped lines are break markers, so they don't get a row.
    private static func layout(_ document: LyricsDocument) -> (rows: [TVLyricRow], map: [Int]) {
        let breaks = document.synced ? LRCParser.breaks(lines: document.lines) : []
        var rows: [TVLyricRow] = breaks.filter { $0.afterIndex == -1 }.map { .gap($0) }
        var map = Array(repeating: 0, count: document.lines.count)
        for (index, line) in document.lines.enumerated() {
            if !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                rows.append(.line(index))
            }
            map[index] = max(rows.count - 1, 0)
            rows.append(contentsOf: breaks.filter { $0.afterIndex == index }.map { .gap($0) })
        }
        return (rows, map)
    }
}

// MARK: - Rows

private enum TVLyricRow: Identifiable, Equatable {
    case line(Int)
    case gap(LRCParser.Break)

    var id: String {
        switch self {
        case .line(let index): return "line-\(index)"
        case .gap(let gap): return "gap-\(gap.afterIndex)"
        }
    }

    func contains(atMs: Int) -> Bool {
        guard case .gap(let gap) = self else { return false }
        return atMs >= gap.startMs && atMs < gap.endMs
    }

    func anchor(_ document: LyricsDocument) -> UnitPoint {
        guard case .line(let index) = self else { return .leading }
        switch document.lines[index].side {
        case .primary: return .leading
        case .secondary: return .trailing
        case .group: return .center
        }
    }
}

// MARK: - Line

private struct TVLyricLine: View {
    let line: LRCParser.Line
    let focused: Bool
    /// Fill words as they're sung (synced lyrics with word or line stamps).
    let sweep: Bool
    /// The next line's start — the last word never fills past it.
    let lineCapMs: Int?
    let routeLagMs: Int

    @EnvironmentObject private var player: PlayerEngine

    private static let size: CGFloat = 60
    private static let markerSize: CGFloat = 32

    var body: some View {
        VStack(alignment: stackAlignment, spacing: 10) {
            if let label = line.singerLabel {
                Text(label.uppercased())
                    .font(.system(size: 22, weight: .heavy))
                    .tracking(2)
                    .foregroundStyle(focused ? TVTheme.accent : Color.white.opacity(0.7))
            }
            words
                .lineSpacing(6)
                .multilineTextAlignment(textAlignment)
        }
        .frame(maxWidth: .infinity, alignment: frameAlignment)
        .padding(.leading, line.side == .secondary ? 110 : 0)
        .padding(.trailing, line.side == .primary ? 40 : 0)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var words: some View {
        if focused, sweep, !line.words.isEmpty {
            TimelineView(
                .animation(
                    minimumInterval: 1.0 / 60.0,
                    paused: !player.isPlaying && !player.isSeekInFlight)
            ) { _ in
                let atMs = LyricsClock.syncMilliseconds(
                    presentationSeconds: player.karaokeElapsed(),
                    userOffsetMs: 0,
                    routeLagMs: routeLagMs)
                sweepRun(atMs: atMs)
                    .textRenderer(KaraokeSweepRenderer(
                        unlitOpacity: LyricsClock.unsungOpacity,
                        feather: Self.size * 0.55))
                    .transaction { $0.animation = nil }
            }
        } else {
            // Same glyphs as the sweep so focus handoff doesn't reflow.
            staticRun
        }
    }

    private var staticRun: Text {
        if line.words.isEmpty {
            return Text(line.text)
                .font(.system(size: Self.size, weight: .bold))
                .foregroundColor(.white)
        }
        return line.words.enumerated().reduce(Text("")) { partial, item in
            let (index, word) = item
            let gap = Text(index == 0 ? "" : " ").font(.system(size: Self.size, weight: .bold))
            let piece = Text(word.text)
                .font(.system(size: word.marker ? Self.markerSize : Self.size, weight: .bold))
                .foregroundColor(.white)
            return partial + gap + piece
        }
    }

    /// Every word drawn white and tagged with how far through it the singer
    /// is; `KaraokeSweepRenderer` dims the unsung part with a soft edge.
    private func sweepRun(atMs: Int) -> Text {
        let words = line.words
        return words.enumerated().reduce(Text("")) { partial, item in
            let (index, word) = item
            let gap = Text(index == 0 ? "" : " ").font(.system(size: Self.size, weight: .bold))
            var piece = Text(word.text)
                .font(.system(size: word.marker ? Self.markerSize : Self.size, weight: .bold))
            if word.marker {
                let opacity = LyricsClock.wordOpacity(elapsedMs: word.elapsed(atMs: atMs))
                piece = piece.foregroundColor(Color.white.opacity(opacity))
            } else {
                let progress = LyricsClock.wordSweep(
                    elapsedMs: word.elapsed(atMs: atMs),
                    durationMs: LyricsClock.sweepDurationMs(
                        words: words, index: index, lineCapMs: lineCapMs))
                piece = piece
                    .foregroundColor(.white)
                    .customAttribute(KaraokeSweepProgress(value: progress))
            }
            return partial + gap + piece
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

    private var textAlignment: TextAlignment {
        switch line.side {
        case .primary: return .leading
        case .secondary: return .trailing
        case .group: return .center
        }
    }
}

// MARK: - Break

/// Three dots that light one by one across an instrumental break, breathe
/// while it lasts, and shrink away just before the singing comes back.
private struct TVBreakDots: View {
    let gap: LRCParser.Break
    let focused: Bool
    let routeLagMs: Int

    @EnvironmentObject private var player: PlayerEngine
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let outroMs = 500.0

    var body: some View {
        Group {
            if focused {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !player.isPlaying)) { context in
                    dots(
                        atMs: LyricsClock.syncMilliseconds(
                            presentationSeconds: player.karaokeElapsed(),
                            userOffsetMs: 0,
                            routeLagMs: routeLagMs),
                        date: context.date)
                }
            } else {
                dots(atMs: nil, date: .distantPast)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 60)
        .accessibilityHidden(true)
    }

    private func dots(atMs: Int?, date: Date) -> some View {
        let length = Double(max(gap.endMs - gap.startMs, 1))
        let inBreak = atMs.map { $0 >= gap.startMs && $0 < gap.endMs } ?? false
        let progress = atMs.map { min(max(Double($0 - gap.startMs) / length, 0), 1) } ?? 0
        let remaining = atMs.map { Double(gap.endMs - $0) } ?? 0
        let outro = inBreak ? min(max(remaining / Self.outroMs, 0), 1) : 1
        let phase = date.timeIntervalSinceReferenceDate
        let breathe = inBreak && !reduceMotion ? 1 + 0.12 * sin(phase * 2 * .pi / 2.4) : 1
        return HStack(spacing: 16) {
            ForEach(0..<3, id: \.self) { i in
                let lit = inBreak ? min(max(progress * 3 - Double(i), 0), 1) : 0
                Circle()
                    .fill(Color.white.opacity(0.25 + 0.75 * lit))
                    .frame(width: 20, height: 20)
            }
        }
        .scaleEffect(breathe * (0.6 + 0.4 * outro), anchor: .leading)
        .opacity(inBreak ? outro : 1)
        .padding(.leading, 4)
    }
}
