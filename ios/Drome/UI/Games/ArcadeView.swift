#if os(iOS) || os(macOS)
import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

// MARK: - Launching

/// A game opened from the Arcade, shown full screen.
struct ArcadeLaunch: Identifiable {
    enum Game {
        case snippet(SnippetMode, useChoices: Bool)
        case blindRank(BlindRankMode)
        case karaoke(KaraokeLaunch)
        case biggerHit
        case coverPeek
    }

    let id = UUID()
    var game: Game
}

enum ArcadeSetup: String, Identifiable {
    case snippet, blindRank, party

    var id: String { rawValue }
}

/// Each game's tint, turned from the listener's accent so the Arcade always
/// matches the rest of the app.
struct ArcadePalette {
    var snippet: Color
    var rank: Color
    var party: Color
    var karaoke: Color
    var hit: Color
    var peek: Color

    init(accent: Color) {
        snippet = accent
        peek = accent.arcadeHue(shift: 0.15)
        rank = accent.arcadeHue(shift: 0.3)
        hit = accent.arcadeHue(shift: 0.46)
        party = accent.arcadeHue(shift: 0.62)
        karaoke = accent.arcadeHue(shift: 0.84)
    }

    func tint(for kind: GameChallenge.Kind) -> Color {
        switch kind {
        case .snippet: return snippet
        case .blindRank: return rank
        case .karaoke: return karaoke
        }
    }
}

extension Color {
    func arcadeHue(shift: Double) -> Color {
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        guard UIColor(self).readHSBA(&hue, &saturation, &brightness, &alpha) else {
            return self
        }
        return Color(hue: (Double(hue) + shift).truncatingRemainder(dividingBy: 1),
                     saturation: max(Double(saturation), 0.5),
                     brightness: max(Double(brightness), 0.85))
    }
}

// MARK: - Hub

/// Listen → Arcade: the Daily, the games, friends' challenges and your stats.
struct ArcadeView: View {
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var podcastPlayer: PodcastPlayer
    @Environment(\.dromeAccent) private var accent
    @ObservedObject private var store = ArcadeStore.shared
    @AppStorage("arcade.useChoices") private var useChoices = true

    @State private var launch: ArcadeLaunch?
    @State private var setup: ArcadeSetup?
    @State private var karaokeSetup = false
    @State private var recap: ArcadeStore.ReceivedChallenge?
    @State private var problem: String?

    private var palette: ArcadePalette { ArcadePalette(accent: accent) }

    var body: some View {
        TimelineView(.everyMinute) { context in
            let today = GameRandom.dailyNumber(date: context.date)
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    dailyCard(today: today, now: context.date)
                        .padding(.horizontal, DromeTheme.Space.screen)
                    VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
                        HomeSectionHeader(title: "Games", showsChevron: false)
                        gameTiles
                            .padding(.horizontal, DromeTheme.Space.screen)
                    }
                    challenges
                    statsSection
                }
                .padding(.top, DromeTheme.Space.sm)
                .padding(.bottom, DromeTheme.Space.xxl)
            }
            .sheet(item: $setup) { kind in
                ArcadeSetupSheet(kind: kind, today: today, palette: palette, useChoices: $useChoices) { game in
                    start(game)
                }
                .dromeSession(session)
                .environment(\.dromeAccent, accent)
            }
        }
        .navigationTitle("Arcade")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $karaokeSetup) {
            KaraokeSetupSheet(tint: palette.karaoke) { launch in
                start(.karaoke(launch))
            }
            .dromeSession(session)
        }
        // A challenge link opened during a game waits until the game closes.
        .fullScreenCover(item: $launch, onDismiss: openPending) { launch in
            ArcadeGameHost(launch: launch) { current, restart in
                gameView(current, restart: restart)
            }
        }
        .sheet(item: $recap) { item in
            ChallengeRecapView(item: item, palette: palette)
                .dromeSession(session)
                .environment(\.dromeAccent, palette.tint(for: item.challenge.kind))
        }
        .alert("Can't play this challenge", isPresented: Binding(
            get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) { problem = nil }
        } message: {
            Text(problem ?? "")
        }
        .onAppear {
            store.bind(userKey: session.account.userKey)
            openPending()
        }
        .onChange(of: store.pendingOpen) { _, _ in openPending() }
    }

    // MARK: Daily

    private func dailyCard(today: Int, now: Date) -> some View {
        let result = store.daily(number: today)
        let streak = store.streak(today: today)
        let fiveDone = store.stats.lastDailyFive == today
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("DAILY SNIPPET")
                        .font(ArcadeStyle.label(12))
                        .foregroundStyle(.white.opacity(0.85))
                    Text(GameRandom.dailyLabel(number: today))
                        .font(ArcadeStyle.numerals(56))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
                Spacer()
                if streak > 0 {
                    Label("\(streak)", systemImage: "flame.fill")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(ArcadeStyle.gold)
                        .padding(.horizontal, 12)
                        .frame(height: 34)
                        .background(Capsule().fill(Color.black.opacity(0.3)))
                        .accessibilityLabel("\(streak) day streak")
                }
            }
            if let result {
                HStack(alignment: .firstTextBaseline) {
                    ArcadeScore(value: result.total, size: 36)
                        .foregroundStyle(.white)
                    Text("pts")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.7))
                    Spacer()
                    StepStrip(steps: result.steps, size: 14)
                }
                HStack {
                    Text("Next one in \(Self.untilMidnight(from: now))")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.8))
                    Spacer()
                    Button {
                        let grid = result.steps.map(StepGlyph.emoji).joined()
                        GameShare.present(text: "Boop Snippet · Daily · \(GameRandom.dailyLabel(number: today))\n\(result.total.formatted()) pts \(grid)", url: nil)
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                            .background(Capsule().fill(Color.white.opacity(0.16)))
                    }
                    .buttonStyle(ArcadePressStyle())
                }
            } else {
                Text("Seven songs from your server, the same for everyone today. Name each from a sliver of audio.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    start(.snippet(.daily(number: today), useChoices: useChoices))
                } label: {
                    Label("Play today’s", systemImage: "play.fill")
                        .font(.headline)
                        .foregroundStyle(.black)
                        .padding(.horizontal, 20)
                        .frame(height: 46)
                        .background(Capsule().fill(.white))
                }
                .buttonStyle(ArcadePressStyle())
                .accessibilityIdentifier("drome.arcade.daily")
            }
            Divider().overlay(Color.white.opacity(0.2))
            Button {
                if !fiveDone { start(.blindRank(.theme(.daily(number: today)))) }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: fiveDone ? "checkmark.circle.fill" : "list.number")
                        .font(.headline)
                        .foregroundStyle(fiveDone ? ArcadeStyle.right : .white)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Daily Five")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                        Text(fiveDone ? "Ranked. Back tomorrow." : "Rank today’s five songs, blind")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    Spacer()
                    if !fiveDone {
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(fiveDone)
            .accessibilityIdentifier("drome.arcade.dailyFive")
        }
        .padding(20)
        .background {
            ZStack(alignment: .topTrailing) {
                DromeTheme.elevated
                LinearGradient(colors: [palette.snippet.opacity(0.75), palette.snippet.opacity(0.25), palette.rank.opacity(0.2)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                BoopBars(active: result == nil, color: .white.opacity(0.16), height: 150)
                    .frame(width: 190)
                    .offset(x: 40, y: 18)
                    .accessibilityHidden(true)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.xl, style: .continuous))
    }

    private static func untilMidnight(from now: Date) -> String {
        let calendar = Calendar.current
        guard let midnight = calendar.nextDate(after: now, matching: DateComponents(hour: 0, minute: 0), matchingPolicy: .nextTime) else {
            return "a bit"
        }
        let minutes = max(1, Int(midnight.timeIntervalSince(now) / 60))
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    }

    // MARK: Games

    private var gameTiles: some View {
        VStack(spacing: DromeTheme.Space.md) {
            HStack(spacing: DromeTheme.Space.md) {
                ArcadeGameTile(title: "Snippet", blurb: "Name it from a split second",
                               tint: palette.snippet, art: .bars) {
                    setup = .snippet
                }
                .accessibilityIdentifier("drome.arcade.snippet")
                ArcadeGameTile(title: "Blind Rank", blurb: "Five songs. One shot at the order.",
                               tint: palette.rank, art: .slots) {
                    setup = .blindRank
                }
                .accessibilityIdentifier("drome.arcade.blindRank")
            }
            HStack(spacing: DromeTheme.Space.md) {
                ArcadeGameTile(title: "Bigger Hit", blurb: "Which song is bigger worldwide?",
                               tint: palette.hit, art: .versus) {
                    start(.biggerHit)
                }
                .accessibilityIdentifier("drome.arcade.biggerHit")
                ArcadeGameTile(title: "Cover Peek", blurb: "Name the album from a few tiles",
                               tint: palette.peek, art: .peek) {
                    start(.coverPeek)
                }
                .accessibilityIdentifier("drome.arcade.coverPeek")
            }
            ArcadeGameTile(title: "Party", blurb: "One phone, 2–4 players, buzz in first",
                           tint: palette.party, art: .buzzers, wide: true) {
                setup = .party
            }
            .accessibilityIdentifier("drome.arcade.party")
            ArcadeGameTile(title: "Karaoke", blurb: "Sing it like the artist. Scored on pitch, timing and style.",
                           tint: palette.karaoke, art: .mic, wide: true) {
                karaokeSetup = true
            }
            .accessibilityIdentifier("drome.arcade.karaoke")
        }
    }

    // MARK: Challenges

    private var challenges: some View {
        let items = store.received.sorted { a, b in
            if a.isPlayed != b.isPlayed { return !a.isPlayed }
            return a.receivedAt > b.receivedAt
        }
        return VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            HomeSectionHeader(title: "Challenges", showsChevron: false)
            if items.isEmpty {
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: "paperplane.fill")
                        .font(.title3)
                        .foregroundStyle(accent)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Play with friends, on your own time")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                        Text("Finish a game and send it. They get the same clips, and the scores meet here. Works with anyone on your music server.")
                            .font(.caption)
                            .foregroundStyle(DromeTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(DromeTheme.Space.lg)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous).fill(DromeTheme.elevated))
                .padding(.horizontal, DromeTheme.Space.screen)
            } else {
                VStack(spacing: 0) {
                    ForEach(items) { item in
                        Button {
                            open(item)
                        } label: {
                            ChallengeRow(item: item, palette: palette)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) {
                                store.remove(item.id)
                            } label: {
                                Label("Remove", systemImage: "trash")
                            }
                        }
                        if item.id != items.last?.id {
                            Divider().overlay(DromeTheme.divider).padding(.leading, 70)
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous).fill(DromeTheme.elevated))
                .padding(.horizontal, DromeTheme.Space.screen)
            }
        }
    }

    // MARK: Stats

    private var statsSection: some View {
        let stats = store.stats
        let nextLevel = ArcadeStore.xpForLevel(store.level + 1)
        return VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            HomeSectionHeader(title: "Your Arcade", showsChevron: false)
            VStack(spacing: DromeTheme.Space.lg) {
                HStack(spacing: DromeTheme.Space.lg) {
                    ZStack {
                        Circle().stroke(Color.white.opacity(0.1), lineWidth: 7)
                        Circle()
                            .trim(from: 0, to: max(0.02, store.levelProgress))
                            .stroke(accent, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                        VStack(spacing: -2) {
                            Text("LVL")
                                .font(ArcadeStyle.label(9))
                                .foregroundStyle(DromeTheme.muted)
                            Text("\(store.level)")
                                .font(ArcadeStyle.numerals(30))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: 74, height: 74)
                    .accessibilityElement()
                    .accessibilityLabel("Level \(store.level)")
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(stats.xp.formatted()) XP")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                        Text("\((nextLevel - stats.xp).formatted()) to level \(store.level + 1)")
                            .font(.subheadline)
                            .foregroundStyle(DromeTheme.muted)
                    }
                    Spacer(minLength: 0)
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
                    ArcadeStat(value: stats.gamesPlayed.formatted(), label: "Games")
                    ArcadeStat(value: stats.roundsPlayed == 0 ? "–" : "\(store.accuracy)%", label: "Accuracy")
                    ArcadeStat(value: stats.bestSnippet.formatted(), label: "Best score")
                    ArcadeStat(value: stats.firstSecond.formatted(), label: "In a second")
                    ArcadeStat(value: stats.bestDailyStreak.formatted(), label: "Best streak")
                    ArcadeStat(value: stats.blindRanks.formatted(), label: "Blind Ranks")
                    if let sung = stats.karaokeSongs, sung > 0 {
                        ArcadeStat(value: sung.formatted(), label: "Songs sung")
                        ArcadeStat(value: (stats.bestKaraoke ?? 0).formatted(.number.precision(.fractionLength(1))),
                                   label: "Best karaoke")
                        ArcadeStat(value: "\(store.karaokeBests.count)", label: "Songs scored")
                    }
                    if let best = stats.biggerHitBest {
                        ArcadeStat(value: best.formatted(), label: "Hit streak")
                    }
                    if let best = stats.coverPeekBest {
                        ArcadeStat(value: best.formatted(), label: "Peek best")
                    }
                }
            }
            .padding(DromeTheme.Space.lg)
            .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous).fill(DromeTheme.elevated))
            .padding(.horizontal, DromeTheme.Space.screen)
        }
    }

    // MARK: Running games

    @ViewBuilder
    private func gameView(_ launch: ArcadeLaunch, restart: @escaping (ArcadeLaunch.Game) -> Void) -> some View {
        let again = replay(launch.game).map { next in { restart(next) } }
        Group {
            switch launch.game {
            case .snippet(let mode, let choices):
                let tint: Color = {
                    if case .party = mode { return palette.party }
                    return palette.snippet
                }()
                SnippetGameView(mode: mode, session: session, useChoices: choices,
                                stopOtherAudio: stopOtherAudio, onPlayAgain: again)
                    .environment(\.dromeAccent, tint)
                    .tint(tint)
            case .blindRank(let mode):
                BlindRankGameView(mode: mode, session: session,
                                  stopOtherAudio: stopOtherAudio, onPlayAgain: again)
                    .environment(\.dromeAccent, palette.rank)
                    .tint(palette.rank)
            case .karaoke(let karaoke):
                KaraokeGameView(launch: karaoke, session: session,
                                stopOtherAudio: stopOtherAudio, onPlayAgain: again)
                    .environment(\.dromeAccent, palette.karaoke)
                    .tint(palette.karaoke)
            case .biggerHit:
                BiggerHitGameView(session: session, stopOtherAudio: stopOtherAudio, onPlayAgain: again)
                    .environment(\.dromeAccent, palette.hit)
                    .tint(palette.hit)
            case .coverPeek:
                // Silent, so whatever's playing keeps playing.
                CoverPeekGameView(session: session, onPlayAgain: again)
                    .environment(\.dromeAccent, palette.peek)
                    .tint(palette.peek)
            }
        }
        .dromeSession(session)
    }

    /// What "Play again" deals, or nil where a game can't be replayed (the
    /// Daily, a friend's challenge).
    private func replay(_ game: ArcadeLaunch.Game) -> ArcadeLaunch.Game? {
        switch game {
        case .karaoke(var karaoke):
            // Again for fun: a challenge counts its first try only.
            karaoke.challenge = nil
            return .karaoke(karaoke)
        case .snippet(.quick, _), .snippet(.party, _), .biggerHit, .coverPeek:
            return game
        case .blindRank(.theme(let theme)):
            if case .daily = theme { return nil }
            return game
        default:
            return nil
        }
    }

    /// Music, books, radio and podcasts pause while a game plays.
    private var stopOtherAudio: () -> Void {
        let session = session
        let podcast = podcastPlayer
        return {
            if session.player.isPlaying { session.player.pause() }
            session.audiobookPlayer.pause()
            session.radio.pause()
            session.meditationPlayer.pause()
            if podcast.isPlaying { podcast.pause() }
        }
    }

    private func start(_ game: ArcadeLaunch.Game) {
        // Let a sheet or the last game finish leaving before covering the screen.
        let busy = setup != nil || karaokeSetup || launch != nil || recap != nil
        setup = nil
        karaokeSetup = false
        recap = nil
        launch = nil
        if busy {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                launch = ArcadeLaunch(game: game)
            }
        } else {
            launch = ArcadeLaunch(game: game)
        }
    }

    private func open(_ item: ArcadeStore.ReceivedChallenge) {
        let item = store.received.first { $0.id == item.id } ?? item
        if item.isPlayed {
            // A sheet can't appear while the setup sheet is still leaving.
            let busy = setup != nil
            setup = nil
            if busy {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { recap = item }
            } else {
                recap = item
            }
            return
        }
        switch item.challenge.kind {
        case .snippet: start(.snippet(.challenge(item), useChoices: item.challenge.choices))
        case .blindRank: start(.blindRank(.challenge(item)))
        case .karaoke: openKaraoke(item)
        }
    }

    /// A karaoke challenge: the same song, difficulty and key.
    private func openKaraoke(_ item: ArcadeStore.ReceivedChallenge) {
        guard let details = item.challenge.karaoke, let id = item.challenge.rounds.first?.id else { return }
        guard session.wishlist != nil else {
            problem = "Karaoke needs your Boop companion server. Add it in Settings → Connections."
            return
        }
        let client = session.client
        Task { @MainActor in
            guard let song = try? await client.song(id: id) else {
                problem = "\(details.title) isn't on your music server."
                return
            }
            let difficulty = KaraokeDifficulty(rawValue: details.difficulty) ?? .normal
            let defaults = UserDefaults.standard
            let guide = defaults.object(forKey: "karaoke.guide") as? Double ?? 0.25
            start(.karaoke(KaraokeLaunch(song: song, difficulty: difficulty, keyShift: details.key,
                                         guideLevel: Float(guide),
                                         bluetoothMic: defaults.bool(forKey: "karaoke.bluetoothMic"),
                                         players: [], challenge: item)))
        }
    }

    private func openPending() {
        guard let item = store.pendingOpen else { return }
        // Never throw away a game in progress: the challenge is already in
        // the inbox, and the cover's onDismiss opens it after this game.
        guard launch == nil else { return }
        store.pendingOpen = nil
        open(item)
    }
}

/// Runs a game in the Arcade's full-screen cover, and its "Play again" in
/// place: a fresh game (new model, new songs) replaces the finished one in
/// the same cover. Closing the cover and opening another raced its dismissal,
/// which could leave the last game's results up instead of a new game.
struct ArcadeGameHost<Content: View>: View {
    @State private var current: ArcadeLaunch
    private let content: (ArcadeLaunch, @escaping (ArcadeLaunch.Game) -> Void) -> Content

    init(launch: ArcadeLaunch,
         @ViewBuilder content: @escaping (ArcadeLaunch, @escaping (ArcadeLaunch.Game) -> Void) -> Content) {
        _current = State(initialValue: launch)
        self.content = content
    }

    var body: some View {
        content(current) { game in
            current = ArcadeLaunch(game: game)
        }
        // A new identity for each game: SwiftUI builds its view (and model)
        // from scratch instead of carrying the finished one over.
        .id(current.id)
    }
}

// MARK: - Hub pieces

struct ArcadeGameTile: View {
    enum Art { case bars, slots, buzzers, mic, versus, peek }

    var title: String
    var blurb: String
    var tint: Color
    var art: Art
    var wide = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if wide {
                    HStack(spacing: 16) {
                        text
                        Spacer(minLength: 0)
                        artwork
                    }
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        artwork
                        Spacer(minLength: 14)
                        text
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: wide ? 92 : 178, alignment: .leading)
            .background {
                ZStack {
                    DromeTheme.elevated
                    LinearGradient(colors: [tint.opacity(0.42), tint.opacity(0.08)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous)
                .strokeBorder(tint.opacity(0.35), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous))
        }
        .buttonStyle(ArcadePressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityHint(blurb)
        .accessibilityAddTraits(.isButton)
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased())
                .font(ArcadeStyle.display(20))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(blurb)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var artwork: some View {
        switch art {
        case .bars:
            BoopBars(active: false, color: tint, height: 58)
                .frame(width: 96, alignment: .leading)
        case .slots:
            VStack(alignment: .leading, spacing: 4) {
                ForEach(0..<4, id: \.self) { index in
                    HStack(spacing: 6) {
                        Text("\(index + 1)")
                            .font(ArcadeStyle.numerals(13))
                            .foregroundStyle(.white.opacity(0.8))
                            .frame(width: 10)
                        Capsule()
                            .fill(index == 1 ? tint : tint.opacity(0.35))
                            .frame(width: [70, 54, 82, 40][index], height: 9)
                    }
                }
            }
        case .buzzers:
            HStack(spacing: -10) {
                ForEach(0..<4, id: \.self) { index in
                    Circle()
                        .fill(PartyColors.color(index))
                        .frame(width: 38, height: 38)
                        .overlay(Circle().strokeBorder(DromeTheme.elevated, lineWidth: 3))
                }
            }
        case .mic:
            // A sliver of the note lane, and the mic.
            HStack(spacing: 10) {
                ZStack(alignment: .topLeading) {
                    ForEach(0..<4, id: \.self) { index in
                        Capsule()
                            .fill(index == 1 ? tint : tint.opacity(0.4))
                            .frame(width: [24, 32, 16, 26][index], height: 8)
                            .offset(x: [0, 28, 64, 84][index], y: [22, 10, 2, 16][index])
                    }
                }
                .frame(width: 110, height: 32, alignment: .topLeading)
                Image(systemName: "music.mic")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(tint)
            }
        case .versus:
            BiggerHitArt(tint: tint, height: 58)
        case .peek:
            CoverPeekArt(tint: tint, height: 58)
        }
    }
}

struct ChallengeRow: View {
    var item: ArcadeStore.ReceivedChallenge
    var palette: ArcadePalette

    var body: some View {
        let challenge = item.challenge
        let tint = palette.tint(for: challenge.kind)
        HStack(spacing: 12) {
            Text(String(challenge.from.prefix(1)).uppercased())
                .font(.headline.weight(.heavy))
                .foregroundStyle(DromeTheme.contrastingInk(on: tint))
                .frame(width: 42, height: 42)
                .background(Circle().fill(tint))
            VStack(alignment: .leading, spacing: 2) {
                Text(challenge.from)
                    .font(DromeTheme.rowTitle)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text([ArcadeChallengeCard.gameName(challenge.kind),
                      challenge.kind == .karaoke ? challenge.karaoke?.title : challenge.label,
                      item.receivedAt.formatted(.relative(presentation: .named))]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            status(tint: tint)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func status(tint: Color) -> some View {
        if !item.isPlayed {
            Text("Your turn")
                .font(.caption.weight(.bold))
                .foregroundStyle(DromeTheme.contrastingInk(on: tint))
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(Capsule().fill(tint))
        } else if item.challenge.kind == .blindRank, let mine = item.myRanking {
            Text("\(BlindRank.match(mine, item.challenge.ranking))% match")
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
        } else {
            let mine = item.myTotal
            let theirs = item.challenge.total
            VStack(alignment: .trailing, spacing: 1) {
                Text(mine == theirs ? "Tie" : mine > theirs ? "You won" : "They won")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(mine >= theirs ? ArcadeStyle.right : DromeTheme.muted)
                Text("\(score(mine))–\(score(theirs))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(DromeTheme.muted)
            }
        }
    }

    /// Karaoke points are the score × 100.
    private func score(_ points: Int) -> String {
        guard item.challenge.kind == .karaoke else { return points.formatted() }
        return (Double(points) / 100).formatted(.number.precision(.fractionLength(2)))
    }
}

struct ArcadeStat: View {
    var value: String
    var label: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(ArcadeStyle.numerals(24))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(DromeTheme.muted)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous).fill(Color.white.opacity(0.05)))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Setup sheet

struct ArcadeSetupSheet: View {
    let kind: ArcadeSetup
    let today: Int
    let palette: ArcadePalette
    @Binding var useChoices: Bool
    var onStart: (ArcadeLaunch.Game) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = ArcadeStore.shared
    @AppStorage("arcade.partyNames") private var storedNames = ""
    @State private var names: [String] = []

    private var tint: Color {
        switch kind {
        case .snippet: return palette.snippet
        case .blindRank: return palette.rank
        case .party: return palette.party
        }
    }

    var body: some View {
        sheetContent.macSheetSize(width: 560, height: 640)
    }

    @ViewBuilder
    private var sheetContent: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: DromeTheme.Space.xl) {
                    header
                    switch kind {
                    case .snippet: snippetOptions
                    case .blindRank: rankOptions
                    case .party: partyOptions
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.bottom, DromeTheme.Space.xxl)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(DromeTheme.background)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close") { dismiss() }
                        .foregroundStyle(.white)
                }
            }
        }
        .tint(tint)
        .environment(\.dromeAccent, tint)
        .presentationDragIndicator(.visible)
        .presentationBackground(DromeTheme.background)
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(ArcadeStyle.display(32))
                .foregroundStyle(.white)
            Text(rules)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var title: String {
        switch kind {
        case .snippet: return "SNIPPET"
        case .blindRank: return "BLIND RANK"
        case .party: return "PARTY"
        }
    }

    private var rules: String {
        switch kind {
        case .snippet:
            return "Hear a sliver, name the song. Every skip plays a little more and earns a little less. Songs you rarely play are worth more."
        case .blindRank:
            return "Five songs, one at a time. Rank each before you hear the next, then send it so a friend can rank the same five."
        case .party:
            return "One phone, everyone around it. First to buzz answers. A wrong buzz costs 100 and sits you out for the round."
        }
    }

    // MARK: Snippet

    private var snippetOptions: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.xl) {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("How you answer")
                Picker("How you answer", selection: $useChoices) {
                    Text("Type it").tag(false)
                    Text("Multiple choice").tag(true)
                }
                .pickerStyle(.segmented)
                Text(useChoices ? "Four choices. Easier, worth 60%." : "Type the title. Small typos are fine. Full points.")
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
            }
            sourceGrid([.myMix, .heavyRotation, .deepCuts, .anything]) { source in
                onStart(.snippet(.quick(source), useChoices: useChoices))
            }
            libraryPickers { source in
                onStart(.snippet(.quick(source), useChoices: useChoices))
            }
        }
    }

    // MARK: Blind Rank

    private var rankOptions: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.xl) {
            let fiveDone = store.stats.lastDailyFive == today
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("Pick five from")
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
                    SourceTile(title: "Daily Five · \(GameRandom.dailyLabel(number: today))",
                               subtitle: fiveDone ? "Ranked today" : "Same five for everyone",
                               symbol: fiveDone ? "checkmark.circle.fill" : "calendar", tint: tint) {
                        onStart(.blindRank(.theme(.daily(number: today))))
                    }
                    .disabled(fiveDone)
                    .opacity(fiveDone ? 0.55 : 1)
                    SourceTile(title: BlindRankTheme.topArtist.title, subtitle: BlindRankTheme.topArtist.subtitle,
                               symbol: BlindRankTheme.topArtist.symbol, tint: tint) {
                        onStart(.blindRank(.theme(.topArtist)))
                    }
                    ForEach([GameSource.heavyRotation, .deepCuts], id: \.self) { source in
                        SourceTile(title: source.title, subtitle: source.subtitle, symbol: source.symbol, tint: tint) {
                            onStart(.blindRank(.theme(.source(source))))
                        }
                    }
                }
            }
            libraryPickers { source in
                onStart(.blindRank(.theme(.source(source))))
            }
        }
    }

    // MARK: Party

    private var partyOptions: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.lg) {
            sectionTitle("Players")
            VStack(spacing: 10) {
                ForEach(names.indices, id: \.self) { index in
                    HStack(spacing: 12) {
                        Circle()
                            .fill(PartyColors.color(index))
                            .frame(width: 14, height: 14)
                        TextField("Player \(index + 1)", text: Binding(
                            get: { names.indices.contains(index) ? names[index] : "" },
                            set: { if names.indices.contains(index) { names[index] = String($0.prefix(14)) } }))
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .submitLabel(.done)
                        if names.count > 2 {
                            Button {
                                names.remove(at: index)
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(DromeTheme.muted)
                            }
                            .accessibilityLabel("Remove player \(index + 1)")
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 50)
                    .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous).fill(DromeTheme.elevated))
                }
                if names.count < PartyColors.all.count {
                    Button {
                        names.append("")
                    } label: {
                        Label("Add player", systemImage: "plus")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(tint)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
            }
            ArcadeButton(title: "Start the party", symbol: "play.fill", tint: tint) {
                let cleaned = names.enumerated().map { index, name in
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? "Player \(index + 1)" : trimmed
                }
                storedNames = cleaned.joined(separator: "\n")
                onStart(.snippet(.party(names: cleaned), useChoices: true))
            }
            .padding(.top, 6)
        }
        .onAppear {
            guard names.isEmpty else { return }
            let saved = storedNames.split(separator: "\n").map(String.init)
            names = saved.count >= 2 ? Array(saved.prefix(PartyColors.all.count)) : ["", ""]
        }
    }

    // MARK: Pieces

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(DromeTheme.sectionFont)
            .foregroundStyle(.white)
    }

    private func sourceGrid(_ sources: [GameSource], pick: @escaping (GameSource) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Play from")
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
                ForEach(sources, id: \.self) { source in
                    SourceTile(title: source.title, subtitle: source.subtitle, symbol: source.symbol, tint: tint) {
                        pick(source)
                    }
                }
            }
        }
    }

    private func libraryPickers(pick: @escaping (GameSource) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Or choose")
            VStack(spacing: 0) {
                ForEach(GameSourcePicker.Kind.allCases, id: \.self) { kind in
                    NavigationLink {
                        GameSourcePicker(kind: kind, tint: tint, onPick: pick)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: kind.symbol)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(tint)
                                .frame(width: 28)
                            Text(kind.title)
                                .font(DromeTheme.rowTitle)
                                .foregroundStyle(.white)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(DromeTheme.muted)
                        }
                        .padding(.horizontal, 14)
                        .frame(height: 52)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if kind != GameSourcePicker.Kind.allCases.last {
                        Divider().overlay(DromeTheme.divider).padding(.leading, 54)
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous).fill(DromeTheme.elevated))
        }
    }
}

struct SourceTile: View {
    var title: String
    var subtitle: String
    var symbol: String
    var tint: Color
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: symbol)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(tint)
                Spacer(minLength: 0)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(DromeTheme.muted)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 116, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous).fill(DromeTheme.elevated))
        }
        .buttonStyle(ArcadePressStyle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Library pickers

struct GameSourcePicker: View {
    enum Kind: CaseIterable {
        case artist, playlist, genre

        var title: String {
            switch self {
            case .artist: return "An artist"
            case .playlist: return "A playlist"
            case .genre: return "A genre"
            }
        }

        var symbol: String {
            switch self {
            case .artist: return "music.mic"
            case .playlist: return "music.note.list"
            case .genre: return "guitars.fill"
            }
        }
    }

    let kind: Kind
    let tint: Color
    var onPick: (GameSource) -> Void

    @EnvironmentObject private var session: AppSession
    @State private var favorites: [FavoriteArtist] = []
    @State private var found: [Artist] = []
    @State private var playlists: [Playlist] = []
    @State private var genres: [Genre] = []
    @State private var query = ""
    @State private var loading = true

    var body: some View {
        List {
            switch kind {
            case .artist: artistRows
            case .playlist: playlistRows
            case .genre: genreRows
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(DromeTheme.background)
        .overlay {
            if loading {
                ProgressView()
            }
        }
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
        .modifier(SearchIfArtists(enabled: kind == .artist, query: $query))
        .task { await load() }
        .task(id: query) { await search() }
    }

    @ViewBuilder
    private var artistRows: some View {
        let showing: [ArtistChoice] = query.trimmingCharacters(in: .whitespaces).count >= 2
            ? found.map { ArtistChoice(id: $0.id, name: $0.name, art: $0.coverArt) }
            : favorites.map { ArtistChoice(id: $0.id, name: $0.name, art: $0.photo ?? $0.cover) }
        if query.isEmpty, !favorites.isEmpty {
            Text("YOUR MOST PLAYED")
                .font(DromeTheme.overlineFont)
                .foregroundStyle(DromeTheme.muted)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        ForEach(showing) { artist in
            row(title: artist.name, subtitle: nil, art: session.artworkURL(id: artist.art, size: 160), circle: true) {
                onPick(.artist(id: artist.id, name: artist.name))
            }
        }
    }

    @ViewBuilder
    private var playlistRows: some View {
        ForEach(playlists) { playlist in
            row(title: playlist.name, subtitle: playlist.songCount.map { "\($0) songs" },
                art: session.artworkURL(id: playlist.coverArt, size: 160), circle: false) {
                onPick(.playlist(id: playlist.id, name: playlist.name))
            }
        }
    }

    @ViewBuilder
    private var genreRows: some View {
        ForEach(genres) { genre in
            row(title: genre.value, subtitle: genre.songCount.map { "\($0.formatted()) songs" }, art: nil, circle: false) {
                onPick(.genre(genre.value))
            }
        }
    }

    private func row(title: String, subtitle: String?, art: URL?, circle: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                if let art {
                    RemoteImage(url: art, placeholderSymbol: circle ? "music.mic" : "music.note.list")
                        .frame(width: 46, height: 46)
                        .clipShape(circle ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous)))
                } else if kind == .genre {
                    Image(systemName: "guitars.fill")
                        .foregroundStyle(tint)
                        .frame(width: 46, height: 46)
                        .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous).fill(tint.opacity(0.15)))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(DromeTheme.rowTitle)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(DromeTheme.muted)
                    }
                }
                Spacer()
                Image(systemName: "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(tint)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(Color.clear)
        .listRowSeparatorTint(DromeTheme.divider)
    }

    private func load() async {
        defer { loading = false }
        switch kind {
        case .artist:
            guard favorites.isEmpty else { return }
            favorites = await GameLibrary.favoriteArtists(session: session, limit: 15)
        case .playlist:
            guard playlists.isEmpty else { return }
            let all = (try? await session.client.playlists(timeout: 12)) ?? []
            playlists = all.filter { ($0.songCount ?? 0) >= 5 }
        case .genre:
            guard genres.isEmpty else { return }
            let all = (try? await session.client.genres()) ?? []
            genres = all
                .filter { ($0.songCount ?? 0) >= 12 }
                .filter { !NonMusicCatalog.isBookGenre($0.value) && !NonMusicCatalog.isMeditationGenre($0.value) }
                .sorted { ($0.songCount ?? 0) > ($1.songCount ?? 0) }
        }
    }

    private func search() async {
        guard kind == .artist else { return }
        let text = query.trimmingCharacters(in: .whitespaces)
        guard text.count >= 2 else {
            found = []
            return
        }
        try? await Task.sleep(nanoseconds: 180_000_000)
        guard !Task.isCancelled else { return }
        let library = session.library
        let serverKey = session.account.serverKey
        let result = await Task.detached(priority: .userInitiated) {
            try? library.search(serverKey: serverKey, query: text, artistLimit: 25, albumLimit: 0, songLimit: 0)
        }.value
        guard !Task.isCancelled else { return }
        found = result?.artists ?? []
    }
}

private struct ArtistChoice: Identifiable {
    let id: String
    let name: String
    let art: String?
}

private struct SearchIfArtists: ViewModifier {
    var enabled: Bool
    @Binding var query: String

    func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search artists")
        } else {
            content
        }
    }
}

// MARK: - Recap

/// A challenge both sides have played: the scores side by side, and a way
/// to send yours back without replaying.
struct ChallengeRecapView: View {
    let item: ArcadeStore.ReceivedChallenge
    let palette: ArcadePalette

    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dromeAccent) private var accent
    @State private var tracks: [GameTrack]?

    var body: some View {
        sheetContent.macSheetSize(width: 560, height: 640)
    }

    @ViewBuilder
    private var sheetContent: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DromeTheme.Space.xl) {
                    if let tracks {
                        if tracks.isEmpty {
                            Text("These songs aren’t on your server anymore.")
                                .font(.headline)
                                .foregroundStyle(.white)
                                .padding(.top, 60)
                        } else if item.challenge.kind == .blindRank, let mine = item.myRanking {
                            BlindRankComparison(tracks: tracks, mine: mine, theirs: item.challenge.ranking,
                                                theirName: item.challenge.from, session: session, accent: accent)
                        } else if item.challenge.kind == .karaoke, let track = tracks.first {
                            karaokeRecap(track)
                        } else {
                            snippetRecap(tracks)
                        }
                        ArcadeButton(title: "Send yours back", symbol: "paperplane.fill", tint: accent) {
                            if let target = BoopShareTarget.challenge(reply, accent: accent, message: replyText) {
                                BoopShare.present(target)
                            }
                        }
                    } else {
                        ProgressView()
                            .padding(.top, 80)
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.vertical, DromeTheme.Space.xl)
            }
            .background(ArcadeBackdrop(accent: accent))
            .navigationTitle(item.challenge.kind == .karaoke ? "Karaoke" : item.challenge.label ?? "Challenge")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(.white)
                }
            }
        }
        .presentationBackground(DromeTheme.background)
        .preferredColorScheme(.dark)
        .task {
            guard tracks == nil else { return }
            tracks = await GameLibrary.resolve(item.challenge.rounds, session: session)
        }
    }

    private var reply: GameChallenge {
        GameChallenge(
            kind: item.challenge.kind,
            rounds: item.challenge.rounds,
            from: session.account.username,
            server: GameChallenge.serverFingerprint(session.account.serverKey),
            points: item.myPoints ?? [],
            steps: item.mySteps ?? [],
            ranking: item.myRanking ?? [],
            choices: item.challenge.choices,
            label: item.challenge.label,
            karaoke: item.challenge.karaoke)
    }

    private var replyText: String {
        switch item.challenge.kind {
        case .snippet:
            return "I got \(item.myTotal.formatted()) on your Boop Snippet. Here’s my run."
        case .blindRank:
            return "Here’s how I ranked your five in Boop Blind Rank."
        case .karaoke:
            let score = (Double(item.myTotal) / 100).formatted(.number.precision(.fractionLength(2)))
            return "I scored \(score) singing \(item.challenge.karaoke?.title ?? "your song") in Boop Karaoke."
        }
    }

    private func karaokeRecap(_ track: GameTrack) -> some View {
        let mine = item.myTotal
        let theirs = item.challenge.total
        let format: (Int) -> String = { (Double($0) / 100).formatted(.number.precision(.fractionLength(2))) }
        return VStack(spacing: DromeTheme.Space.lg) {
            RemoteImage(url: session.artworkURL(id: track.coverArt, size: 400))
                .frame(width: 150, height: 150)
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous))
            VStack(spacing: 2) {
                Text(track.title)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                Text([track.artist, item.challenge.label].compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
            }
            HStack(alignment: .top) {
                VStack(spacing: 4) {
                    Text("You").font(.subheadline.weight(.semibold)).foregroundStyle(DromeTheme.muted)
                    Text(format(mine))
                        .font(ArcadeStyle.numerals(40))
                        .foregroundStyle(mine >= theirs ? .white : .white.opacity(0.6))
                }
                .frame(maxWidth: .infinity)
                Text("vs")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DromeTheme.muted)
                    .padding(.top, 26)
                VStack(spacing: 4) {
                    Text(item.challenge.from).font(.subheadline.weight(.semibold)).foregroundStyle(DromeTheme.muted)
                        .lineLimit(1)
                    Text(format(theirs))
                        .font(ArcadeStyle.numerals(40))
                        .foregroundStyle(theirs >= mine ? .white : .white.opacity(0.6))
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func snippetRecap(_ tracks: [GameTrack]) -> some View {
        let mine = item.myTotal
        let theirs = item.challenge.total
        let myPoints = item.myPoints ?? []
        let mySteps = item.mySteps ?? []
        return VStack(spacing: DromeTheme.Space.lg) {
            HStack(alignment: .top) {
                total("You", mine, winner: mine >= theirs)
                Text("vs")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DromeTheme.muted)
                    .padding(.top, 26)
                total(item.challenge.from, theirs, winner: theirs >= mine)
            }
            VStack(spacing: 0) {
                ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                    HStack(spacing: 10) {
                        RemoteImage(url: session.artworkURL(id: track.coverArt, size: 120))
                            .frame(width: 40, height: 40)
                            .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(track.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(track.artist)
                                .font(.caption)
                                .foregroundStyle(DromeTheme.muted)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 6)
                        cell(points: myPoints, steps: mySteps, index: index)
                        cell(points: item.challenge.points, steps: item.challenge.steps, index: index)
                    }
                    .padding(.vertical, 8)
                    if index < tracks.count - 1 {
                        Divider().overlay(DromeTheme.divider)
                    }
                }
            }
            .padding(.horizontal, 14)
            .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous).fill(Color.white.opacity(0.05)))
        }
    }

    private func total(_ name: String, _ score: Int, winner: Bool) -> some View {
        VStack(spacing: 4) {
            Text(name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(DromeTheme.muted)
                .lineLimit(1)
            ArcadeScore(value: score, size: 40)
                .foregroundStyle(winner ? .white : .white.opacity(0.6))
        }
        .frame(maxWidth: .infinity)
    }

    private func cell(points: [Int], steps: [Int], index: Int) -> some View {
        let step = steps.indices.contains(index) ? steps[index] : -1
        let value = points.indices.contains(index) ? points[index] : 0
        return VStack(spacing: 2) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(StepGlyph.color(step))
                .frame(width: 16, height: 16)
            Text(value.formatted())
                .font(.caption2.monospacedDigit())
                .foregroundStyle(DromeTheme.muted)
        }
        .frame(width: 52)
    }
}
#endif
