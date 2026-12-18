#if os(iOS) || os(macOS)
import SwiftUI

/// What the five songs are.
enum BlindRankTheme: Hashable {
    /// Same five for everyone on the server today.
    case daily(number: Int)
    /// One of the listener's most played artists.
    case topArtist
    case source(GameSource)

    var title: String {
        switch self {
        case .daily(let number): return "Daily Five · \(GameRandom.dailyLabel(number: number))"
        case .topArtist: return "Your Top Artist"
        case .source(let source): return source.title
        }
    }

    var subtitle: String {
        switch self {
        case .daily: return "Same five for everyone today"
        case .topArtist: return "Five songs by someone you play a lot"
        case .source(let source): return source.subtitle
        }
    }

    var symbol: String {
        switch self {
        case .daily: return "calendar"
        case .topArtist: return "person.crop.circle.badge.checkmark"
        case .source(let source): return source.symbol
        }
    }
}

enum BlindRankMode: Equatable {
    case theme(BlindRankTheme)
    case challenge(ArcadeStore.ReceivedChallenge)
}

// MARK: - Model

@MainActor
final class BlindRankModel: ObservableObject {
    enum Phase: Equatable {
        case loading
        case unavailable(String)
        case intro
        /// A song is playing and waiting for a slot.
        case listening
        /// Just placed; undo is still allowed until the next song.
        case placed
        case finished
    }

    let mode: BlindRankMode
    let session: AppSession
    let clips: GameClipPlayer
    private let stopOtherAudio: () -> Void

    @Published private(set) var game = BlindRank(tracks: [])
    @Published private(set) var phase: Phase = .loading
    /// The theme as it resolved ("Phoebe Bridgers", not "Your Top Artist").
    @Published private(set) var heading = ""
    @Published private(set) var lastSlot: Int?
    @Published private(set) var xpEarned = 0
    private var beforePlacing: BlindRank?
    private var didFinish = false

    static let clipLength: Double = 15
    static let longerLength: Double = 45

    init(mode: BlindRankMode, session: AppSession, stopOtherAudio: @escaping () -> Void) {
        self.mode = mode
        self.session = session
        self.stopOtherAudio = stopOtherAudio
        let client = session.client
        clips = GameClipPlayer(streamURL: { client.streamURL(songId: $0) })
        switch mode {
        case .theme(let theme): heading = theme.title
        case .challenge(let item): heading = item.challenge.label ?? "Blind Rank"
        }
    }

    var challengeItem: ArcadeStore.ReceivedChallenge? {
        if case .challenge(let item) = mode { return item }
        return nil
    }

    var theme: BlindRankTheme? {
        if case .theme(let theme) = mode { return theme }
        return nil
    }

    /// Theirs, when this is a friend's challenge.
    var theirRanking: [String]? {
        challengeItem?.challenge.ranking
    }

    var placedCount: Int { game.slots.compactMap { $0 }.count }

    // MARK: Setup

    func load() async {
        guard phase == .loading else { return }
        stopOtherAudio()
        var tracks: [GameTrack] = []
        switch mode {
        case .challenge(let item):
            tracks = await GameLibrary.resolve(item.challenge.rounds, session: session)
            if tracks.count != BlindRank.size {
                phase = .unavailable("These songs aren’t on your server, so this ranking can’t play here.")
                return
            }
        case .theme(let theme):
            tracks = await deal(theme)
        }
        guard tracks.count == BlindRank.size else {
            phase = .unavailable("Couldn’t find five songs for this one. Try another theme.")
            return
        }
        game = BlindRank(tracks: tracks)
        clips.prepare(Array(tracks.prefix(2)))
        phase = .intro
    }

    private func deal(_ theme: BlindRankTheme) async -> [GameTrack] {
        var seed = UInt64.random(in: 1...UInt64.max)
        var pool: [GameTrack] = []
        var mix: GameDeck.Mix = .myMix
        var perArtist = 1
        switch theme {
        case .daily:
            seed = GameRandom.dailySeed(serverKey: session.account.serverKey, date: Date()) ^ GameRandom.seed("five")
            pool = await GameLibrary.dailyCandidates(session: session, seed: seed)
            mix = .anything
        case .topArtist:
            let favorites = await GameLibrary.favoriteArtists(session: session, limit: 6)
            var random = GameRandom(seed: seed)
            // A different favorite most times, weighted to the top.
            let order = favorites.indices
                .map { ($0, Double($0) + random.unit() * 2.5) }
                .sorted { $0.1 < $1.1 }
                .map(\.0)
            for index in order {
                let artist = favorites[index]
                let songs = await GameLibrary.candidates(for: .artist(id: artist.id, name: artist.name), session: session)
                if GameDeck.eligible(songs).count >= BlindRank.size {
                    pool = songs
                    heading = artist.name
                    break
                }
            }
            perArtist = BlindRank.size
        case .source(let source):
            pool = await GameLibrary.candidates(for: source, session: session)
            mix = source.mix
            switch source {
            case .artist, .album: perArtist = BlindRank.size
            default:
                if Set(pool.map { GameDeck.artistKey($0.artist) }).count < BlindRank.size {
                    perArtist = BlindRank.size
                }
            }
        }
        var random = GameRandom(seed: seed ^ 0x5EED_F1FE)
        return GameDeck.pick(pool, count: BlindRank.size, seed: seed, mix: mix, perArtist: perArtist)
            .map { track in
                var track = track
                track.clipStart = GameDeck.clipStart(duration: track.duration, fromTop: false, random: &random)
                return track
            }
    }

    // MARK: Playing

    func start() {
        guard phase == .intro else { return }
        phase = .listening
        playCurrent()
    }

    func playCurrent(longer: Bool = false) {
        guard let track = game.current else { return }
        clips.play(track, length: longer ? Self.longerLength : Self.clipLength)
    }

    func place(_ slot: Int) {
        guard phase == .listening, game.isOpen(slot) else { return }
        beforePlacing = game
        var next = game
        guard next.place(inSlot: slot) else { return }
        ArcadeStyle.haptic(.success)
        game = next
        lastSlot = slot
        phase = .placed
        if let upcoming = game.current {
            clips.prepare([upcoming])
        }
    }

    func undo() {
        guard phase == .placed, let saved = beforePlacing else { return }
        ArcadeStyle.tap()
        game = saved
        beforePlacing = nil
        lastSlot = nil
        phase = .listening
    }

    func advance() {
        guard phase == .placed else { return }
        beforePlacing = nil
        lastSlot = nil
        if game.isFinished {
            finish()
        } else {
            phase = .listening
            playCurrent()
        }
    }

    func leave() {
        clips.reset()
    }

    private func finish() {
        guard !didFinish else { return }
        didFinish = true
        clips.reset()
        let store = ArcadeStore.shared
        switch mode {
        case .theme(.daily(let number)):
            xpEarned = store.recordDailyFive(number: number)
        case .theme:
            xpEarned = store.recordBlindRank()
        case .challenge(let item):
            xpEarned = store.recordBlindRank()
            store.completeBlindRank(challengeID: item.id, ranking: game.ranking)
        }
        store.rememberPlayed(makeChallenge())
        ArcadeStyle.haptic(.success)
        phase = .finished
    }

    func makeChallenge() -> GameChallenge {
        GameChallenge(
            kind: .blindRank,
            rounds: game.tracks.map { GameChallenge.Round(id: $0.id, t: Int(($0.clipStart * 10).rounded())) },
            from: session.account.username,
            server: GameChallenge.serverFingerprint(session.account.serverKey),
            ranking: game.ranking,
            label: challengeItem?.challenge.label ?? heading)
    }
}

// MARK: - View

struct BlindRankGameView: View {
    @StateObject private var model: BlindRankModel
    var onPlayAgain: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dromeAccent) private var accent

    init(mode: BlindRankMode, session: AppSession,
         stopOtherAudio: @escaping () -> Void, onPlayAgain: (() -> Void)? = nil) {
        _model = StateObject(wrappedValue: BlindRankModel(mode: mode, session: session, stopOtherAudio: stopOtherAudio))
        self.onPlayAgain = onPlayAgain
    }

    var body: some View {
        ZStack {
            ArcadeBackdrop(accent: accent)
            switch model.phase {
            case .loading:
                ArcadeLoading(title: model.heading, accent: accent) { close() }
            case .unavailable(let message):
                ArcadeUnavailable(message: message, accent: accent) { close() }
            case .intro:
                intro
            case .finished:
                BlindRankResultsView(model: model, accent: accent, onClose: close,
                                     onPlayAgain: onPlayAgain.map { again -> () -> Void in { model.leave(); again() } })
            case .listening, .placed:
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

    // MARK: Intro

    private var intro: some View {
        VStack(spacing: 0) {
            HStack {
                closeButton
                Spacer()
            }
            .padding(.horizontal, DromeTheme.Space.screen)
            .padding(.top, 8)
            Spacer()
            VStack(spacing: 22) {
                Text("BLIND RANK")
                    .font(ArcadeStyle.label(13))
                    .foregroundStyle(accent)
                Text(model.heading.uppercased())
                    .font(ArcadeStyle.display(34))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.6)
                    .lineLimit(3)
                HStack(spacing: 10) {
                    ForEach(0..<BlindRank.size, id: \.self) { slot in
                        RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                            .frame(width: 44, height: 44)
                            .overlay(Text("\(slot + 1)").font(ArcadeStyle.numerals(22)).foregroundStyle(.white.opacity(0.7)))
                    }
                }
                .accessibilityHidden(true)
                Text(rules)
                    .font(.body)
                    .foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, DromeTheme.Space.xl)
            }
            .padding(.horizontal, DromeTheme.Space.screen)
            Spacer()
            ArcadeButton(title: "Start", symbol: "play.fill", tint: accent) {
                model.start()
            }
            .padding(.horizontal, DromeTheme.Space.screen)
            .padding(.bottom, 16)
        }
    }

    private var rules: String {
        if let item = model.challengeItem {
            return "\(item.challenge.from) ranked these five. Place each one as you hear it, before the next is revealed. Then see how close you are."
        }
        return "Five songs, one at a time. Give each a spot before you hear the next. No moving them later."
    }

    private var closeButton: some View {
        Button(action: close) {
            Image(systemName: "xmark")
                .font(.headline)
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(Circle().fill(Color.white.opacity(0.1)))
        }
        .accessibilityLabel("Quit game")
    }

    // MARK: Play

    private var playScreen: some View {
        GeometryReader { proxy in
            let cover = min(210, max(96, proxy.size.height - 560))
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    closeButton
                    VStack(alignment: .leading, spacing: 1) {
                        Text("BLIND RANK")
                            .font(ArcadeStyle.label(11))
                            .foregroundStyle(accent)
                        Text(model.heading)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text("\(min(model.game.currentIndex + 1, BlindRank.size)) of \(BlindRank.size)")
                        .font(.subheadline.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                }
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.top, 8)

                nowPlaying(cover: cover)
                    .padding(.top, 14)

                slots
                    .padding(.horizontal, DromeTheme.Space.screen)
                    .padding(.top, 16)

                Spacer(minLength: 8)

                footer
                    .padding(.horizontal, DromeTheme.Space.screen)
                    .padding(.bottom, 12)
            }
        }
    }

    @ViewBuilder
    private func nowPlaying(cover: CGFloat) -> some View {
        let track = model.phase == .placed ? model.lastSlot.flatMap(model.game.track(inSlot:)) : model.game.current
        if let track {
            VStack(spacing: 10) {
                ZStack(alignment: .bottom) {
                    RemoteImage(url: model.session.artworkURL(id: track.coverArt, size: 600))
                        .frame(width: cover, height: cover)
                        .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous))
                        .shadow(color: .black.opacity(0.45), radius: 18, y: 10)
                    ClipObserver(clips: model.clips) { clips in
                        if clips.state == .playing {
                            BoopBars(active: true, color: .white, height: 26)
                                .frame(width: 60)
                                .padding(.bottom, 10)
                                .shadow(color: .black.opacity(0.5), radius: 6)
                                .transition(.opacity)
                        }
                    }
                }
                .id(track.id)
                .transition(.asymmetric(insertion: .scale(scale: 0.85).combined(with: .opacity),
                                        removal: .opacity))
                VStack(spacing: 3) {
                    Text(track.title)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(track.artist)
                        .font(.subheadline)
                        .foregroundStyle(DromeTheme.muted)
                        .lineLimit(1)
                }
                .padding(.horizontal, DromeTheme.Space.xl)
                if model.phase == .listening {
                    HStack(spacing: 10) {
                        ClipObserver(clips: model.clips) { clips in
                            pill(clips.state == .playing ? "Playing" : "Replay",
                                 symbol: clips.state == .playing ? "waveform" : "arrow.counterclockwise") {
                                model.playCurrent()
                            }
                        }
                        pill("Hear more", symbol: "plus") {
                            model.playCurrent(longer: true)
                        }
                    }
                } else if let slot = model.lastSlot {
                    Text("Locked in at #\(slot + 1)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(accent)
                        .frame(height: 34)
                }
            }
            .animation(.spring(response: 0.45, dampingFraction: 0.8), value: track.id)
        }
    }

    private func pill(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(height: 34)
                .background(Capsule().fill(Color.white.opacity(0.1)))
        }
        .buttonStyle(ArcadePressStyle())
    }

    private var slots: some View {
        VStack(spacing: 8) {
            ForEach(0..<BlindRank.size, id: \.self) { slot in
                BlindRankSlot(
                    rank: slot + 1,
                    track: model.game.track(inSlot: slot),
                    artworkURL: model.game.track(inSlot: slot).flatMap { model.session.artworkURL(id: $0.coverArt, size: 120) },
                    isOpen: model.game.isOpen(slot),
                    canPlace: model.phase == .listening,
                    justPlaced: model.lastSlot == slot,
                    accent: accent
                ) {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.75)) {
                        model.place(slot)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        if model.phase == .placed {
            VStack(spacing: 8) {
                ArcadeButton(title: model.game.isFinished ? "See results" : "Next song",
                             symbol: model.game.isFinished ? "flag.checkered" : "forward.fill", tint: accent) {
                    withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
                        model.advance()
                    }
                }
                Button("Undo") {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        model.undo()
                    }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(0.75))
                .frame(height: 30)
            }
        } else {
            Text("Tap a spot to rank this song")
                .font(.subheadline)
                .foregroundStyle(DromeTheme.muted)
                .frame(height: 50)
        }
    }
}

struct BlindRankSlot: View {
    var rank: Int
    var track: GameTrack?
    var artworkURL: URL?
    var isOpen: Bool
    var canPlace: Bool
    var justPlaced: Bool
    var accent: Color
    var onPlace: () -> Void

    var body: some View {
        Button(action: onPlace) {
            HStack(spacing: 12) {
                Text("\(rank)")
                    .font(ArcadeStyle.numerals(30))
                    .foregroundStyle(track == nil ? .white.opacity(0.55) : .white)
                    .frame(width: 30)
                if let track {
                    RemoteImage(url: artworkURL)
                        .frame(width: 40, height: 40)
                        .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(track.title)
                            .font(DromeTheme.rowTitle)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(track.artist)
                            .font(.caption)
                            .foregroundStyle(DromeTheme.muted)
                            .lineLimit(1)
                    }
                    .transition(.move(edge: .leading).combined(with: .opacity))
                } else {
                    Text(canPlace ? "Put it here" : "Open")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(canPlace ? 0.7 : 0.35))
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .frame(height: 56)
            .background {
                RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous)
                    .fill(track == nil ? Color.white.opacity(0.03) : (justPlaced ? accent.opacity(0.28) : Color.white.opacity(0.08)))
            }
            .overlay {
                if track == nil {
                    RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous)
                        .strokeBorder(canPlace ? accent.opacity(0.8) : Color.white.opacity(0.15),
                                      style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                } else if justPlaced {
                    RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous)
                        .strokeBorder(accent, lineWidth: 1.5)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
        }
        .buttonStyle(ArcadePressStyle())
        .disabled(!(isOpen && canPlace))
        .accessibilityLabel(track.map { "Number \(rank): \($0.title) by \($0.artist)" } ?? "Number \(rank), open")
        .accessibilityHint(isOpen && canPlace ? "Ranks the playing song here" : "")
    }
}

// MARK: - Results

struct BlindRankResultsView: View {
    @ObservedObject var model: BlindRankModel
    var accent: Color
    var onClose: () -> Void
    var onPlayAgain: (() -> Void)?

    @ObservedObject private var store = ArcadeStore.shared

    var body: some View {
        ScrollView {
            VStack(spacing: DromeTheme.Space.xl) {
                VStack(spacing: 6) {
                    Text(model.heading.uppercased())
                        .font(ArcadeStyle.label(12))
                        .foregroundStyle(accent)
                        .multilineTextAlignment(.center)
                    Text(model.theirRanking == nil ? "YOUR TOP FIVE" : "HOW CLOSE?")
                        .font(ArcadeStyle.display(30))
                        .foregroundStyle(.white)
                }
                if let theirs = model.theirRanking, let item = model.challengeItem {
                    BlindRankComparison(
                        tracks: model.game.tracks, mine: model.game.ranking, theirs: theirs,
                        theirName: item.challenge.from, session: model.session, accent: accent)
                } else {
                    BlindRankList(tracks: model.game.tracks, ranking: model.game.ranking,
                                  session: model.session, accent: accent)
                }
                HStack {
                    Text("+\(model.xpEarned) XP")
                        .font(.headline)
                        .foregroundStyle(ArcadeStyle.gold)
                    Spacer()
                    Text("Level \(store.level)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                }
                .padding(DromeTheme.Space.lg)
                .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous).fill(Color.white.opacity(0.06)))

                VStack(spacing: 10) {
                    ArcadeButton(title: model.challengeItem == nil ? "Send to a friend" : "Send yours back",
                                 symbol: "paperplane.fill", tint: accent) {
                        let message = "I ranked five songs in Boop Blind Rank (\(model.heading)). Rank them without hearing what’s next, then we compare."
                        if let target = BoopShareTarget.challenge(model.makeChallenge(), accent: accent, message: message) {
                            BoopShare.present(target)
                        }
                    }
                    if let onPlayAgain {
                        ArcadeButton(title: "Deal five more", symbol: "arrow.clockwise", tint: accent, filled: false, action: onPlayAgain)
                    }
                    Button("Done", action: onClose)
                        .font(.headline)
                        .foregroundStyle(.white.opacity(0.8))
                        .padding(.top, 4)
                }
            }
            .padding(.horizontal, DromeTheme.Space.screen)
            .padding(.top, 24)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
    }
}

/// A ranking, #1 down.
struct BlindRankList: View {
    var tracks: [GameTrack]
    var ranking: [String]
    var session: AppSession
    var accent: Color

    var body: some View {
        VStack(spacing: 8) {
            ForEach(Array(ranking.enumerated()), id: \.element) { place, id in
                if let track = tracks.first(where: { $0.id == id }) {
                    HStack(spacing: 12) {
                        Text("\(place + 1)")
                            .font(ArcadeStyle.numerals(34))
                            .foregroundStyle(place == 0 ? accent : .white)
                            .frame(width: 34)
                        RemoteImage(url: session.artworkURL(id: track.coverArt, size: 160))
                            .frame(width: 52, height: 52)
                            .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.title)
                                .font(DromeTheme.rowTitle)
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(track.artist)
                                .font(.caption)
                                .foregroundStyle(DromeTheme.muted)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous)
                        .fill(Color.white.opacity(place == 0 ? 0.1 : 0.05)))
                }
            }
        }
    }
}

/// You on the left, them on the right, a line joining each song.
struct BlindRankComparison: View {
    var tracks: [GameTrack]
    var mine: [String]
    var theirs: [String]
    var theirName: String
    var session: AppSession
    var accent: Color

    private let rowHeight: CGFloat = 56
    private let rowGap: CGFloat = 8

    var body: some View {
        let percent = BlindRank.match(mine, theirs)
        VStack(spacing: DromeTheme.Space.lg) {
            VStack(spacing: 2) {
                Text("\(percent)%")
                    .font(ArcadeStyle.numerals(72))
                    .foregroundStyle(.white)
                Text(BlindRank.matchLine(percent))
                    .font(.headline)
                    .foregroundStyle(accent)
            }
            .accessibilityElement(children: .combine)
            HStack {
                Text("You")
                Spacer()
                Text(theirName)
            }
            .font(.caption.weight(.bold))
            .foregroundStyle(DromeTheme.muted)
            .textCase(.uppercase)
            ZStack {
                links
                HStack(alignment: .top, spacing: 0) {
                    column(mine, leading: true)
                    Spacer(minLength: 64)
                    column(theirs, leading: false)
                }
            }
            .frame(height: CGFloat(BlindRank.size) * rowHeight + CGFloat(BlindRank.size - 1) * rowGap)
        }
    }

    private func column(_ ranking: [String], leading: Bool) -> some View {
        VStack(spacing: rowGap) {
            ForEach(Array(ranking.enumerated()), id: \.element) { place, id in
                let track = tracks.first { $0.id == id }
                HStack(spacing: 8) {
                    if !leading { Spacer(minLength: 0) }
                    if leading {
                        Text("\(place + 1)").font(ArcadeStyle.numerals(22)).foregroundStyle(.white).frame(width: 18)
                    }
                    RemoteImage(url: session.artworkURL(id: track?.coverArt, size: 120))
                        .frame(width: 40, height: 40)
                        .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous))
                    Text(track?.title ?? "")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(leading ? .leading : .trailing)
                        .frame(maxWidth: 82, alignment: leading ? .leading : .trailing)
                    if !leading {
                        Text("\(place + 1)").font(ArcadeStyle.numerals(22)).foregroundStyle(.white).frame(width: 18)
                    }
                    if leading { Spacer(minLength: 0) }
                }
                .frame(height: rowHeight)
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// Bezier links between the columns' inner edges; level lines are the agreements.
    private var links: some View {
        Canvas { context, size in
            let left = size.width * 0.5 - 30
            let right = size.width * 0.5 + 30
            func y(_ index: Int) -> CGFloat {
                CGFloat(index) * (rowHeight + rowGap) + rowHeight / 2
            }
            for (index, id) in mine.enumerated() {
                guard let other = theirs.firstIndex(of: id) else { continue }
                var path = Path()
                path.move(to: CGPoint(x: left, y: y(index)))
                path.addCurve(to: CGPoint(x: right, y: y(other)),
                              control1: CGPoint(x: left + 30, y: y(index)),
                              control2: CGPoint(x: right - 30, y: y(other)))
                let off = abs(other - index)
                let color: Color = off == 0 ? ArcadeStyle.right : off == 1 ? accent : Color.white.opacity(0.35)
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: off == 0 ? 3 : 2, lineCap: .round))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
#endif
