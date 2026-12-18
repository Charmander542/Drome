#if os(iOS) || os(macOS)
import SwiftUI

enum SnippetMode: Equatable {
    case daily(number: Int)
    case quick(GameSource)
    case challenge(ArcadeStore.ReceivedChallenge)
    /// One phone, everyone around it.
    case party(names: [String])
}

// MARK: - Model

@MainActor
final class SnippetGameModel: ObservableObject {
    enum Phase: Equatable {
        case loading
        case unavailable(String)
        /// Round card up; tap to hear the clip.
        case ready
        case listening
        case revealed
        case finished
    }

    struct Outcome: Equatable {
        var correct: Bool
        var points: Int
        /// Reveal step used, -1 for a miss.
        var step: Int
        var answer: String?
        /// Party: who got it.
        var player: Int?
    }

    struct Suggestion: Identifiable, Equatable {
        var id: String
        var title: String
        var subtitle: String
    }

    let mode: SnippetMode
    let clips: GameClipPlayer
    let session: AppSession
    private let stopOtherAudio: () -> Void

    @Published var useChoices: Bool
    @Published private(set) var rounds: [SnippetRound] = []
    @Published private(set) var index = 0
    @Published private(set) var phase: Phase = .loading
    @Published private(set) var step = 0
    @Published private(set) var streak = 0
    @Published private(set) var bestStreak = 0
    @Published private(set) var points: [Int] = []
    @Published private(set) var steps: [Int] = []
    @Published private(set) var outcome: Outcome?
    @Published private(set) var wrongIDs: Set<String> = []
    @Published private(set) var lastWrongGuess: String?
    @Published var typed = ""
    @Published private(set) var suggestions: [Suggestion] = []
    @Published var yearGuess: Double = 2005
    @Published private(set) var party: PartyScoreboard?
    @Published private(set) var buzzer: Int?
    @Published private(set) var xpEarned = 0

    private var searchTask: Task<Void, Never>?
    private var didFinish = false

    init(mode: SnippetMode, session: AppSession, useChoices: Bool, stopOtherAudio: @escaping () -> Void) {
        self.mode = mode
        self.session = session
        self.stopOtherAudio = stopOtherAudio
        let client = session.client
        clips = GameClipPlayer(streamURL: { client.streamURL(songId: $0) })
        switch mode {
        case .challenge(let item):
            self.useChoices = item.challenge.choices
        case .party(let names):
            self.useChoices = true
            party = PartyScoreboard(names: names)
        default:
            self.useChoices = useChoices
        }
    }

    var current: SnippetRound? {
        rounds.indices.contains(index) ? rounds[index] : nil
    }

    var total: Int { points.reduce(0, +) }

    var ladder: [Double] { current?.kind.ladder ?? SnippetScoring.ladder }

    var isLastStep: Bool { step >= ladder.count - 1 }

    var isParty: Bool { party != nil }

    var isDaily: Bool {
        if case .daily = mode { return true }
        return false
    }

    var challengeItem: ArcadeStore.ReceivedChallenge? {
        if case .challenge(let item) = mode { return item }
        return nil
    }

    var title: String {
        switch mode {
        case .daily(let number): return "Daily · \(GameRandom.dailyLabel(number: number))"
        case .quick(let source): return source.title
        case .challenge(let item): return "\(item.challenge.from)’s challenge"
        case .party: return "Party"
        }
    }

    /// What the game was, for challenge links and the inbox.
    var sourceLabel: String {
        switch mode {
        case .daily(let number): return "Daily · \(GameRandom.dailyLabel(number: number))"
        case .quick(let source): return source.title
        case .challenge(let item): return item.challenge.label ?? "Snippet"
        case .party: return "Party"
        }
    }

    /// The next clip length, for "Skip +1s" style labels.
    var nextExtra: Double? {
        guard !isLastStep else { return nil }
        return ladder[step + 1] - ladder[step]
    }

    // MARK: Setup

    func load() async {
        guard phase == .loading, rounds.isEmpty else { return }
        stopOtherAudio()
        var built: [SnippetRound] = []
        switch mode {
        case .daily:
            let seed = GameRandom.dailySeed(serverKey: session.account.serverKey, date: Date())
            let pool = await GameLibrary.dailyCandidates(session: session, seed: seed)
            built = GameLibrary.snippetRounds(
                candidates: pool, choicePool: pool, plan: SnippetScoring.dailyPlan,
                seed: seed, mix: .anything, neutralRarity: true)
        case .quick(let source):
            let pool = await GameLibrary.candidates(for: source, session: session)
            let oneArtist: Bool = {
                switch source {
                case .artist, .album: return true
                default: return Set(pool.map { GameDeck.artistKey($0.artist) }).count <= 2
                }
            }()
            let choicePool = oneArtist ? pool : await GameLibrary.padForChoices(pool, session: session)
            var plan = SnippetScoring.quickPlan(count: 7, hasYears: pool.contains { $0.year != nil })
            if oneArtist { plan = plan.map { $0 == .artist ? .hook : $0 } }
            built = GameLibrary.snippetRounds(
                candidates: pool, choicePool: choicePool, plan: plan,
                seed: UInt64.random(in: 1...UInt64.max), mix: source.mix,
                neutralRarity: false, sameArtist: oneArtist)
        case .challenge(let item):
            built = await GameLibrary.snippetRounds(challenge: item.challenge, session: session)
            if built.isEmpty {
                phase = .unavailable("These songs aren’t on your server, so this challenge can’t play here.")
                return
            }
        case .party:
            let pool = await GameLibrary.personalCandidates(session: session)
            let choicePool = await GameLibrary.padForChoices(pool, session: session)
            var plan = Array(repeating: SnippetRoundKind.hook, count: 8)
            plan[0] = .intro
            plan[4] = .artist
            built = GameLibrary.snippetRounds(
                candidates: pool, choicePool: choicePool, plan: plan,
                seed: UInt64.random(in: 1...UInt64.max), mix: .myMix, neutralRarity: true)
        }
        guard built.count >= 3 else {
            phase = .unavailable("Not enough songs to build a game yet. Play some music and come back.")
            return
        }
        rounds = built
        clips.prepare(rounds.prefix(2).map(\.track))
        phase = .ready
    }

    // MARK: Playing

    func playClip() {
        guard let round = current else { return }
        if phase == .ready { phase = .listening }
        guard phase == .listening else { return }
        clips.play(round.track, length: ladder[min(step, ladder.count - 1)])
        if rounds.indices.contains(index + 1) {
            clips.prepare([rounds[index + 1].track])
        }
    }

    /// More audio, fewer points.
    func skip() {
        guard phase == .listening, let round = current else { return }
        if isLastStep || round.kind == .flash || round.kind == .year {
            reveal()
            return
        }
        step += 1
        playClip()
    }

    func guess(_ choice: GameTrack) {
        guard phase == .listening, let round = current, !isParty else { return }
        if isRight(choice, for: round) {
            win(answer: round.kind.answersArtist ? choice.artist : choice.title)
        } else {
            miss(choiceID: choice.id, guess: nil)
        }
    }

    func updateSuggestions() {
        searchTask?.cancel()
        let query = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 2, let round = current else {
            suggestions = []
            return
        }
        let library = session.library
        let serverKey = session.account.serverKey
        let artistMode = round.kind.answersArtist
        searchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) {
                try? library.search(serverKey: serverKey, query: query,
                                    artistLimit: artistMode ? 6 : 0, albumLimit: 0,
                                    songLimit: artistMode ? 0 : 10)
            }.value
            guard !Task.isCancelled, let self else { return }
            var seen = Set<String>()
            if artistMode {
                self.suggestions = (result?.artist ?? []).compactMap { artist in
                    seen.insert(GameDeck.artistKey(artist.name)).inserted
                        ? Suggestion(id: artist.id, title: artist.name, subtitle: "Artist") : nil
                }
            } else {
                self.suggestions = (result?.song ?? []).compactMap { song in
                    let key = PopularTracks.titleKey(song.title) + "|" + GameDeck.artistKey(song.displayArtist)
                    return seen.insert(key).inserted
                        ? Suggestion(id: song.id, title: song.title, subtitle: song.displayArtist) : nil
                }
                .prefix(6).map { $0 }
            }
        }
    }

    /// A typed answer, or a tapped suggestion.
    func submit(_ suggestion: Suggestion? = nil) {
        guard phase == .listening, let round = current else { return }
        let text = (suggestion?.title ?? typed).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let right: Bool
        if round.kind.answersArtist {
            right = GameAnswer.artistMatches(text, round.track.artist)
        } else {
            right = suggestion?.id == round.track.id || GameAnswer.titleMatches(text, round.track.title)
        }
        typed = ""
        suggestions = []
        if right {
            win(answer: text)
        } else {
            miss(choiceID: nil, guess: text)
        }
    }

    func submitYear() {
        guard phase == .listening, let round = current, let year = round.track.year else { return }
        let guess = Int(yearGuess.rounded())
        let verdict = YearVerdict(guess: guess, actual: year)
        let earned = SnippetScoring.yearPoints(guess: guess, actual: year, rarity: isDaily ? nil : round.track.rarity)
        if verdict.off <= SnippetScoring.yearClose {
            streak += 1
            bestStreak = max(bestStreak, streak)
        } else {
            streak = 0
        }
        ArcadeStyle.haptic(earned > 0 ? .success : .warning)
        finishRound(correct: earned > 0, points: earned, step: verdict.step, answer: "\(guess)", player: nil)
    }

    // MARK: Party

    func buzz(_ player: Int) {
        guard let board = party, phase == .listening, buzzer == nil, board.canBuzz(player) else { return }
        clips.stop()
        ArcadeStyle.tap()
        buzzer = player
    }

    func partyGuess(_ choice: GameTrack) {
        guard let player = buzzer, var board = party, let round = current, phase == .listening else { return }
        if isRight(choice, for: round) {
            let earned = SnippetScoring.points(kind: round.kind, step: step, rarity: .heavyRotation,
                                               streak: 1, choices: true)
            board.answered(player, correct: true, points: earned)
            party = board
            buzzer = nil
            ArcadeStyle.haptic(.success)
            finishRound(correct: true, points: earned, step: step,
                        answer: round.kind.answersArtist ? choice.artist : choice.title, player: player)
        } else {
            board.answered(player, correct: false, points: 0)
            party = board
            buzzer = nil
            wrongIDs.insert(choice.id)
            ArcadeStyle.haptic(.error)
            if board.everyoneLockedOut || round.choices.filter({ !wrongIDs.contains($0.id) }).count <= 1 {
                reveal()
            } else if !isLastStep {
                step += 1
                playClip()
            }
        }
    }

    // MARK: Rounds

    func next() {
        guard phase == .revealed else { return }
        clips.stop()
        guard index + 1 < rounds.count else {
            finish()
            return
        }
        index += 1
        step = 0
        wrongIDs = []
        lastWrongGuess = nil
        typed = ""
        suggestions = []
        outcome = nil
        buzzer = nil
        party?.nextRound()
        yearGuess = 2005
        phase = .ready
        if rounds.indices.contains(index + 1) {
            clips.prepare([rounds[index + 1].track])
        }
    }

    func leave() {
        searchTask?.cancel()
        clips.reset()
    }

    private func isRight(_ choice: GameTrack, for round: SnippetRound) -> Bool {
        if round.kind.answersArtist {
            return GameDeck.artistKey(choice.artist) == GameDeck.artistKey(round.track.artist)
        }
        return choice.id == round.track.id
            || PopularTracks.titleKey(choice.title) == PopularTracks.titleKey(round.track.title)
    }

    private func win(answer: String?) {
        guard let round = current else { return }
        streak += 1
        bestStreak = max(bestStreak, streak)
        let earned = SnippetScoring.points(kind: round.kind, step: step, rarity: round.track.rarity,
                                           streak: streak, choices: useChoices)
        ArcadeStyle.haptic(.success)
        finishRound(correct: true, points: earned, step: step, answer: answer, player: nil)
    }

    private func miss(choiceID: String?, guess: String?) {
        guard let round = current else { return }
        ArcadeStyle.haptic(.error)
        if let choiceID { wrongIDs.insert(choiceID) }
        lastWrongGuess = guess
        let onlyAnswerLeft = useChoices && round.choices.filter { !wrongIDs.contains($0.id) }.count <= 1
        if isLastStep || round.kind == .flash || onlyAnswerLeft {
            reveal(answer: guess)
            return
        }
        step += 1
        playClip()
    }

    private func reveal(answer: String? = nil) {
        streak = 0
        ArcadeStyle.haptic(.warning)
        finishRound(correct: false, points: 0, step: -1, answer: answer, player: nil)
    }

    private func finishRound(correct: Bool, points earned: Int, step used: Int, answer: String?, player: Int?) {
        guard let round = current else { return }
        points.append(earned)
        steps.append(used)
        outcome = Outcome(correct: correct, points: earned, step: used, answer: answer, player: player)
        phase = .revealed
        // The reward: hear it properly.
        clips.play(round.track, length: 14)
    }

    private func finish() {
        guard !didFinish else { return }
        didFinish = true
        clips.reset()
        let store = ArcadeStore.shared
        switch mode {
        case .daily(let number):
            xpEarned = store.recordSnippet(points: points, steps: steps, daily: number)
        case .quick:
            xpEarned = store.recordSnippet(points: points, steps: steps, daily: nil)
        case .challenge(let item):
            xpEarned = store.recordSnippet(points: points, steps: steps, daily: nil)
            store.completeSnippet(challengeID: item.id, points: points, steps: steps)
        case .party:
            xpEarned = 0
        }
        if !isParty { store.rememberPlayed(makeChallenge()) }
        phase = .finished
    }

    // MARK: Sharing

    func makeChallenge() -> GameChallenge {
        GameChallenge(
            kind: .snippet,
            rounds: rounds.map {
                GameChallenge.Round(id: $0.track.id, t: Int(($0.track.clipStart * 10).rounded()),
                                    kind: $0.kind, rarity: $0.track.rarity)
            },
            from: session.account.username,
            server: GameChallenge.serverFingerprint(session.account.serverKey),
            points: points, steps: steps, choices: useChoices, label: sourceLabel)
    }

    var resultText: String {
        let grid = steps.map(StepGlyph.emoji).joined()
        return "Boop Snippet · \(title)\n\(total.formatted()) pts \(grid)"
    }
}

// MARK: - View

struct SnippetGameView: View {
    @StateObject private var model: SnippetGameModel
    var onPlayAgain: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dromeAccent) private var accent
    @FocusState private var typing: Bool

    init(mode: SnippetMode, session: AppSession, useChoices: Bool,
         stopOtherAudio: @escaping () -> Void, onPlayAgain: (() -> Void)? = nil) {
        _model = StateObject(wrappedValue: SnippetGameModel(
            mode: mode, session: session, useChoices: useChoices, stopOtherAudio: stopOtherAudio))
        self.onPlayAgain = onPlayAgain
    }

    var body: some View {
        ZStack {
            ArcadeBackdrop(accent: accent)
            switch model.phase {
            case .loading:
                ArcadeLoading(title: model.title, accent: accent) { close() }
            case .unavailable(let message):
                ArcadeUnavailable(message: message, accent: accent) { close() }
            case .finished:
                SnippetResultsView(model: model, accent: accent, onClose: close, onPlayAgain: onPlayAgain.map { again -> () -> Void in { model.leave(); again() } })
            default:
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
        VStack(spacing: 0) {
            topBar
            roundDots
                .padding(.top, 10)
            Spacer(minLength: 12)
            stage
            Spacer(minLength: 12)
            answerArea
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.bottom, 12)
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
                Text(model.isParty ? "PARTY" : "SNIPPET")
                    .font(ArcadeStyle.label(11))
                    .foregroundStyle(accent)
                Text(model.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            Spacer()
            if !model.isParty {
                VStack(alignment: .trailing, spacing: 0) {
                    ArcadeScore(value: model.total, size: 30)
                        .foregroundStyle(.white)
                    if model.streak >= 2 {
                        Label("\(model.streak) streak", systemImage: "flame.fill")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(ArcadeStyle.gold)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .animation(.spring(response: 0.35, dampingFraction: 0.7), value: model.streak)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Score \(model.total)")
            }
        }
        .padding(.horizontal, DromeTheme.Space.screen)
        .padding(.top, 8)
    }

    private var roundDots: some View {
        HStack(spacing: 6) {
            ForEach(model.rounds.indices, id: \.self) { index in
                let done = index < model.steps.count
                Capsule()
                    .fill(done ? StepGlyph.color(model.steps[index]) : Color.white.opacity(index == model.index ? 0.9 : 0.15))
                    .frame(width: index == model.index ? 22 : 10, height: 6)
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: model.index)
        .accessibilityElement()
        .accessibilityLabel("Round \(model.index + 1) of \(model.rounds.count)")
    }

    @ViewBuilder
    private var stage: some View {
        if let round = model.current {
            VStack(spacing: 18) {
                if model.phase == .revealed {
                    revealCard(round)
                        .transition(.scale(scale: 0.9).combined(with: .opacity))
                } else {
                    ClipObserver(clips: model.clips) { clips in
                        BoopBars(active: clips.state == .playing, color: accent, height: 110)
                    }
                    .padding(.vertical, 8)
                    VStack(spacing: 6) {
                        Text(round.kind.title.uppercased())
                            .font(ArcadeStyle.display(24))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                        Text(model.phase == .ready ? "Round \(model.index + 1) · \(round.kind.prompt)" : round.kind.prompt)
                            .font(.subheadline)
                            .foregroundStyle(DromeTheme.muted)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, DromeTheme.Space.xl)
                    if round.kind != .year {
                        ClipObserver(clips: model.clips) { clips in
                            RevealLadder(lengths: round.kind.ladder, step: model.step,
                                         elapsed: clips.elapsed,
                                         playing: clips.state == .playing, tint: accent)
                        }
                        .padding(.horizontal, DromeTheme.Space.xl)
                    }
                    ClipObserver(clips: model.clips) { clips in
                        if clips.state == .failed {
                            Label("That clip won’t load. Try again or skip it.", systemImage: "wifi.exclamationmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.orange)
                        } else if let wrong = model.lastWrongGuess, model.phase == .listening {
                            Text("Not “\(wrong)”")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(ArcadeStyle.wrong)
                                .transition(.opacity)
                        }
                    }
                }
            }
            .animation(.spring(response: 0.45, dampingFraction: 0.82), value: model.phase)
        }
    }

    /// The year guess, when this is a Year drop round that got one.
    private func yearVerdict(_ round: SnippetRound) -> YearVerdict? {
        guard round.kind == .year, let actual = round.track.year,
              let guess = model.outcome?.answer.flatMap({ Int($0) }) else { return nil }
        return YearVerdict(guess: guess, actual: actual)
    }

    private func revealCard(_ round: SnippetRound) -> some View {
        let verdict = yearVerdict(round)
        return VStack(spacing: 14) {
            // Smaller on a year reveal to leave room for its timeline.
            CoverReveal(url: model.session.artworkURL(id: round.track.coverArt, size: 500),
                        revealed: true, side: verdict == nil ? 190 : 150)
            VStack(spacing: 4) {
                Text(round.track.title)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                // The timeline shows the year big; don't repeat it here.
                Text([round.track.artist, verdict == nil ? round.track.year.map(String.init) : nil]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(1)
            }
            .padding(.horizontal, DromeTheme.Space.xl)
            if let verdict, let outcome = model.outcome {
                YearVerdictView(verdict: verdict, points: outcome.points)
                    .padding(.horizontal, DromeTheme.Space.screen)
                if !model.isDaily, !model.isParty, round.track.rarity != .heavyRotation || outcome.correct {
                    RarityTag(rarity: round.track.rarity)
                }
            } else if let outcome = model.outcome {
                HStack(spacing: 10) {
                    if outcome.correct {
                        Text("+\(outcome.points.formatted())")
                            .font(ArcadeStyle.numerals(34))
                            .foregroundStyle(ArcadeStyle.right)
                        if let player = outcome.player, let name = model.party?.players.first(where: { $0.id == player })?.name {
                            Text(name)
                                .font(.headline)
                                .foregroundStyle(.white)
                        } else if outcome.step >= 0, round.kind != .year {
                            Text("in \(RevealLadder.label(round.kind.ladder[min(outcome.step, round.kind.ladder.count - 1)]))")
                                .font(.headline)
                                .foregroundStyle(.white.opacity(0.8))
                        }
                    } else {
                        Text(round.kind == .year && outcome.answer != nil ? "You said \(outcome.answer ?? "")" : "Missed it")
                            .font(.headline)
                            .foregroundStyle(ArcadeStyle.wrong)
                    }
                }
                if !model.isDaily, !model.isParty, round.track.rarity != .heavyRotation || outcome.correct {
                    RarityTag(rarity: round.track.rarity)
                }
            }
        }
    }

    // MARK: Answers

    @ViewBuilder
    private var answerArea: some View {
        if let round = model.current {
            switch model.phase {
            case .ready:
                VStack(spacing: 10) {
                    ClipObserver(clips: model.clips) { clips in
                        ArcadeButton(title: clips.state == .failed ? "Try again" : "Play clip",
                                     symbol: "play.fill", tint: accent) {
                            model.playClip()
                        }
                    }
                    if model.isParty, let board = model.party {
                        PartyScoreRow(board: board, accent: accent)
                    }
                }
            case .listening:
                if round.kind == .year {
                    yearPicker(round)
                } else if model.isParty {
                    partyAnswers(round)
                } else if model.useChoices {
                    choiceGrid(round, enabled: true, onPick: model.guess)
                } else {
                    typedAnswer(round)
                }
            case .revealed:
                VStack(spacing: 10) {
                    if model.isParty, let board = model.party {
                        PartyScoreRow(board: board, accent: accent)
                    }
                    ArcadeButton(title: model.index + 1 < model.rounds.count ? "Next" : "See results",
                                 symbol: "arrow.right", tint: accent) {
                        model.next()
                    }
                }
            default:
                EmptyView()
            }
        }
    }

    private func choiceGrid(_ round: SnippetRound, enabled: Bool, onPick: @escaping (GameTrack) -> Void) -> some View {
        VStack(spacing: 10) {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(round.choices) { choice in
                    let wrong = model.wrongIDs.contains(choice.id)
                    GameChoiceButton(
                        title: round.kind.answersArtist ? choice.artist : choice.title,
                        subtitle: round.kind.answersArtist ? nil : choice.artist,
                        mark: wrong ? .wrong : (enabled ? .none : .dimmed),
                        tint: accent
                    ) {
                        onPick(choice)
                    }
                }
            }
            if !model.isParty {
                skipRow(round)
            }
        }
    }

    private func skipRow(_ round: SnippetRound) -> some View {
        HStack(spacing: 10) {
            Button {
                model.playClip()
            } label: {
                Label("Replay", systemImage: "arrow.counterclockwise")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .frame(height: 40)
                    .background(Capsule().fill(Color.white.opacity(0.1)))
            }
            Spacer()
            Button {
                model.skip()
            } label: {
                Text(model.nextExtra.map { "Skip · +\(RevealLadder.label($0))" } ?? "Give up")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .frame(height: 40)
                    .background(Capsule().fill(Color.white.opacity(0.1)))
            }
        }
    }

    private func typedAnswer(_ round: SnippetRound) -> some View {
        VStack(spacing: 10) {
            if !model.suggestions.isEmpty {
                VStack(spacing: 0) {
                    ForEach(model.suggestions) { suggestion in
                        Button {
                            model.submit(suggestion)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(suggestion.title)
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    Text(suggestion.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(DromeTheme.muted)
                                        .lineLimit(1)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if suggestion.id != model.suggestions.last?.id {
                            Divider().overlay(DromeTheme.divider)
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous).fill(DromeTheme.elevated2))
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(DromeTheme.muted)
                TextField(round.kind.answersArtist ? "Type the artist" : "Type the song", text: $model.typed)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($typing)
                    .onSubmit { model.submit() }
                    .foregroundStyle(.white)
                if !model.typed.isEmpty {
                    Button {
                        model.submit()
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.title2)
                            .foregroundStyle(accent)
                    }
                    .accessibilityLabel("Answer")
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 52)
            .background(Capsule().fill(Color.white.opacity(0.1)))
            skipRow(round)
        }
        .onChange(of: model.typed) { _, _ in model.updateSuggestions() }
        .animation(.easeOut(duration: 0.18), value: model.suggestions)
    }

    private func yearPicker(_ round: SnippetRound) -> some View {
        VStack(spacing: 14) {
            Text(String(Int(model.yearGuess.rounded())))
                .font(ArcadeStyle.numerals(64))
                .foregroundStyle(.white)
                .monospacedDigit()
                .contentTransition(.numericText(value: model.yearGuess.rounded()))
                .animation(.snappy, value: Int(model.yearGuess.rounded()))
            Slider(value: $model.yearGuess, in: 1920...Double(Calendar.current.component(.year, from: Date())), step: 1)
                .tint(accent)
                .accessibilityLabel("Year")
                .accessibilityValue(String(Int(model.yearGuess.rounded())))
            Text("The closer, the more points. Anything within \(SnippetScoring.yearBand) years scores.")
                .font(.caption)
                .foregroundStyle(DromeTheme.muted)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button {
                    model.playClip()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .frame(width: 54, height: 54)
                        .background(Circle().fill(Color.white.opacity(0.1)))
                }
                .accessibilityLabel("Replay")
                ArcadeButton(title: "Lock it in", symbol: "lock.fill", tint: accent) {
                    model.submitYear()
                }
            }
            if !model.isParty {
                Button("Give up") { model.skip() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DromeTheme.muted)
                    .padding(.top, 2)
            }
        }
    }

    private func partyAnswers(_ round: SnippetRound) -> some View {
        VStack(spacing: 12) {
            if let player = model.buzzer, let board = model.party,
               let name = board.players.first(where: { $0.id == player })?.name {
                Text("\(name), pick one")
                    .font(.headline)
                    .foregroundStyle(PartyColors.color(player))
                choiceGrid(round, enabled: true, onPick: model.partyGuess)
            } else {
                choiceGrid(round, enabled: false, onPick: { _ in })
                    .allowsHitTesting(false)
                if let board = model.party {
                    PartyBuzzers(board: board) { model.buzz($0) }
                }
                HStack {
                    Button("Replay") { model.playClip() }
                    Spacer()
                    Button(model.isLastStep ? "Reveal" : "Longer clip") { model.skip() }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(0.8))
            }
        }
    }
}

// MARK: - Year drop reveal

/// How far a year guess landed: the miss in words and points, then both
/// years on a timeline with the scoring bands, so close and far read at a
/// glance.
struct YearVerdictView: View {
    let verdict: YearVerdict
    let points: Int

    @State private var drawn = false

    static func color(_ tier: YearVerdict.Tier) -> Color {
        switch tier {
        case .exact: return StepGlyph.color(0)
        case .close: return StepGlyph.color(1)
        case .near: return StepGlyph.color(3)
        case .far: return ArcadeStyle.wrong
        }
    }

    var body: some View {
        let color = Self.color(verdict.tier)
        VStack(spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verdict.headline.uppercased())
                        .font(ArcadeStyle.display(24))
                        .foregroundStyle(color)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text(verdict.detail)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Spacer(minLength: 0)
                Text("+\(points.formatted())")
                    .font(ArcadeStyle.numerals(32))
                    .foregroundStyle(points > 0 ? ArcadeStyle.right : DromeTheme.muted)
            }
            YearTimeline(verdict: verdict, color: color, drawn: drawn)
                .frame(height: 68)
            legend
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .onAppear {
            withAnimation(.spring(response: 0.7, dampingFraction: 0.85).delay(0.2)) { drawn = true }
        }
    }

    /// The bands, with the one this guess landed in lit up.
    private var legend: some View {
        HStack(spacing: 12) {
            legendItem("Exact", tier: .exact)
            legendItem("1–\(SnippetScoring.yearClose) off", tier: .close)
            legendItem("\(SnippetScoring.yearClose + 1)–\(SnippetScoring.yearBand) off", tier: .near)
            legendItem("\(SnippetScoring.yearBand + 1)+ off", tier: .far)
        }
        .frame(maxWidth: .infinity)
    }

    private func legendItem(_ title: String, tier: YearVerdict.Tier) -> some View {
        let hit = verdict.tier == tier
        return HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(Self.color(tier))
                .frame(width: 8, height: 8)
            Text(title)
                .font(.caption2.weight(hit ? .heavy : .medium))
                .foregroundStyle(hit ? .white : DromeTheme.muted)
                .lineLimit(1)
        }
        .opacity(hit ? 1 : 0.7)
    }

    private var accessibilityText: String {
        let when = verdict.off == 0 ? "" : " It came out in \(verdict.actual)."
        return "\(verdict.headline). You said \(verdict.guess).\(when) \(points) points."
    }
}

/// A stretch of years: the real year's ±close and ±band zones shaded on the
/// track, a bar from the guess to the real year, and both years labelled.
private struct YearTimeline: View {
    let verdict: YearVerdict
    let color: Color
    /// Grows the bar from the guess to the real year.
    let drawn: Bool

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let trackY: CGFloat = 34
            let guessX = x(verdict.guess, width)
            let actualX = x(verdict.actual, width)
            let gap = abs(actualX - guessX) * (drawn ? 1 : 0)
            let barX = verdict.guess <= verdict.actual ? guessX + gap / 2 : guessX - gap / 2
            let edgeWidth: CGFloat = 30
            let actualHalf: CGFloat = 24

            ZStack(alignment: .topLeading) {
                Capsule()
                    .fill(Color.white.opacity(0.12))
                    .frame(width: width, height: 10)
                    .position(x: width / 2, y: trackY)
                zone(verdict.actual - SnippetScoring.yearBand, verdict.actual + SnippetScoring.yearBand,
                     color: YearVerdictView.color(.near).opacity(0.4), width: width, y: trackY)
                zone(verdict.actual - SnippetScoring.yearClose, verdict.actual + SnippetScoring.yearClose,
                     color: YearVerdictView.color(.close).opacity(0.75), width: width, y: trackY)

                Capsule()
                    .fill(color)
                    .frame(width: gap, height: 4)
                    .position(x: barX, y: trackY)

                // The window's ends, unless the real year's label is in the way.
                if actualX - actualHalf > edgeWidth + 6 {
                    edgeLabel(verdict.window.lowerBound)
                        .position(x: edgeWidth / 2, y: 11)
                }
                if width - actualX - actualHalf > edgeWidth + 6 {
                    edgeLabel(verdict.window.upperBound)
                        .position(x: width - edgeWidth / 2, y: 11)
                }

                // The real year: a white stop on the track, labelled above.
                Text(String(verdict.actual))
                    .font(ArcadeStyle.numerals(18))
                    .foregroundStyle(.white)
                    .fixedSize()
                    .position(x: clamp(actualX, half: actualHalf, width: width), y: 11)
                Circle()
                    .fill(Color.white)
                    .overlay(Circle().stroke(Color.black.opacity(0.35), lineWidth: 2))
                    .frame(width: 16, height: 16)
                    .scaleEffect(drawn ? 1 : 0.2)
                    .opacity(drawn ? 1 : 0)
                    .position(x: actualX, y: trackY)

                // The guess: a coloured pin under the track.
                Image(systemName: "triangle.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(color)
                    .position(x: guessX, y: trackY + 12)
                Text("YOU \(String(verdict.guess))")
                    .font(.caption.weight(.heavy).monospacedDigit())
                    .foregroundStyle(color)
                    .fixedSize()
                    .position(x: clamp(guessX, half: 34, width: width), y: trackY + 25)
            }
        }
    }

    private func x(_ year: Int, _ width: CGFloat) -> CGFloat {
        CGFloat(verdict.position(of: year)) * width
    }

    private func clamp(_ x: CGFloat, half: CGFloat, width: CGFloat) -> CGFloat {
        min(max(x, half), max(half, width - half))
    }

    private func zone(_ from: Int, _ to: Int, color: Color, width: CGFloat, y: CGFloat) -> some View {
        let left = x(from, width)
        let right = x(to, width)
        return Capsule()
            .fill(color)
            .frame(width: max(0, right - left), height: 10)
            .position(x: (left + right) / 2, y: y)
    }

    private func edgeLabel(_ year: Int) -> some View {
        Text(String(year))
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(DromeTheme.muted)
            .fixedSize()
    }
}

// MARK: - Party pieces

enum PartyColors {
    static let all: [Color] = [
        Color(red: 1.0, green: 0.42, blue: 0.42),
        Color(red: 0.36, green: 0.72, blue: 1.0),
        Color(red: 0.42, green: 0.9, blue: 0.55),
        Color(red: 1.0, green: 0.78, blue: 0.3),
    ]

    static func color(_ player: Int) -> Color {
        all[player % all.count]
    }
}

struct PartyBuzzers: View {
    var board: PartyScoreboard
    var onBuzz: (Int) -> Void

    var body: some View {
        HStack(spacing: 10) {
            ForEach(board.players) { player in
                let locked = !board.canBuzz(player.id)
                Button {
                    onBuzz(player.id)
                } label: {
                    VStack(spacing: 2) {
                        Text(locked ? "OUT" : "BUZZ")
                            .font(ArcadeStyle.display(16))
                        Text(player.name)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.black.opacity(locked ? 0.4 : 0.85))
                    .frame(maxWidth: .infinity, minHeight: 76)
                    .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous)
                        .fill(PartyColors.color(player.id).opacity(locked ? 0.3 : 1)))
                }
                .buttonStyle(ArcadePressStyle())
                .disabled(locked)
                .accessibilityLabel("\(player.name) buzz")
            }
        }
    }
}

struct PartyScoreRow: View {
    var board: PartyScoreboard
    var accent: Color

    var body: some View {
        HStack(spacing: 8) {
            ForEach(board.players) { player in
                VStack(spacing: 2) {
                    Text(player.name)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(PartyColors.color(player.id))
                        .lineLimit(1)
                    ArcadeScore(value: player.score, size: 22)
                        .foregroundStyle(.white)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous).fill(Color.white.opacity(0.06)))
            }
        }
    }
}

// MARK: - Results

/// Fits on one screen: score, a cover grid of the rounds, then actions.
/// Scrolls only when it can't fit (small phones, big text).
struct SnippetResultsView: View {
    @ObservedObject var model: SnippetGameModel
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
            if let board = model.party {
                podium(board)
                    .padding(.top, 18)
            } else if let item = model.challengeItem {
                versus(item)
                    .padding(.top, 18)
            }
            roundGrid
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
            Text(model.title.uppercased())
                .font(ArcadeStyle.label(12))
                .foregroundStyle(accent)
                .lineLimit(1)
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
            if model.isParty {
                Text("PARTY OVER")
                    .font(ArcadeStyle.display(30))
                    .foregroundStyle(.white)
            } else {
                ArcadeScore(value: model.total, size: 60)
                    .foregroundStyle(.white)
                Text(headline)
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
                xpLine
                    .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var headline: String {
        let right = model.steps.filter { $0 >= 0 }.count
        let firsts = model.steps.filter { $0 == 0 }.count
        switch (right, model.steps.count) {
        case let (r, n) where r == n && firsts == n: return "Perfect ears. Every one in a second."
        case let (r, n) where r == n: return "Clean sweep."
        case let (r, n) where r * 2 >= n: return "\(r) of \(n). Nice."
        case (0, _): return "Rough one. The next one’s yours."
        default: return "\(right) of \(model.steps.count). Keep listening."
        }
    }

    /// XP, level and the daily streak in one slim line.
    private var xpLine: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Text("+\(model.xpEarned) XP")
                    .foregroundStyle(ArcadeStyle.gold)
                Text("Level \(store.level)")
                    .foregroundStyle(.white.opacity(0.85))
                if model.isDaily, case .daily(let number) = model.mode, store.streak(today: number) > 1 {
                    Label("\(store.streak(today: number))", systemImage: "flame.fill")
                        .foregroundStyle(ArcadeStyle.gold)
                        .accessibilityLabel("\(store.streak(today: number)) day streak")
                }
            }
            .font(.subheadline.weight(.semibold))
            ProgressView(value: store.levelProgress)
                .tint(accent)
                .frame(maxWidth: 200)
        }
        .accessibilityElement(children: .combine)
    }

    private func versus(_ item: ArcadeStore.ReceivedChallenge) -> some View {
        let theirs = item.challenge.total
        let mine = model.total
        let verdict = mine == theirs ? "Dead even." : mine > theirs
            ? "You win by \((mine - theirs).formatted())"
            : "\(item.challenge.from) wins by \((theirs - mine).formatted())"
        return VStack(spacing: 10) {
            Text(verdict)
                .font(.headline)
                .foregroundStyle(mine >= theirs ? ArcadeStyle.right : .white)
            HStack(alignment: .top) {
                scoreColumn("You", mine, model.steps)
                Rectangle().fill(DromeTheme.divider).frame(width: 1, height: 48)
                scoreColumn(item.challenge.from, theirs, item.challenge.steps)
            }
        }
        .padding(.vertical, 14)
        .padding(.horizontal, DromeTheme.Space.lg)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.xl, style: .continuous).fill(Color.white.opacity(0.06)))
    }

    private func scoreColumn(_ name: String, _ score: Int, _ steps: [Int]) -> some View {
        VStack(spacing: 4) {
            Text(name)
                .font(.caption.weight(.semibold))
                .foregroundStyle(DromeTheme.muted)
                .lineLimit(1)
            ArcadeScore(value: score, size: 26)
                .foregroundStyle(.white)
            StepStrip(steps: steps, size: 8)
        }
        .frame(maxWidth: .infinity)
    }

    private func podium(_ board: PartyScoreboard) -> some View {
        VStack(spacing: 8) {
            ForEach(Array(board.standings.enumerated()), id: \.element.id) { place, player in
                HStack(spacing: 12) {
                    Text(place == 0 ? "🏆" : "\(place + 1)")
                        .font(place == 0 ? .title3 : ArcadeStyle.numerals(20))
                        .foregroundStyle(.white)
                        .frame(width: 32)
                    Text(player.name)
                        .font(.headline)
                        .foregroundStyle(PartyColors.color(player.id))
                    Spacer()
                    ArcadeScore(value: player.score, size: 24)
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous)
                    .fill(place == 0 ? PartyColors.color(player.id).opacity(0.18) : Color.white.opacity(0.06)))
            }
        }
    }

    /// Every round as a cover: how fast you got it on the cover, points under it.
    private var roundGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 12) {
            ForEach(Array(model.rounds.enumerated()), id: \.element.id) { index, round in
                roundCell(round, step: index < model.steps.count ? model.steps[index] : -1,
                          points: index < model.points.count ? model.points[index] : 0)
            }
        }
    }

    private func roundCell(_ round: SnippetRound, step: Int, points: Int) -> some View {
        let missed = step < 0
        let speed = missed ? "Missed"
            : round.kind == .year ? (step == 0 ? "Exact" : "≤\(step <= 1 ? SnippetScoring.yearClose : SnippetScoring.yearBand) yrs")
            : RevealLadder.label(round.kind.ladder[min(step, round.kind.ladder.count - 1)])
        return VStack(spacing: 5) {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay { RemoteImage(url: model.session.artworkURL(id: round.track.coverArt, size: 160)) }
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous))
                .saturation(missed ? 0.25 : 1)
                .opacity(missed ? 0.6 : 1)
                .overlay(alignment: .bottomLeading) {
                    Text(speed)
                        .font(.caption2.weight(.heavy))
                        .foregroundStyle(missed ? .white : .black.opacity(0.85))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(missed ? Color.black.opacity(0.6) : StepGlyph.color(step)))
                        .padding(5)
                }
            Text(round.track.title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white.opacity(missed ? 0.55 : 0.9))
                .lineLimit(1)
            Text(missed ? "—" : "+\(points.formatted())")
                .font(.caption2.weight(.bold).monospacedDigit())
                .foregroundStyle(missed ? DromeTheme.muted : .white)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(round.track.title) by \(round.track.artist), \(missed ? "missed" : "\(speed), \(points) points")")
    }

    private var actions: some View {
        VStack(spacing: 10) {
            if !model.isParty {
                ArcadeButton(title: model.challengeItem == nil ? "Challenge a friend" : "Send a rematch",
                             symbol: "paperplane.fill", tint: accent) {
                    let message = "I got \(model.total.formatted()) in Boop Snippet (\(model.sourceLabel)). Same clips, your turn."
                    if let target = BoopShareTarget.challenge(model.makeChallenge(), accent: accent, message: message) {
                        BoopShare.present(target)
                    }
                }
            }
            let share = !model.isParty && model.isDaily
            if share || onPlayAgain != nil {
                HStack(spacing: 10) {
                    if let onPlayAgain {
                        ArcadeButton(title: "Play again", symbol: "arrow.clockwise", tint: accent,
                                     filled: model.isParty, action: onPlayAgain)
                    }
                    if share {
                        ArcadeButton(title: "Share", symbol: "square.and.arrow.up", tint: accent, filled: false) {
                            GameShare.present(text: model.resultText, url: nil)
                        }
                    }
                }
            } else if model.isParty {
                ArcadeButton(title: "Done", symbol: nil, tint: accent, action: onClose)
            }
        }
    }
}

// MARK: - Shared screens

struct ArcadeBackdrop: View {
    var accent: Color

    var body: some View {
        ZStack {
            DromeTheme.background
            RadialGradient(colors: [accent.opacity(0.32), .clear], center: .top, startRadius: 10, endRadius: 520)
            RadialGradient(colors: [accent.opacity(0.12), .clear], center: .bottomTrailing, startRadius: 10, endRadius: 420)
        }
        .ignoresSafeArea()
    }
}

struct ArcadeLoading: View {
    var title: String
    var accent: Color
    var onClose: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            HStack {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(Color.white.opacity(0.1)))
                }
                .accessibilityLabel("Close")
                Spacer()
            }
            .padding(.horizontal, DromeTheme.Space.screen)
            Spacer()
            BoopBars(active: true, color: accent, height: 90)
            Text("Shuffling \(title)…")
                .font(.headline)
                .foregroundStyle(.white.opacity(0.85))
            Spacer()
        }
        .padding(.top, 8)
    }
}

struct ArcadeUnavailable: View {
    var message: String
    var accent: Color
    var onClose: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "music.note.list")
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(accent)
            Text(message)
                .font(.headline)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, DromeTheme.Space.xl)
            ArcadeButton(title: "Back to the Arcade", symbol: nil, tint: accent, action: onClose)
                .padding(.horizontal, DromeTheme.Space.xxl)
            Spacer()
        }
    }
}
#endif
