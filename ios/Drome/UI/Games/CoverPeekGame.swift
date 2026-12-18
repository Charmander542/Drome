#if os(iOS) || os(macOS)
import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

// MARK: - Model

/// Cover Peek: an album cover from the library hides under a grid of tiles.
/// Flip tiles to peek, then pick the album from four. Silent, so whatever's
/// playing keeps playing.
@MainActor
final class CoverPeekModel: ObservableObject {
    enum Phase: Equatable {
        case loading
        case unavailable(String)
        case playing
        /// The whole cover is showing; Next moves on.
        case revealed
        case finished
    }

    struct RoundResult: Identifiable, Equatable {
        var id: Int
        var album: PeekAlbum
        var points: Int
        /// Tiles open when it ended.
        var tiles: Int
        var solved: Bool
        var step: Int
    }

    let session: AppSession

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var rounds: [PeekRound] = []
    @Published private(set) var index = 0
    @Published private(set) var board: PeekBoard?
    @Published private(set) var results: [RoundResult] = []
    @Published private(set) var lastOutcome: PeekBoard.Outcome?
    /// Where the closing wave of flips starts (the last tile opened).
    @Published private(set) var revealOrigin = 0
    @Published private(set) var xpEarned = 0
    @Published private(set) var newBest = false

    /// Covers, loaded before the first round so tiles open instantly.
    private(set) var images: [String: UIImage] = [:]
    private var random = GameRandom(seed: UInt64.random(in: 1...UInt64.max))
    private var started = false
    private var didFinish = false
    /// The game closed: nothing new starts.
    private var left = false

    /// Extra albums loaded in case some covers don't load or are placeholders.
    static let spareCovers = 6
    static let coverSize = 800

    init(session: AppSession) {
        self.session = session
    }

    var current: PeekRound? {
        rounds.indices.contains(index) ? rounds[index] : nil
    }

    var total: Int { results.reduce(0) { $0 + $1.points } }

    func image(for album: PeekAlbum) -> UIImage? {
        images[album.id]
    }

    // MARK: Setup

    func load() async {
        guard !started else { return }
        started = true
        let client = session.client
        async let frequent = (try? await client.albumList(type: .frequent, size: 40, timeout: 10)) ?? []
        async let recent = (try? await client.albumList(type: .recent, size: 30, timeout: 10)) ?? []
        async let highest = (try? await client.albumList(type: .highest, size: 20, timeout: 10)) ?? []
        async let shuffled = (try? await client.albumList(type: .random, size: 80, timeout: 10)) ?? []
        let played = PeekDeck.usable(await (frequent + recent + highest).map(Self.album))
        let playedIDs = Set(played.map(\.id))
        let others = PeekDeck.usable(await shuffled.map(Self.album)).filter { !playedIDs.contains($0.id) }
        guard !left else { return }
        let pool = PeekDeck.usable(played + others)
        guard pool.count >= 4 else {
            phase = .unavailable(pool.isEmpty
                ? "Couldn’t get albums from your library. Check your connection and try again."
                : "Cover Peek needs a few more albums with covers in your library.")
            return
        }
        let candidates = PeekDeck.answers(played: played, others: others,
                                          count: PeekScoring.roundCount + Self.spareCovers, random: &random)
        let covers = await loadCovers(candidates)
        guard !left else { return }
        var built: [PeekRound] = []
        for album in candidates where covers[album.id] != nil && built.count < PeekScoring.roundCount {
            let wrong = PeekDeck.distractors(for: album, from: pool, random: &random)
            guard wrong.count == 3 else { continue }
            built.append(PeekRound(id: built.count, album: album, choices: random.shuffled([album] + wrong)))
        }
        guard built.count >= 3 else {
            phase = .unavailable("Couldn’t load enough album covers. Check your connection and try again.")
            return
        }
        images = covers
        rounds = built
        startRound()
    }

    private static func album(_ album: Album) -> PeekAlbum {
        PeekAlbum(id: album.id, title: album.name, artist: album.artist ?? "", coverArt: album.coverArt,
                  year: album.year, genre: album.genre, songCount: album.songCount)
    }

    /// Loads covers side by side and drops the ones not worth a round
    /// (blank, or the server's placeholder picture).
    private func loadCovers(_ albums: [PeekAlbum]) async -> [String: UIImage] {
        var requests: [(album: PeekAlbum, url: URL)] = []
        for album in albums {
            if let url = session.artworkURL(id: album.coverArt, size: Self.coverSize) {
                requests.append((album, url))
            }
        }
        var loaded: [String: UIImage] = [:]
        await withTaskGroup(of: (String, UIImage?).self) { group in
            for request in requests {
                group.addTask { (request.album.id, await Self.loadImage(request.url)) }
            }
            for await (id, image) in group {
                if let image { loaded[id] = image }
            }
        }
        var thumbs: [(id: String, artist: String, gray: [UInt8])] = []
        for album in albums {
            guard let image = loaded[album.id] else { continue }
            guard let gray = PeekCovers.gray8(image) else {
                loaded[album.id] = nil
                continue
            }
            thumbs.append((album.id, album.artist, gray))
        }
        let known = Self.knownPlaceholders
        let found = PeekDeck.placeholders(thumbs, known: known)
        if !found.signatures.isEmpty { Self.knownPlaceholders = known.union(found.signatures) }
        for id in found.ids { loaded[id] = nil }
        return loaded
    }

    /// A cover, or nil when it hasn't come within 12 seconds.
    nonisolated private static func loadImage(_ url: URL) async -> UIImage? {
        await withTaskGroup(of: UIImage?.self) { group in
            group.addTask { await ImageLoader.shared.image(for: url) }
            group.addTask {
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static let placeholderKey = "arcade.coverPeek.placeholders"

    /// Placeholder pictures seen before, so one shows up alone gets caught too.
    private static var knownPlaceholders: Set<UInt64> {
        get {
            Set((UserDefaults.standard.stringArray(forKey: placeholderKey) ?? []).compactMap { UInt64($0) })
        }
        set {
            UserDefaults.standard.set(newValue.prefix(24).map { String($0) }, forKey: placeholderKey)
        }
    }

    // MARK: Play

    private func startRound() {
        guard let round = current else { return }
        board = PeekBoard(round: round)
        lastOutcome = nil
        phase = .playing
    }

    func flip(_ tile: Int) {
        guard phase == .playing, var board, board.flip(tile) else { return }
        self.board = board
        lastOutcome = nil
        ArcadeStyle.tap()
    }

    func guess(_ album: PeekAlbum) {
        guard phase == .playing, var board, let outcome = board.guess(album.id, random: &random) else { return }
        self.board = board
        lastOutcome = outcome
        switch outcome {
        case .right(let points):
            ArcadeStyle.haptic(.success)
            end(points: points)
        case .wrong:
            ArcadeStyle.haptic(.error)
        case .missed:
            ArcadeStyle.haptic(.warning)
            end(points: nil)
        }
    }

    func giveUp() {
        guard phase == .playing, var board else { return }
        board.giveUp()
        self.board = board
        lastOutcome = .missed
        ArcadeStyle.haptic(.warning)
        end(points: nil)
    }

    private func end(points: Int?) {
        guard let round = current, let board else { return }
        revealOrigin = board.opened.last ?? 0
        results.append(RoundResult(id: round.id, album: round.album, points: points ?? 0,
                                   tiles: board.opened.count, solved: points != nil,
                                   step: PeekScoring.step(points: points)))
        phase = .revealed
    }

    func next() {
        guard phase == .revealed else { return }
        if index + 1 < rounds.count {
            index += 1
            startRound()
        } else {
            finish()
        }
    }

    private func finish() {
        guard !didFinish else { return }
        didFinish = true
        let result = ArcadeStore.shared.recordCoverPeek(total: total)
        xpEarned = result.xp
        newBest = result.newBest
        phase = .finished
    }

    func leave() {
        left = true
    }
}

/// Tiny grey thumbnails of covers, for spotting blank and placeholder art.
enum PeekCovers {
    static func gray8(_ image: UIImage) -> [UInt8]? {
        guard let cgImage = image.cgImage else { return nil }
        var pixels = [UInt8](repeating: 0, count: 64)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 8,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .medium
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            return true
        }
        return drawn ? pixels : nil
    }
}

// MARK: - View

struct CoverPeekGameView: View {
    @StateObject private var model: CoverPeekModel
    var onPlayAgain: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dromeAccent) private var accent

    init(session: AppSession, onPlayAgain: (() -> Void)? = nil) {
        _model = StateObject(wrappedValue: CoverPeekModel(session: session))
        self.onPlayAgain = onPlayAgain
    }

    var body: some View {
        ZStack {
            ArcadeBackdrop(accent: accent)
            switch model.phase {
            case .loading:
                ArcadeLoading(title: "the covers", accent: accent) { close() }
            case .unavailable(let message):
                ArcadeUnavailable(message: message, accent: accent) { close() }
            case .finished:
                CoverPeekResultsView(model: model, accent: accent, onClose: close,
                                     onPlayAgain: onPlayAgain.map { again -> () -> Void in { model.leave(); again() } })
            case .playing, .revealed:
                playScreen
            }
        }
        .preferredColorScheme(.dark)
        .task { await model.load() }
        .onDisappear { model.leave() }
    }

    private func close() {
        model.leave()
        dismiss()
    }

    // MARK: Play screen

    private var playScreen: some View {
        GeometryReader { geo in
            // Room for the bars, the status line, four choices (two-line
            // titles included) and the Next button.
            let side = max(180, min(geo.size.width - DromeTheme.Space.screen * 2, geo.size.height - 360))
            VStack(spacing: 0) {
                topBar
                roundDots
                    .padding(.top, 10)
                Spacer(minLength: 10)
                if let round = model.current, let board = model.board {
                    PeekBoardView(image: model.image(for: round.album), board: board, side: side, tint: accent,
                                  playing: model.phase == .playing, revealAll: model.phase == .revealed,
                                  origin: model.revealOrigin) { tile in
                        model.flip(tile)
                    }
                    .id(round.id)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    status(round, board)
                        .frame(width: side)
                        .padding(.top, 12)
                }
                Spacer(minLength: 10)
                answerArea
                    .padding(.horizontal, DromeTheme.Space.screen)
                    .padding(.bottom, 12)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color.white.opacity(0.1)))
            }
            .accessibilityLabel("Quit game")
            VStack(alignment: .leading, spacing: 1) {
                Text("COVER PEEK")
                    .font(ArcadeStyle.label(11))
                    .foregroundStyle(accent)
                Text("Round \(model.index + 1) of \(model.rounds.count)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
            }
            Spacer()
            ArcadeScore(value: model.total, size: 30)
                .foregroundStyle(.white)
                .accessibilityLabel("Score \(model.total)")
        }
        .padding(.horizontal, DromeTheme.Space.screen)
        .padding(.top, 8)
    }

    private var roundDots: some View {
        HStack(spacing: 6) {
            ForEach(model.rounds.indices, id: \.self) { index in
                let done = index < model.results.count
                Capsule()
                    .fill(done ? StepGlyph.color(model.results[index].step)
                          : Color.white.opacity(index == model.index ? 0.9 : 0.15))
                    .frame(width: index == model.index ? 22 : 10, height: 6)
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: model.index)
        .accessibilityElement()
        .accessibilityLabel("Round \(model.index + 1) of \(model.rounds.count)")
    }

    /// Under the board: what it's worth now, or how the round went.
    @ViewBuilder
    private func status(_ round: PeekRound, _ board: PeekBoard) -> some View {
        if model.phase == .revealed {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if case .right(let points) = board.ending {
                    Text("+\(points.formatted())")
                        .font(ArcadeStyle.numerals(30))
                        .foregroundStyle(ArcadeStyle.right)
                    Text("with \(board.opened.count) of \(PeekScoring.tileCount) tiles")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.8))
                } else {
                    Text("Missed it")
                        .font(ArcadeStyle.display(22))
                        .foregroundStyle(ArcadeStyle.wrong)
                    Text([round.album.artist, round.album.year.map(String.init)].compactMap { $0 }
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("WORTH")
                    .font(ArcadeStyle.label(11))
                    .foregroundStyle(DromeTheme.muted)
                CountingScore(value: Double(board.worth))
                    .font(ArcadeStyle.numerals(26))
                    .foregroundStyle(.white)
                    .animation(.easeOut(duration: 0.35), value: board.worth)
                Spacer(minLength: 8)
                hint(board)
            }
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private func hint(_ board: PeekBoard) -> some View {
        if case .wrong = model.lastOutcome {
            Text("Not that one · −\(PeekScoring.wrongCost)")
                .font(.footnote.weight(.bold))
                .foregroundStyle(ArcadeStyle.wrong)
                .transition(.opacity)
        } else if board.opened.isEmpty {
            Label("Tap a tile to peek", systemImage: "hand.tap.fill")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
        } else {
            Text("\(board.opened.count)/\(PeekScoring.tileCount) open · next −\(PeekScoring.tileCost)")
                .font(.footnote.weight(.semibold).monospacedDigit())
                .foregroundStyle(DromeTheme.muted)
        }
    }

    // MARK: Answers

    @ViewBuilder
    private var answerArea: some View {
        if let round = model.current, let board = model.board {
            VStack(spacing: 10) {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                          spacing: 10) {
                    ForEach(round.choices) { album in
                        GameChoiceButton(title: album.title, subtitle: album.artist,
                                         mark: mark(for: album, round: round, board: board),
                                         tint: accent, compact: true) {
                            model.guess(album)
                        }
                    }
                }
                if model.phase == .revealed {
                    ArcadeButton(title: model.index + 1 < model.rounds.count ? "Next" : "See results",
                                 symbol: "arrow.right", tint: accent) {
                        withAnimation(.easeInOut(duration: 0.25)) { model.next() }
                    }
                } else {
                    Button("Give up") { model.giveUp() }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DromeTheme.muted)
                        .frame(height: 30)
                        .disabled(board.opened.isEmpty)
                        .opacity(board.opened.isEmpty ? 0.4 : 1)
                }
            }
        }
    }

    private func mark(for album: PeekAlbum, round: PeekRound, board: PeekBoard) -> GameChoiceButton.Mark {
        if board.wrong.contains(album.id) { return .wrong }
        if model.phase == .revealed { return album.id == round.album.id ? .right : .dimmed }
        // Nothing to go on yet: peek first.
        return board.canGuess ? .none : .dimmed
    }
}

// MARK: - Board

/// The cover under a grid of tiles. Closed tiles flip over to show their
/// piece; at the end the rest flip in a wave from the last one opened.
private struct PeekBoardView: View {
    let image: UIImage?
    let board: PeekBoard
    let side: CGFloat
    let tint: Color
    let playing: Bool
    let revealAll: Bool
    let origin: Int
    let onFlip: (Int) -> Void

    var body: some View {
        let count = PeekScoring.side
        let tile = side / CGFloat(count)
        ZStack(alignment: .topLeading) {
            ForEach(0..<PeekScoring.tileCount, id: \.self) { index in
                let row = index / count
                let col = index % count
                let open = revealAll || board.opened.contains(index)
                Button {
                    onFlip(index)
                } label: {
                    PeekTileFace(progress: open ? 1 : 0, image: image, row: row, col: col,
                                 boardSide: side, tint: tint)
                }
                .buttonStyle(PeekTilePress())
                .disabled(!playing || open)
                .animation(.spring(response: 0.5, dampingFraction: 0.78).delay(waveDelay(index, open: open)), value: open)
                .offset(x: CGFloat(col) * tile, y: CGFloat(row) * tile)
                .accessibilityLabel("Tile \(index + 1) of \(PeekScoring.tileCount)")
                .accessibilityValue(open ? "Open" : "Closed")
                .accessibilityHint(open ? "" : "Flips it to show that part of the cover")
            }
        }
        .frame(width: side, height: side, alignment: .topLeading)
        .background(Color.black.opacity(0.45))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
        .shadow(color: .black.opacity(0.4), radius: 18, y: 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Album cover, \(board.opened.count) of \(PeekScoring.tileCount) tiles open")
    }

    /// The closing wave spreads out from the last tile opened.
    private func waveDelay(_ index: Int, open: Bool) -> Double {
        guard revealAll, open, !board.opened.contains(index) else { return 0 }
        let count = PeekScoring.side
        let distance = abs(index / count - origin / count) + abs(index % count - origin % count)
        return Double(distance) * 0.05
    }
}

private struct PeekTilePress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// One tile, flipping from its back (closed) to its slice of the cover. The
/// angle comes in frame by frame, so the face swaps exactly halfway.
private struct PeekTileFace: View, Animatable {
    var progress: Double
    let image: UIImage?
    let row: Int
    let col: Int
    let boardSide: CGFloat
    let tint: Color

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let tile = boardSide / CGFloat(PeekScoring.side)
        let angle = progress * 180
        let front = angle >= 90
        ZStack {
            back
                .opacity(front ? 0 : 1)
            piece(tile)
                .opacity(front ? 1 : 0)
        }
        .frame(width: tile, height: tile)
        .rotation3DEffect(.degrees(front ? angle - 180 : angle), axis: (x: 0, y: 1, z: 0), perspective: 0.5)
        .contentShape(Rectangle())
    }

    private var back: some View {
        let bright = (row + col).isMultiple(of: 2)
        return RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(LinearGradient(colors: [tint.opacity(bright ? 0.62 : 0.5), tint.opacity(bright ? 0.3 : 0.22)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
            .overlay(Circle().fill(Color.white.opacity(0.25)).frame(width: 5, height: 5))
            .padding(1.5)
    }

    @ViewBuilder
    private func piece(_ tile: CGFloat) -> some View {
        if let image {
            Image(uiImage: image)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
                .frame(width: boardSide, height: boardSide)
                .clipped()
                .offset(x: -CGFloat(col) * tile, y: -CGFloat(row) * tile)
                .frame(width: tile, height: tile, alignment: .topLeading)
                .clipped()
        } else {
            Color.black
        }
    }
}

/// A grid of tiles with a few open: the Cover Peek mark for its tile.
struct CoverPeekArt: View {
    var tint: Color
    var height: CGFloat = 58

    private static let open: Set<Int> = [1, 4, 5]

    var body: some View {
        let gap = height * 0.06
        let cell = (height - gap * 2) / 3
        VStack(spacing: gap) {
            ForEach(0..<3, id: \.self) { row in
                HStack(spacing: gap) {
                    ForEach(0..<3, id: \.self) { col in
                        let index = row * 3 + col
                        RoundedRectangle(cornerRadius: cell * 0.22, style: .continuous)
                            .fill(Self.open.contains(index)
                                  ? AnyShapeStyle(LinearGradient(colors: [.white.opacity(0.95), tint],
                                                                 startPoint: .topLeading, endPoint: .bottomTrailing))
                                  : AnyShapeStyle(tint.opacity(0.32)))
                            .frame(width: cell, height: cell)
                    }
                }
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

// MARK: - Results

struct CoverPeekResultsView: View {
    @ObservedObject var model: CoverPeekModel
    var accent: Color
    var onClose: () -> Void
    var onPlayAgain: (() -> Void)?

    @ObservedObject private var store = ArcadeStore.shared

    var body: some View {
        ViewThatFits(in: .vertical) {
            content(fill: true)
            ScrollView {
                content(fill: false)
            }
            .scrollIndicators(.hidden)
        }
    }

    private func content(fill: Bool) -> some View {
        VStack(spacing: 0) {
            topBar
            if fill { Spacer(minLength: 8) }
            header
                .padding(.top, fill ? 0 : 12)
            covers
                .padding(.top, 20)
            if fill { Spacer(minLength: 16) }
            actions
                .padding(.top, fill ? 0 : 20)
        }
        .padding(.horizontal, DromeTheme.Space.screen)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private var topBar: some View {
        HStack {
            Text("COVER PEEK")
                .font(ArcadeStyle.label(12))
                .foregroundStyle(accent)
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color.white.opacity(0.1)))
            }
            .accessibilityLabel("Done")
        }
    }

    private var header: some View {
        VStack(spacing: 6) {
            if model.newBest {
                Text("NEW BEST")
                    .font(ArcadeStyle.label(12))
                    .foregroundStyle(.black.opacity(0.85))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(ArcadeStyle.gold))
            }
            ArcadeScore(value: model.total, size: 72)
                .foregroundStyle(.white)
                .accessibilityLabel("\(model.total) points")
            Text("POINTS")
                .font(ArcadeStyle.label(13))
                .foregroundStyle(accent)
                .accessibilityHidden(true)
            Text(PeekScoring.headline(total: model.total, rounds: model.results.count))
                .font(.headline)
                .foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)
            VStack(spacing: 6) {
                HStack(spacing: 10) {
                    Text("+\(model.xpEarned) XP")
                        .foregroundStyle(ArcadeStyle.gold)
                    Text("Level \(store.level)")
                        .foregroundStyle(.white.opacity(0.85))
                    if let best = store.stats.coverPeekBest, !model.newBest {
                        Label("Best \(best.formatted())", systemImage: "trophy.fill")
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                .font(.subheadline.weight(.semibold))
                ProgressView(value: store.levelProgress)
                    .tint(accent)
                    .frame(maxWidth: 200)
            }
            .padding(.top, 6)
            .accessibilityElement(children: .combine)
        }
        .frame(maxWidth: .infinity)
    }

    /// Every cover in full, with the tiles it took and the points.
    private var covers: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 12) {
            ForEach(model.results) { result in
                VStack(spacing: 5) {
                    Color.clear
                        .aspectRatio(1, contentMode: .fit)
                        .overlay {
                            if let image = model.image(for: result.album) {
                                Image(uiImage: image)
                                    .resizable()
                                    .scaledToFill()
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous))
                        .saturation(result.solved ? 1 : 0.25)
                        .opacity(result.solved ? 1 : 0.6)
                        .overlay(alignment: .bottomLeading) {
                            Text(result.solved ? "\(result.tiles) tile\(result.tiles == 1 ? "" : "s")" : "Missed")
                                .font(.caption2.weight(.heavy))
                                .foregroundStyle(result.solved ? .black.opacity(0.85) : .white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(result.solved ? StepGlyph.color(result.step) : Color.black.opacity(0.6)))
                                .padding(5)
                        }
                    Text(result.album.title)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(result.solved ? 0.9 : 0.55))
                        .lineLimit(1)
                    Text(result.solved ? "+\(result.points.formatted())" : "—")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(result.solved ? ArcadeStyle.right : DromeTheme.muted)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(result.solved
                                    ? "\(result.album.title) by \(result.album.artist): \(result.points) points with \(result.tiles) tiles"
                                    : "\(result.album.title) by \(result.album.artist): missed")
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            if let onPlayAgain {
                ArcadeButton(title: "Play again", symbol: "arrow.clockwise", tint: accent, action: onPlayAgain)
            }
            ArcadeButton(title: "Share", symbol: "square.and.arrow.up", tint: accent, filled: false) {
                GameShare.present(text: PeekScoring.shareText(total: model.total, steps: model.results.map(\.step)),
                                  url: nil)
            }
        }
    }
}
#endif
