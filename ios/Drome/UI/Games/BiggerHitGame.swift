#if os(iOS) || os(macOS)
import SwiftUI

// MARK: - Model

/// Bigger Hit: two songs from the library, pick the one that's bigger
/// worldwide. Scores come from Deezer (`SongPopularityService`), looked up
/// in the background a few songs ahead of the game.
@MainActor
final class BiggerHitModel: ObservableObject {
    enum Phase: Equatable {
        /// The rules, while the first songs are looked up.
        case intro
        case unavailable(String)
        /// Waiting for a pick.
        case choosing
        /// Scores counting up, then the next pair (or the end).
        case revealing
        case over
    }

    enum Ending: Equatable {
        case wrong
        /// No more songs to score (offline mid-run, or a small library).
        case outOfSongs
    }

    let session: AppSession
    let clips: GameClipPlayer
    private let stopOtherAudio: () -> Void
    private let popularity = SongPopularityService.shared

    @Published private(set) var phase: Phase = .intro
    @Published private(set) var run: BiggerHitRun?
    @Published private(set) var pickedID: String?
    /// Right or wrong is showing (after the count-up).
    @Published private(set) var showVerdict = false
    /// The first pair is ready.
    @Published private(set) var isReady = false
    /// A right answer is waiting on the next song's lookup.
    @Published private(set) var isWaiting = false
    /// The song that just retired, for the banner.
    @Published private(set) var retired: HitCard?
    @Published private(set) var xpEarned = 0
    @Published private(set) var newBest = false
    @Published private(set) var ending: Ending = .wrong

    /// Library songs not looked up yet, in play order.
    private var pending: [GameTrack] = []
    /// Scored songs not used yet.
    private var ready: [HitCard] = []
    private var seenKeys = Set<String>()
    /// Picked for the next round as this one starts, so its clip loads meanwhile.
    private var queued: [HitCard] = []
    private var feeder: Task<Void, Never>?
    private var pacing: Task<Void, Never>?
    /// No more songs will come: the library ran out, or Deezer can't be reached.
    private var exhausted = false
    private var failures = 0
    private var topUps = 0
    private var started = false
    private var didFinish = false
    /// The game closed: nothing new starts.
    private var left = false
    private var random = GameRandom(seed: UInt64.random(in: 1...UInt64.max))

    static let clipLength: Double = 12
    /// Scored songs kept on hand (more choice for a good pair).
    static let readyTarget = 14
    /// Scored songs before the first pair is dealt.
    static let startCount = 6
    /// Lookups in a row that couldn't reach Deezer before giving up.
    static let failureLimit = 6
    static let countUp: Double = 1.0
    static let holdRight: Double = 1.1
    static let holdWrong: Double = 1.9

    init(session: AppSession, stopOtherAudio: @escaping () -> Void) {
        self.session = session
        self.stopOtherAudio = stopOtherAudio
        let client = session.client
        clips = GameClipPlayer(streamURL: { client.streamURL(songId: $0) })
    }

    var streak: Int { run?.streak ?? 0 }

    // MARK: Setup

    func load() async {
        guard !started else { return }
        started = true
        stopOtherAudio()
        async let mine = GameLibrary.personalCandidates(session: session)
        async let anything = GameLibrary.candidates(for: .anything, session: session)
        let pool = await mine + anything
        guard !left else { return }
        addToPool(pool)
        guard pending.count >= 2 else {
            phase = .unavailable(pool.isEmpty
                ? "Couldn’t get songs from your library. Check your connection and try again."
                : "Bigger Hit needs a few more songs in your library.")
            return
        }
        feed()
    }

    private func addToPool(_ tracks: [GameTrack]) {
        var fresh: [GameTrack] = []
        for var track in GameDeck.eligible(tracks) where BiggerHitDeck.isPlayable(track) {
            let key = SongPopularity.cacheKey(title: track.title, artist: track.artist)
            guard !key.isEmpty, seenKeys.insert(key).inserted else { continue }
            track.clipStart = GameDeck.clipStart(duration: track.duration, fromTop: false, random: &random)
            fresh.append(track)
        }
        pending += random.shuffled(fresh)
    }

    // MARK: Feeding

    private func feed() {
        guard !left, feeder == nil, !exhausted, ready.count < Self.readyTarget else { return }
        failures = 0
        feeder = Task { [weak self] in
            await self?.feedLoop()
            self?.feeder = nil
            self?.fed()
        }
    }

    private func feedLoop() async {
        await harvestCached()
        fed()
        while !Task.isCancelled, ready.count < Self.readyTarget {
            if pending.isEmpty {
                guard await topUp() else {
                    exhausted = true
                    return
                }
                await harvestCached()
                fed()
                continue
            }
            let batch = Array(pending.prefix(3))
            pending.removeFirst(batch.count)
            let service = popularity
            let results = await withTaskGroup(of: (GameTrack, SongPopularity.Lookup).self) { group in
                for track in batch {
                    group.addTask { (track, await service.lookup(title: track.title, artist: track.artist)) }
                }
                var found: [(GameTrack, SongPopularity.Lookup)] = []
                for await result in group { found.append(result) }
                return found
            }
            guard !Task.isCancelled else { return }
            for (track, lookup) in results {
                switch lookup {
                case .rank(let rank):
                    failures = 0
                    ready.append(HitCard(track: track, rank: rank))
                case .missing:
                    failures = 0
                case .failed:
                    failures += 1
                    // Not this song's fault: try it again later.
                    pending.append(track)
                }
            }
            fed()
            if failures >= Self.failureLimit {
                exhausted = true
                return
            }
        }
    }

    /// Songs scored in an earlier game need no network: take them first.
    private func harvestCached() async {
        var keep: [GameTrack] = []
        for track in pending {
            switch await popularity.cached(title: track.title, artist: track.artist) {
            case .rank(let rank)?:
                ready.append(HitCard(track: track, rank: rank))
            case .missing?:
                break
            default:
                keep.append(track)
            }
        }
        pending = keep
    }

    /// More random songs for a long run. A few times at most.
    private func topUp() async -> Bool {
        guard topUps < 5 else { return false }
        topUps += 1
        let songs = (try? await session.client.randomSongs(size: 120)) ?? []
        let before = pending.count
        addToPool(GameLibrary.tracks(from: songs))
        return pending.count > before
    }

    /// The deck grew, or the feeder stopped.
    private func fed() {
        switch phase {
        case .intro where !isReady:
            dealFirstPair()
        case .revealing where isWaiting:
            advance()
        default:
            break
        }
    }

    private var moreComing: Bool { feeder != nil && !exhausted }

    private func take(_ cards: [HitCard]) {
        let ids = Set(cards.map(\.id))
        ready.removeAll { ids.contains($0.id) }
    }

    private func putBack(_ cards: [HitCard]) {
        ready += cards
    }

    private func dealFirstPair() {
        // A few songs to choose from makes a better first pair.
        if ready.count < Self.startCount, moreComing { return }
        guard let (first, second) = BiggerHitDeck.pairIndices(from: ready, streak: 0, random: &random) else {
            if !moreComing {
                phase = .unavailable(failures >= Self.failureLimit
                    ? "Couldn’t reach Deezer to see how big your songs are. Check your connection and try again."
                    : "Couldn’t find enough of your songs on Deezer to play.")
            }
            return
        }
        let pair = [ready[first], ready[second]]
        take(pair)
        run = BiggerHitRun(top: pair[0], bottom: pair[1])
        clips.prepare(pair.map(\.track))
        isReady = true
        queueNext()
    }

    /// Picks next round's song(s) now, as if this round goes right.
    private func queueNext() {
        guard let run, !run.isOver, queued.isEmpty else { return }
        let streak = run.streak + 1
        if run.nextIsFreshPair {
            if let (first, second) = BiggerHitDeck.pairIndices(from: ready, streak: streak, random: &random) {
                queued = [ready[first], ready[second]]
            }
        } else if let index = BiggerHitDeck.pickIndex(from: ready, against: run.winner, streak: streak, random: &random) {
            queued = [ready[index]]
        }
        take(queued)
        // On-screen songs last, so they're the newest and never let go.
        clips.prepare(queued.map(\.track) + run.cards.map(\.track))
        feed()
    }

    // MARK: Playing

    func start() {
        guard phase == .intro, isReady else { return }
        stopOtherAudio()
        phase = .choosing
    }

    func toggle(_ card: HitCard) {
        guard phase == .choosing else { return }
        if clips.activeID == card.id, clips.state == .playing || clips.state == .loading {
            clips.stop()
        } else {
            clips.play(card.track, length: Self.clipLength)
        }
    }

    func pick(_ id: String) {
        guard phase == .choosing, var next = run else { return }
        clips.stop()
        let right = next.pick(id)
        run = next
        pickedID = id
        showVerdict = false
        retired = nil
        phase = .revealing
        pacing?.cancel()
        pacing = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.countUp * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            ArcadeStyle.haptic(right ? .success : .error)
            withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { self.showVerdict = true }
            try? await Task.sleep(nanoseconds: UInt64((right ? Self.holdRight : Self.holdWrong) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if right {
                self.advance()
            } else {
                self.finish(.wrong)
            }
        }
    }

    private func advance() {
        guard phase == .revealing, var next = run, !next.isOver,
              let last = next.rounds.last, last.right else { return }
        let streak = next.streak
        if next.isRetiring {
            if queued.count < 2 {
                putBack(queued)
                queued = []
                if let (first, second) = BiggerHitDeck.pairIndices(from: ready, streak: streak, random: &random) {
                    queued = [ready[first], ready[second]]
                    take(queued)
                }
            }
            guard queued.count >= 2 else { return wait() }
            next.freshPair(queued[0], queued[1])
            putBack(Array(queued.dropFirst(2)))
            retired = last.picked
        } else {
            // A tie can keep the other song than the one queued against: re-pick.
            if queued.count != 1 {
                putBack(queued)
                queued = []
                if let index = BiggerHitDeck.pickIndex(from: ready, against: last.picked, streak: streak, random: &random) {
                    queued = [ready[index]]
                    take(queued)
                }
            }
            guard let challenger = queued.first else { return wait() }
            next.bringIn(challenger)
            retired = nil
        }
        queued = []
        isWaiting = false
        withAnimation(.spring(response: 0.5, dampingFraction: 0.84)) {
            run = next
            pickedID = nil
            showVerdict = false
            phase = .choosing
        }
        queueNext()
    }

    private func wait() {
        guard !exhausted || feeder != nil else {
            finish(.outOfSongs)
            return
        }
        isWaiting = true
        feed()
    }

    private func finish(_ ending: Ending) {
        guard !didFinish, let run else { return }
        didFinish = true
        self.ending = ending
        pacing?.cancel()
        feeder?.cancel()
        clips.reset()
        let result = ArcadeStore.shared.recordBiggerHit(streak: run.streak)
        xpEarned = result.xp
        newBest = result.newBest
        isWaiting = false
        phase = .over
    }

    func leave() {
        left = true
        pacing?.cancel()
        feeder?.cancel()
        clips.reset()
    }
}

// MARK: - View

struct BiggerHitGameView: View {
    @StateObject private var model: BiggerHitModel
    var onPlayAgain: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dromeAccent) private var accent
    @ObservedObject private var store = ArcadeStore.shared

    init(session: AppSession, stopOtherAudio: @escaping () -> Void, onPlayAgain: (() -> Void)? = nil) {
        _model = StateObject(wrappedValue: BiggerHitModel(session: session, stopOtherAudio: stopOtherAudio))
        self.onPlayAgain = onPlayAgain
    }

    var body: some View {
        ZStack {
            ArcadeBackdrop(accent: accent)
            switch model.phase {
            case .intro:
                intro
            case .unavailable(let message):
                ArcadeUnavailable(message: message, accent: accent) { close() }
            case .choosing, .revealing:
                playScreen
            case .over:
                BiggerHitResultsView(model: model, accent: accent, onClose: close,
                                     onPlayAgain: onPlayAgain.map { again -> () -> Void in { model.leave(); again() } })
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

    // MARK: Intro

    private var intro: some View {
        VStack(spacing: 0) {
            HStack {
                closeButton
                Spacer()
            }
            .padding(.horizontal, DromeTheme.Space.screen)
            .padding(.top, 8)
            Spacer(minLength: 12)
            VStack(spacing: 20) {
                Text("BIGGER HIT")
                    .font(ArcadeStyle.label(13))
                    .foregroundStyle(accent)
                Text("WHICH SONG IS BIGGER?")
                    .font(ArcadeStyle.display(32))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.6)
                    .lineLimit(2)
                BiggerHitArt(tint: accent, height: 70)
                Text("Two songs from your library. Pick the one more people play around the world. Get it right and the other song is swapped for a new one. One wrong pick ends the run.")
                    .font(.body)
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Scores are each song’s worldwide popularity on Deezer. The biggest hits score close to 1,000,000.")
                    .font(.footnote)
                    .foregroundStyle(DromeTheme.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if let best = store.stats.biggerHitBest, best > 0 {
                    Label("Best run: \(best)", systemImage: "flame.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ArcadeStyle.gold)
                }
            }
            .padding(.horizontal, DromeTheme.Space.xl)
            Spacer(minLength: 12)
            ArcadeButton(title: model.isReady ? "Start" : "Finding your songs…",
                         symbol: model.isReady ? "play.fill" : nil, tint: accent) {
                model.start()
            }
            .disabled(!model.isReady)
            .opacity(model.isReady ? 1 : 0.65)
            .overlay(alignment: .leading) {
                if !model.isReady {
                    ProgressView()
                        .tint(DromeTheme.contrastingInk(on: accent))
                        .padding(.leading, 22)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, DromeTheme.Space.screen)
            .padding(.bottom, 16)
        }
    }

    // MARK: Play

    private var playScreen: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                closeButton
                VStack(alignment: .leading, spacing: 1) {
                    Text("BIGGER HIT")
                        .font(ArcadeStyle.label(11))
                        .foregroundStyle(accent)
                    Text(prompt)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                        .id(prompt)
                        .transition(.opacity)
                }
                Spacer(minLength: 8)
                HStack(spacing: 4) {
                    Image(systemName: "flame.fill")
                        .font(.headline)
                        .foregroundStyle(model.streak > 0 ? ArcadeStyle.gold : .white.opacity(0.35))
                    ArcadeScore(value: model.streak, size: 30)
                        .foregroundStyle(.white)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Streak \(model.streak)")
            }
            .padding(.horizontal, DromeTheme.Space.screen)
            .padding(.top, 8)
            .animation(.easeInOut(duration: 0.25), value: prompt)

            if let run = model.run {
                cards(run)
                    .padding(.horizontal, DromeTheme.Space.screen)
                    .padding(.top, 14)
            }

            Text(model.isWaiting ? "Finding the next song…" : "Tap a cover to listen · Scores from Deezer")
                .font(.caption)
                .foregroundStyle(DromeTheme.muted)
                .frame(height: 34)
                .padding(.bottom, 4)
        }
    }

    private var prompt: String {
        if let retired = model.retired {
            return "“\(retired.track.title)” retires undefeated. Two new songs!"
        }
        return "Which one is bigger worldwide?"
    }

    private func cards(_ run: BiggerHitRun) -> some View {
        VStack(spacing: 14) {
            ForEach(run.cards) { card in
                HitCardView(
                    card: card,
                    artworkURL: model.session.artworkURL(id: card.track.coverArt, size: 400),
                    clips: model.clips,
                    scoreKnown: !run.isFreshPair && card.id == run.top.id,
                    revealing: model.phase == .revealing,
                    picked: model.pickedID == card.id,
                    verdict: verdict(for: card, in: run),
                    canAct: model.phase == .choosing,
                    accent: accent,
                    onPlay: { model.toggle(card) },
                    onPick: { model.pick(card.id) })
                    .transition(.asymmetric(
                        insertion: .move(edge: .bottom).combined(with: .opacity),
                        removal: .move(edge: .leading).combined(with: .opacity)))
            }
        }
        .overlay {
            Text("VS")
                .font(ArcadeStyle.display(15))
                .foregroundStyle(DromeTheme.contrastingInk(on: accent))
                .frame(width: 46, height: 46)
                .background(Circle().fill(accent))
                .overlay(Circle().strokeBorder(DromeTheme.background, lineWidth: 4))
                .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                .accessibilityHidden(true)
        }
    }

    private func verdict(for card: HitCard, in run: BiggerHitRun) -> HitCardView.Verdict {
        guard model.phase == .revealing, model.showVerdict, let last = run.rounds.last else { return .none }
        let other = card.id == last.top.id ? last.bottom : last.top
        if card.id == last.pickedID { return last.right ? .right : .wrong }
        return card.rank >= other.rank ? .bigger : .smaller
    }
}

/// One song: cover (tap to hear it), title, score, and the pick button.
struct HitCardView: View {
    enum Verdict: Equatable { case none, right, wrong, bigger, smaller }

    var card: HitCard
    var artworkURL: URL?
    var clips: GameClipPlayer
    /// The song that stayed: its score shows from the start.
    var scoreKnown: Bool
    /// Every score shows, counting up if it was hidden.
    var revealing: Bool
    var picked: Bool
    var verdict: Verdict
    var canAct: Bool
    var accent: Color
    var onPlay: () -> Void
    var onPick: () -> Void

    @State private var shown: Double = 0
    @State private var shake: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let actionHeight: CGFloat = 44

    var body: some View {
        GeometryReader { proxy in
            let inner = CGSize(width: proxy.size.width - 32, height: proxy.size.height - 32)
            let side = max(56, min(inner.height - Self.actionHeight - 12, inner.width * 0.4, 170))
            VStack(spacing: 12) {
                HStack(alignment: .center, spacing: 14) {
                    cover(side: side)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(card.track.title)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .minimumScaleFactor(0.85)
                        Text(card.track.artist)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.7))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        score(roomy: side >= 110)
                    }
                    .frame(maxWidth: .infinity, maxHeight: side, alignment: .leading)
                }
                .frame(maxHeight: .infinity)
                action
                    .frame(height: Self.actionHeight)
            }
            .padding(16)
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(background)
        .overlay(
            RoundedRectangle(cornerRadius: DromeTheme.Radius.xl, style: .continuous)
                .strokeBorder(borderColor, lineWidth: verdict == .none && !picked ? 1 : 2.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.xl, style: .continuous))
        .opacity(verdict == .smaller ? 0.6 : 1)
        .modifier(ShakeEffect(travel: shake))
        .animation(.spring(response: 0.35, dampingFraction: 0.75), value: verdict)
        .onAppear {
            if scoreKnown || revealing { shown = Double(card.rank) }
        }
        .onChange(of: scoreKnown) { _, known in
            if known { shown = Double(card.rank) }
        }
        .onChange(of: revealing) { _, now in
            guard now, shown < Double(card.rank) else { return }
            if reduceMotion {
                shown = Double(card.rank)
            } else {
                withAnimation(.easeOut(duration: BiggerHitModel.countUp)) { shown = Double(card.rank) }
            }
        }
        .onChange(of: verdict) { _, value in
            if value == .wrong, !reduceMotion {
                withAnimation(.linear(duration: 0.4)) { shake += 1 }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var scoreVisible: Bool { scoreKnown || revealing }

    private func cover(side: CGFloat) -> some View {
        Button(action: onPlay) {
            RemoteImage(url: artworkURL)
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous))
                .shadow(color: .black.opacity(0.4), radius: 10, y: 6)
                .overlay {
                    ClipObserver(clips: clips) { clips in
                        let mine = clips.activeID == card.id
                        HitPlayBadge(state: mine ? clips.state : .idle,
                                     progress: mine && clips.length > 0 ? clips.elapsed / clips.length : 0,
                                     tint: accent, size: min(52, side * 0.42))
                            .opacity(canAct || (mine && clips.state == .playing) ? 1 : 0)
                    }
                }
        }
        .buttonStyle(ArcadePressStyle())
        .disabled(!canAct)
        .accessibilityLabel("Play a bit of \(card.track.title)")
    }

    private func score(roomy: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if scoreVisible {
                    CountingScore(value: shown)
                        .foregroundStyle(.white)
                } else {
                    Text("?")
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .font(ArcadeStyle.numerals(roomy ? 36 : 28))
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            if roomy {
                Text("worldwide score")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(scoreVisible ? "Score \(card.rank.formatted())" : "Score hidden")
    }

    @ViewBuilder
    private var action: some View {
        switch verdict {
        case .none:
            Button(action: onPick) {
                Label("Bigger hit", systemImage: "arrow.up")
                    .font(.headline)
                    .foregroundStyle(picked ? DromeTheme.contrastingInk(on: accent) : .white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Capsule().fill(picked ? accent : Color.white.opacity(0.14)))
                    .contentShape(Capsule())
            }
            .buttonStyle(ArcadePressStyle())
            .disabled(!canAct)
            .accessibilityLabel("\(card.track.title) by \(card.track.artist) is the bigger hit")
        case .right:
            tag("Right!", symbol: "checkmark.circle.fill", color: ArcadeStyle.right)
        case .wrong:
            tag("Smaller", symbol: "xmark.circle.fill", color: ArcadeStyle.wrong)
        case .bigger:
            tag("Bigger", symbol: "arrow.up.circle.fill", color: ArcadeStyle.right)
        case .smaller:
            tag("Smaller", symbol: "arrow.down.circle.fill", color: .white.opacity(0.6))
        }
    }

    private func tag(_ title: String, symbol: String, color: Color) -> some View {
        Label(title, systemImage: symbol)
            .font(.headline)
            .foregroundStyle(color)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Capsule().fill(color.opacity(0.14)))
            .transition(.scale(scale: 0.8).combined(with: .opacity))
    }

    private var borderColor: Color {
        switch verdict {
        case .right, .bigger: return ArcadeStyle.right
        case .wrong: return ArcadeStyle.wrong
        case .smaller: return Color.white.opacity(0.08)
        case .none: return picked ? accent : Color.white.opacity(0.1)
        }
    }

    private var background: some View {
        ZStack {
            DromeTheme.elevated
            RemoteImage(url: artworkURL)
                .blur(radius: 36)
                .opacity(0.6)
                .clipped()
            LinearGradient(colors: [.black.opacity(0.1), .black.opacity(0.5)], startPoint: .top, endPoint: .bottom)
            switch verdict {
            case .right, .bigger: ArcadeStyle.right.opacity(0.16)
            case .wrong: ArcadeStyle.wrong.opacity(0.16)
            default: Color.clear
            }
        }
        .accessibilityHidden(true)
    }
}

/// A number that counts up when its value animates.
struct CountingScore: View, Animatable {
    var value: Double

    var animatableData: Double {
        get { value }
        set { value = newValue }
    }

    var body: some View {
        Text(Int(value.rounded()).formatted())
            .monospacedDigit()
    }
}

/// Play / stop over a cover, with the clip's progress around it.
struct HitPlayBadge: View {
    var state: GameClipPlayer.State
    var progress: Double
    var tint: Color
    var size: CGFloat = 48

    var body: some View {
        ZStack {
            Circle().fill(Color.black.opacity(0.55))
            if state == .playing {
                Circle()
                    .trim(from: 0, to: max(0.01, min(1, progress)))
                    .stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(2)
            }
            switch state {
            case .loading:
                ProgressView()
                    .tint(.white)
            case .playing:
                Image(systemName: "stop.fill")
                    .font(.system(size: size * 0.34, weight: .bold))
                    .foregroundStyle(.white)
            case .failed:
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: size * 0.36, weight: .bold))
                    .foregroundStyle(.white)
            case .idle, .finished:
                Image(systemName: "play.fill")
                    .font(.system(size: size * 0.36, weight: .bold))
                    .foregroundStyle(.white)
                    .offset(x: size * 0.03)
            }
        }
        .frame(width: size, height: size)
        .animation(.easeOut(duration: 0.2), value: state)
        .accessibilityHidden(true)
    }
}

/// Two bars, one bigger: the Bigger Hit mark for its tile and intro.
struct BiggerHitArt: View {
    var tint: Color
    var height: CGFloat = 56

    var body: some View {
        HStack(alignment: .bottom, spacing: height * 0.16) {
            VStack(spacing: height * 0.05) {
                Image(systemName: "arrow.up")
                    .font(.system(size: height * 0.2, weight: .heavy))
                    .foregroundStyle(tint)
                RoundedRectangle(cornerRadius: height * 0.12, style: .continuous)
                    .fill(tint)
                    .frame(width: height * 0.42, height: height * 0.68)
            }
            Text("VS")
                .font(ArcadeStyle.display(height * 0.22))
                .foregroundStyle(.white.opacity(0.8))
                .padding(.bottom, height * 0.24)
            RoundedRectangle(cornerRadius: height * 0.12, style: .continuous)
                .fill(tint.opacity(0.4))
                .frame(width: height * 0.42, height: height * 0.4)
        }
        .frame(height: height, alignment: .bottom)
        .accessibilityHidden(true)
    }
}

// MARK: - Results

struct BiggerHitResultsView: View {
    @ObservedObject var model: BiggerHitModel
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
            if model.ending == .wrong, let last = model.run?.rounds.last, !last.right {
                decider(last)
                    .padding(.top, 20)
            } else if model.ending == .outOfSongs {
                Text("That’s every song we could score right now. You cleared the deck!")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
                    .padding(.top, 20)
            }
            if let biggest = model.run?.biggestSeen {
                biggestLine(biggest)
                    .padding(.top, 12)
            }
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
            Text("BIGGER HIT")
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
            ArcadeScore(value: model.streak, size: 88)
                .foregroundStyle(.white)
                .accessibilityLabel("\(model.streak) in a row")
            Text("IN A ROW")
                .font(ArcadeStyle.label(13))
                .foregroundStyle(accent)
                .accessibilityHidden(true)
            Text(BiggerHitDeck.headline(streak: model.streak))
                .font(.headline)
                .foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)
            VStack(spacing: 6) {
                HStack(spacing: 10) {
                    Text("+\(model.xpEarned) XP")
                        .foregroundStyle(ArcadeStyle.gold)
                    Text("Level \(store.level)")
                        .foregroundStyle(.white.opacity(0.85))
                    if let best = store.stats.biggerHitBest, !model.newBest {
                        Label("Best \(best)", systemImage: "flame.fill")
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

    /// The pair that ended it: what was bigger, and what you picked.
    private func decider(_ round: BiggerHitRun.Round) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("THE ONE THAT GOT YOU")
                .font(ArcadeStyle.label(11))
                .foregroundStyle(DromeTheme.muted)
            row(round.other, tag: "Bigger", color: ArcadeStyle.right)
            row(round.picked, tag: "Your pick", color: ArcadeStyle.wrong)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.xl, style: .continuous).fill(Color.white.opacity(0.06)))
    }

    private func row(_ card: HitCard, tag: String, color: Color) -> some View {
        HStack(spacing: 12) {
            RemoteImage(url: model.session.artworkURL(id: card.track.coverArt, size: 160))
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(card.track.title)
                    .font(DromeTheme.rowTitle)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(card.track.artist)
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text(card.rank.formatted())
                    .font(ArcadeStyle.numerals(22))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                Text(tag)
                    .font(.caption2.weight(.heavy))
                    .foregroundStyle(color)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(tag): \(card.track.title) by \(card.track.artist), score \(card.rank.formatted())")
    }

    private func biggestLine(_ card: HitCard) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "crown.fill")
                .foregroundStyle(ArcadeStyle.gold)
            Text("Biggest hit this run: \(card.track.title) · \(card.rank.formatted())")
                .foregroundStyle(.white.opacity(0.8))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .font(.footnote.weight(.semibold))
        .accessibilityElement(children: .combine)
    }

    private var actions: some View {
        HStack(spacing: 10) {
            if let onPlayAgain {
                ArcadeButton(title: "Play again", symbol: "arrow.clockwise", tint: accent, action: onPlayAgain)
            }
            ArcadeButton(title: "Share", symbol: "square.and.arrow.up", tint: accent, filled: false) {
                GameShare.present(text: BiggerHitDeck.shareText(streak: model.streak, best: store.stats.biggerHitBest),
                                  url: nil)
            }
        }
    }
}
#endif
