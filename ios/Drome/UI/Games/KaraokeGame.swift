#if os(iOS) || os(macOS)
import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// What the setup sheet hands the game.
struct KaraokeLaunch {
    var song: Song
    var difficulty: KaraokeDifficulty
    var keyShift = 0
    /// 0…1, the artist's voice under yours.
    var guideLevel: Float = 0.25
    var bluetoothMic = false
    /// Two or more for a party (pass the mic); empty to sing alone.
    var players: [String] = []
    var challenge: ArcadeStore.ReceivedChallenge?
}

// MARK: - Model

/// Runs one karaoke song: gets it ready, counts in, listens, judges, scores.
@MainActor
final class KaraokeGameModel: ObservableObject {
    enum Phase: Equatable {
        case loading
        case countdown(Int)
        case singing
        case paused(String)
        case scoring
        case results
        case failed(String)
    }

    struct Flash: Equatable {
        var judgement: KaraokeJudgement
        var index: Int
    }

    struct PlayerScore: Identifiable, Equatable {
        var id: Int
        var name: String
        var result: KaraokeResult
    }

    let launch: KaraokeLaunch
    let loader = KaraokeLoader()
    let engine = KaraokeEngine()
    private let session: AppSession

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var liveScore: Double = 0
    @Published private(set) var combo = 0
    @Published private(set) var flash: Flash?
    @Published private(set) var result: KaraokeResult?
    @Published private(set) var players: [PlayerScore] = []
    @Published private(set) var lyrics: [LRCParser.Line] = []
    /// The sync set for this song in the player's lyrics, added to the clock
    /// the lyrics read (as the player does).
    @Published private(set) var lyricsOffsetMs = 0
    @Published private(set) var xpEarned = 0
    @Published private(set) var newBest = false
    @Published private(set) var hasArtistVoice = false
    @Published var stageShowing = false

    private(set) var judge: KaraokeJudge?
    private(set) var melody: KaraokeMelody?
    private(set) var turns: [KaraokeJudge.Turn] = []
    private(set) var displayRange: ClosedRange<Double> = 5400...7200
    private var artistVoiceTask: Task<VoiceProfile?, Never>?
    private var runTask: Task<Void, Never>?

    init(launch: KaraokeLaunch, session: AppSession) {
        self.launch = launch
        self.session = session
    }

    var artistName: String { launch.song.artist ?? "" }
    var isLive: Bool { phase == .singing || phase.isCountdown }
    var nowMs: Double { phase == .singing || isPaused ? engine.heardMs : 0 }

    /// Where the lyrics are: the heard position plus the song's lyrics sync.
    var lyricsNowMs: Double { nowMs + Double(lyricsOffsetMs) }
    var isPaused: Bool {
        if case .paused = phase { return true }
        return false
    }

    var isParty: Bool { launch.players.count > 1 }

    /// The party turn singing now, or the next one when it starts within
    /// three seconds (time to pass the mic).
    func turn(atMs ms: Double) -> (turn: KaraokeJudge.Turn, upcoming: Bool)? {
        guard isParty, !turns.isEmpty else { return nil }
        let current = turns.lastIndex(where: { Double($0.startMs) <= ms }) ?? 0
        let next = current + 1
        if ms > 0, next < turns.count, Double(turns[next].startMs) - ms < 3_000 {
            return (turns[next], true)
        }
        return (turns[current], false)
    }

    var artworkURL: URL? { session.artworkURL(for: launch.song, size: 600) }

    func start() {
        guard runTask == nil else { return }
        runTask = Task { [weak self] in await self?.run() }
    }

    func close() {
        runTask?.cancel()
        artistVoiceTask?.cancel()
        engine.onFrames = nil
        engine.onEnded = nil
        engine.shutdown()
        if KaraokeStageCenter.shared.model === self { KaraokeStageCenter.shared.model = nil }
    }

    func togglePause() {
        switch phase {
        case .singing:
            engine.pause()
            phase = .paused("Paused")
        case .paused:
            judge?.rewind(toMs: max(0, engine.heardMs - 1_500))
            engine.resume()
            phase = .singing
        default:
            break
        }
    }

    func setGuide(_ level: Float) {
        engine.guideLevel = level
    }

    /// Ends the song now and scores what was sung.
    func endEarly() {
        guard phase == .singing || isPaused else { return }
        finish(upToMs: engine.heardMs)
    }

    /// Points for a challenge link: the score × 100.
    var challengeToSend: GameChallenge? {
        guard let result else { return nil }
        return challenge(total: result.total)
    }

    // MARK: Running

    private func run() async {
        guard let client = session.wishlist else {
            phase = .failed("Karaoke needs your Boop companion server. Add it in Settings → Connections.")
            return
        }
        let song = launch.song
        let lyricsService = session.lyricsService
        let lyricsTask = Task { await lyricsService.lyrics(for: song) }
        guard let package = await loader.load(songID: song.id, client: client) else {
            if Task.isCancelled { return }
            if case .failed(let message) = loader.phase {
                phase = .failed(message)
            } else {
                phase = .failed("Couldn't get this song ready to sing.")
            }
            return
        }
        guard !Task.isCancelled else { return }
        do {
            try await engine.prepare(instrumental: package.instrumental, guide: package.voice,
                                     options: .init(keyShift: launch.keyShift, guideLevel: launch.guideLevel,
                                                    bluetoothMic: launch.bluetoothMic))
        } catch {
            phase = .failed(error.localizedDescription)
            return
        }
        let melody = package.melody.transposed(by: launch.keyShift)
        let judge = KaraokeJudge(melody: melody, difficulty: launch.difficulty,
                                 priorLagMs: Self.priorLag(for: engine.route))
        guard judge.units.count >= 5 else {
            phase = .failed("There isn't enough singing in this song to score. Try another one.")
            engine.shutdown()
            return
        }
        self.melody = melody
        self.judge = judge
        displayRange = Self.range(for: melody)
        if isParty { turns = judge.turns(players: launch.players.count) }
        // Lyrics come in when they come; the song doesn't wait for them.
        // Timed the way the player's lyrics are: re-fit to this file's
        // length, then shifted by the sync you set for the song there.
        let lengthSec = engine.durationMs > 1000 ? Int((engine.durationMs / 1000).rounded()) : song.duration ?? 0
        let serverKey = session.account.serverKey
        Task { [weak self] in
            guard let fetched = await lyricsTask.value, fetched.synced else { return }
            let document = fetched.realigned(toDurationSec: lengthSec)
            let offset = LyricsSyncOffsets.loadOffset(serverKey: serverKey, songId: song.id,
                                                      source: document.source, stamp: document.timingStamp)
            self?.lyricsOffsetMs = offset
            self?.lyrics = document.lines.filter { $0.startMs != nil && !$0.text.isEmpty }
        }
        if let voice = package.voice {
            hasArtistVoice = true
            let vibrato = judge.artistVibrato()
            artistVoiceTask = Task { await KaraokeEngine.artistVoice(stem: voice, vibrato: vibrato) }
        }
        engine.onFrames = { [weak self] frames in self?.receive(frames) }
        engine.onGate = { [weak self] gate in self?.judge?.activeDb = gate + 2 }
        engine.onEnded = { [weak self] in self?.finish(upToMs: .infinity) }
        engine.onInterrupted = { [weak self] reason in self?.phase = .paused(reason) }
        KaraokeStageCenter.shared.model = self

        for count in stride(from: 3, through: 1, by: -1) {
            phase = .countdown(count)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
        }
        let firstNote = Double(melody.firstNoteMs ?? 0)
        engine.start(introUntilMs: max(0, min(8_000, firstNote - 400)))
        phase = .singing
    }

    private func receive(_ frames: [PitchFrame]) {
        guard let judge, phase == .singing else { return }
        judge.add(frames)
        let judged = judge.advance(toSongMs: engine.heardMs)
        if let last = judged.last {
            flash = Flash(judgement: last.judgement, index: last.index)
            liveScore = judge.liveScore
            combo = judge.combo
        }
    }

    private func finish(upToMs: Double) {
        guard let judge, phase == .singing || isPaused else { return }
        phase = .scoring
        engine.pause()
        Task { await score(judge: judge, upToMs: upToMs) }
    }

    private func score(judge: KaraokeJudge, upToMs: Double) async {
        let singerVoice = engine.singerVoice(vibrato: judge.singerVibrato())
        var artistVoice: VoiceProfile?
        if let task = artistVoiceTask {
            // The artist's profile is usually long done; don't hold the score for it.
            artistVoice = await withTaskGroup(of: VoiceProfile?.self) { group in
                group.addTask { await task.value }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
        }
        if var artist = artistVoice, launch.keyShift != 0 {
            // They sing it in the new key; compare register in that key.
            artist.medianCents += Double(launch.keyShift * 100)
            artistVoice = artist
        }
        var result = judge.finish(upToMs: upToMs, artistName: artistName,
                                  singerVoice: singerVoice, artistVoice: artistVoice)
        result.keyShift = launch.keyShift
        let route = engine.route
        engine.shutdown()
        if result.sungShare >= 0.3 { Self.storeLag(judge.lagMs, for: route) }

        if isParty {
            players = launch.players.indices.map { player in
                let indices = turns.filter { $0.player == player }
                    .flatMap { Array($0.units) }
                    .filter { Double(judge.units[$0].startMs) < upToMs - 300 }
                var score = judge.summarize(indices, artistName: artistName)
                score.keyShift = launch.keyShift
                return PlayerScore(id: player, name: launch.players[player], result: score)
            }
        } else if result.sungShare > 0.05 {
            let recorded = ArcadeStore.shared.recordKaraoke(
                songID: launch.song.id, total: result.total, difficulty: launch.difficulty.rawValue,
                title: launch.song.title, artist: artistName)
            xpEarned = recorded.xp
            newBest = recorded.newBest
            let challenge = challenge(total: result.total)
            ArcadeStore.shared.rememberPlayed(challenge)
            if let received = launch.challenge {
                ArcadeStore.shared.completeSnippet(challengeID: received.id, points: challenge.points, steps: [])
            }
        }
        self.result = result
        phase = .results
        ArcadeStyle.haptic(.success)
    }

    private func challenge(total: Double) -> GameChallenge {
        let shift = launch.keyShift
        let label = launch.difficulty.title + (shift == 0 ? "" : " · key \(shift > 0 ? "+" : "")\(shift)")
        return GameChallenge(
            kind: .karaoke,
            rounds: [GameChallenge.Round(id: launch.song.id, t: 0)],
            from: session.account.username,
            server: GameChallenge.serverFingerprint(session.account.serverKey),
            points: [Int((total * 100).rounded())],
            label: label,
            karaoke: GameChallenge.Karaoke(difficulty: launch.difficulty.rawValue, key: shift,
                                           title: launch.song.title, artist: artistName))
    }

    // MARK: Helpers

    /// The song's notes with room around them, at least 14 semitones tall.
    private static func range(for melody: KaraokeMelody) -> ClosedRange<Double> {
        guard let notes = melody.noteRange else { return 5400...7200 }
        var low = Double(notes.lowerBound) - 300
        var high = Double(notes.upperBound) + 300
        if high - low < 1400 {
            let middle = (low + high) / 2
            low = middle - 700
            high = middle + 700
        }
        return low...high
    }

    private static func lagKey(_ route: KaraokeRoute) -> String { "karaoke.lag.\(route.rawValue)" }

    private static func priorLag(for route: KaraokeRoute) -> Double {
        UserDefaults.standard.object(forKey: lagKey(route)) as? Double ?? 0
    }

    /// How far behind this route's sound usually is, eased toward each song's.
    private static func storeLag(_ lag: Double, for route: KaraokeRoute) {
        let blended = UserDefaults.standard.object(forKey: lagKey(route)) == nil ? lag : priorLag(for: route) * 0.6 + lag * 0.4
        UserDefaults.standard.set(blended, forKey: lagKey(route))
    }
}

extension KaraokeGameModel.Phase {
    var isCountdown: Bool {
        if case .countdown = self { return true }
        return false
    }
}

// MARK: - Game screen

struct KaraokeGameView: View {
    @StateObject private var model: KaraokeGameModel
    let stopOtherAudio: () -> Void
    let onPlayAgain: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dromeAccent) private var accent
    @State private var guide: Double
    @State private var confirmEnd = false
    /// The cover's color, for the backdrop (the Arcade green until it loads).
    @State private var albumColor: Color?

    init(launch: KaraokeLaunch, session: AppSession, stopOtherAudio: @escaping () -> Void,
         onPlayAgain: (() -> Void)?) {
        _model = StateObject(wrappedValue: KaraokeGameModel(launch: launch, session: session))
        _guide = State(initialValue: Double(launch.guideLevel))
        self.stopOtherAudio = stopOtherAudio
        self.onPlayAgain = onPlayAgain
    }

    var body: some View {
        ZStack {
            ArcadeBackdrop(accent: albumColor ?? accent)
                .animation(.easeInOut(duration: 0.8), value: albumColor)
            switch model.phase {
            case .loading:
                KaraokeLoadingView(loader: model.loader, song: model.launch.song, artwork: model.artworkURL,
                                   accent: albumColor ?? accent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .topLeading) {
                        // A new song can take the companion minutes; never trap
                        // anyone here. The companion keeps making it.
                        Button(action: close) {
                            Image(systemName: "xmark")
                                .font(.headline)
                                .foregroundStyle(.white)
                                .frame(width: 40, height: 40)
                                .background(Circle().fill(Color.white.opacity(0.12)))
                        }
                        .accessibilityLabel("Close")
                        .padding(.horizontal, 18)
                        .padding(.top, 8)
                    }
            case .failed(let message):
                failure(message)
            case .results, .scoring:
                if let result = model.result {
                    KaraokeResultsView(model: model, result: result, accent: accent,
                                       onPlayAgain: onPlayAgain.map { again in { model.close(); again() } },
                                       onDone: close)
                } else {
                    VStack(spacing: 14) {
                        ProgressView().controlSize(.large).tint(.white)
                        Text("Scoring…").font(.headline).foregroundStyle(.white)
                    }
                }
            default:
                stage
            }
        }
        .background {
            // Asks iOS 27 for the TV while this screen is up.
            KaraokeStageHost(model: model)
                .accessibilityHidden(true)
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(model.phase == .singing)
        .onChange(of: model.phase == .singing) { _, singing in
            // "Sing again" swaps games in place, and the last one's
            // onDisappear can land after this one appeared.
            if singing { UIApplication.shared.isIdleTimerDisabled = true }
        }
        .task { await loadAlbumColor() }
        .onAppear {
            stopOtherAudio()
            UIApplication.shared.isIdleTimerDisabled = true
            model.start()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            model.close()
        }
        .confirmationDialog("End the song?", isPresented: $confirmEnd, titleVisibility: .visible) {
            Button("Score what I sang") { model.endEarly() }
            Button("Quit without a score", role: .destructive) { close() }
            Button("Keep singing", role: .cancel) {
                if model.isPaused { model.togglePause() }
            }
        }
    }

    private func close() {
        model.close()
        dismiss()
    }

    private func loadAlbumColor() async {
        guard albumColor == nil, let url = model.artworkURL,
              let image = await ImageLoader.shared.image(for: url),
              let color = ArtworkPalette.dominantColor(from: image) else { return }
        albumColor = Self.backdropTint(color)
    }

    /// Covers average out muddy or near-black: keep the hue, lift it enough
    /// to read as a color glow on the dark backdrop.
    static func backdropTint(_ color: Color) -> Color {
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        guard UIColor(color).getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) else {
            return color
        }
        // A gray cover stays gray rather than turning a random hue.
        let lifted = saturation < 0.08 ? saturation : max(saturation, 0.5)
        return Color(hue: Double(hue), saturation: Double(lifted), brightness: Double(max(brightness, 0.75)))
    }

    private func failure(_ message: String) -> some View {
        VStack(spacing: 18) {
            Image(systemName: "music.mic")
                .font(.system(size: 44))
                .foregroundStyle(accent)
            Text(message)
                .font(.headline)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
            ArcadeButton(title: "Close", symbol: nil, tint: accent) { close() }
                .frame(maxWidth: 260)
        }
        .padding(32)
    }

    // MARK: Singing

    private var stage: some View {
        VStack(spacing: 0) {
            topBar
                .padding(.horizontal, 18)
                .padding(.top, 8)
            ZStack(alignment: .top) {
                KaraokeLane(model: model, accent: accent)
                    .padding(.vertical, 12)
                KaraokeJudgementFlash(flash: model.flash)
                    .padding(.top, 4)
                if model.isParty {
                    TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                        KaraokePartyBanner(model: model)
                    }
                    .padding(.top, 8)
                }
            }
            .frame(maxHeight: .infinity)
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !model.isLive)) { _ in
                KaraokeLyricsPanel(lines: model.lyrics, nowMs: model.lyricsNowMs)
                    .padding(.horizontal, 20)
            }
            .frame(minHeight: 110)
            controls
                .padding(.horizontal, 18)
                .padding(.bottom, 12)
        }
        .overlay {
            if case .countdown(let count) = model.phase {
                countdown(count)
            } else if case .paused(let reason) = model.phase {
                paused(reason)
            }
        }
    }

    private var topBar: some View {
        HStack(alignment: .top, spacing: 12) {
            Button {
                if model.phase == .singing { model.togglePause() }
                confirmEnd = true
            } label: {
                Image(systemName: "xmark")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(.white.opacity(0.12)))
            }
            .accessibilityLabel("End song")
            VStack(alignment: .leading, spacing: 2) {
                Text(model.launch.song.title)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text([model.artistName, model.launch.difficulty.title,
                      model.launch.keyShift == 0 ? nil : "Key \(model.launch.keyShift > 0 ? "+" : "")\(model.launch.keyShift)",
                      model.stageShowing ? "On the TV" : nil]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            KaraokeScoreBadge(score: model.liveScore, combo: model.combo)
        }
    }

    private var controls: some View {
        HStack(spacing: 14) {
            Button {
                model.togglePause()
            } label: {
                Image(systemName: model.isPaused ? "play.fill" : "pause.fill")
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .background(Circle().fill(.white.opacity(0.12)))
            }
            .disabled(!(model.phase == .singing || model.isPaused))
            .accessibilityLabel(model.isPaused ? "Resume" : "Pause")
            if model.hasArtistVoice {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Guide vocal")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.7))
                    Slider(value: $guide, in: 0...1)
                        .onChange(of: guide) { _, value in model.setGuide(Float(value)) }
                        .accessibilityLabel("Guide vocal")
                }
            } else {
                Spacer()
            }
            KaraokeMonitorToggle(engine: model.engine, accent: accent)
            KaraokeLiveMeter(engine: model.engine, tint: accent)
        }
    }

    private func countdown(_ count: Int) -> some View {
        VStack(spacing: 16) {
            Text("\(count)")
                .font(ArcadeStyle.numerals(120))
                .foregroundStyle(.white)
                .contentTransition(.numericText(value: Double(count)))
                .animation(.spring(response: 0.4, dampingFraction: 0.7), value: count)
            HStack(spacing: 10) {
                KaraokeLiveMeter(engine: model.engine, tint: accent)
                Text("Listening to the room")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
            }
            KaraokeRouteTip(engine: model.engine, bluetoothMic: model.launch.bluetoothMic)
                .padding(.horizontal, 40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.55))
    }

    private func paused(_ reason: String) -> some View {
        VStack(spacing: 18) {
            Text(reason)
                .font(.title3.weight(.bold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
            ArcadeButton(title: "Resume", symbol: "play.fill", tint: accent) { model.togglePause() }
                .frame(maxWidth: 260)
            Button("End song") { confirmEnd = true }
                .font(.headline)
                .foregroundStyle(.white.opacity(0.85))
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.6))
    }
}

// MARK: - Live bits

/// These watch the engine on their own so the mic level (20 times a second)
/// redraws a meter, not the whole screen.
struct KaraokeLiveMeter: View {
    @ObservedObject var engine: KaraokeEngine
    var tint: Color

    var body: some View {
        KaraokeMicMeter(level: engine.micLevel, tint: tint)
    }
}

struct KaraokeMonitorToggle: View {
    @ObservedObject var engine: KaraokeEngine
    var accent: Color

    var body: some View {
        if engine.route.canMonitor && !engine.echoCancelling {
            Toggle(isOn: $engine.monitor) {
                Image(systemName: "ear")
            }
            .toggleStyle(.button)
            .tint(accent)
            .accessibilityLabel("Hear yourself")
        }
    }
}

struct KaraokeRouteTip: View {
    @ObservedObject var engine: KaraokeEngine
    var bluetoothMic: Bool

    var body: some View {
        Text(tip)
            .font(.caption)
            .foregroundStyle(.white.opacity(0.65))
            .multilineTextAlignment(.center)
    }

    private var tip: String {
        switch engine.route {
        case .speaker: return "Playing on the speaker with echo cancelling. Headphones score best."
        case .headphones: return "Headphones on: sing out, the phone's mic is listening."
        case .bluetooth:
            return bluetoothMic
                ? "Singing into your AirPods' mic."
                : "Music in your headphones, the phone's mic hears you. Hold it near."
        case .airplay, .external: return "Music on the TV. Hold the phone like a mic and sing over it."
        case .unknown: return "Hold the phone near and sing out."
        }
    }
}

struct KaraokePartyBanner: View {
    @ObservedObject var model: KaraokeGameModel
    var big = false

    var body: some View {
        if let current = model.turn(atMs: model.nowMs) {
            let name = model.launch.players[current.turn.player]
            let color = PartyColors.color(current.turn.player)
            Text(current.upcoming ? "Pass the mic to \(name)" : "\(name) is singing")
                .font(big ? .title2.weight(.bold) : .subheadline.weight(.bold))
                .foregroundStyle(DromeTheme.contrastingInk(on: color))
                .padding(.horizontal, big ? 24 : 14)
                .frame(height: big ? 54 : 32)
                .background(Capsule().fill(color))
                .scaleEffect(current.upcoming ? 1.08 : 1)
                .animation(.spring(response: 0.35, dampingFraction: 0.6), value: current.upcoming)
        }
    }
}

// MARK: - Loading

struct KaraokeLoadingView: View {
    @ObservedObject var loader: KaraokeLoader
    let song: Song
    let artwork: URL?
    let accent: Color

    var body: some View {
        VStack(spacing: 22) {
            RemoteImage(url: artwork)
                .frame(width: 180, height: 180)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .shadow(color: accent.opacity(0.4), radius: 24)
            VStack(spacing: 4) {
                Text(song.title)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                Text(song.artist ?? "")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.7))
            }
            VStack(spacing: 10) {
                switch loader.phase {
                case .preparing(let text, let progress):
                    stepLabel("Step 1 of 2 · At the companion")
                    bar(progress ?? 0)
                    Text(text).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    Text("A new song takes the companion a minute or two. You can close this: it keeps going, and it'll be instant next time.")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                        .multilineTextAlignment(.center)
                case .downloading(let fraction):
                    stepLabel("Step 2 of 2 · Downloading")
                    bar(fraction)
                    Text("Getting the track").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                default:
                    ProgressView().tint(.white)
                    Text("Warming up the mic").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                }
            }
        }
        .padding(32)
    }

    private func stepLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(ArcadeStyle.label(10))
            .foregroundStyle(.white.opacity(0.55))
    }

    /// A bar with its percentage, easing between updates.
    private func bar(_ value: Double) -> some View {
        let clamped = min(max(value, 0), 1)
        return HStack(spacing: 10) {
            ProgressView(value: clamped)
                .tint(accent)
                .animation(.easeOut(duration: 0.6), value: clamped)
            Text("\(Int((clamped * 100).rounded()))%")
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.8))
                .frame(width: 38, alignment: .trailing)
        }
        .frame(maxWidth: 260)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Progress")
        .accessibilityValue("\(Int((clamped * 100).rounded())) percent")
    }
}

// MARK: - Results

struct KaraokeResultsView: View {
    @ObservedObject var model: KaraokeGameModel
    let result: KaraokeResult
    let accent: Color
    let onPlayAgain: (() -> Void)?
    let onDone: () -> Void

    @State private var shown: Double = 0

    var body: some View {
        ScrollView {
            VStack(spacing: DromeTheme.Space.xl) {
                header
                if model.isParty {
                    partyBoard
                }
                breakdown
                likeTheArtist
                voiceMatch
                if !result.tips.isEmpty { tips }
                if let challenge = model.launch.challenge { versus(challenge) }
                buttons
            }
            .padding(.horizontal, DromeTheme.Space.screen)
            .padding(.vertical, DromeTheme.Space.xl)
        }
        .onAppear {
            withAnimation(.easeOut(duration: 1.6)) { shown = result.total }
        }
    }

    private var header: some View {
        VStack(spacing: 6) {
            Text(model.launch.song.title.uppercased())
                .font(ArcadeStyle.label(12))
                .foregroundStyle(.white.opacity(0.7))
                .lineLimit(1)
            Text(shown, format: .number.precision(.fractionLength(2)))
                .font(ArcadeStyle.numerals(92))
                .monospacedDigit()
                .foregroundStyle(.white)
                .contentTransition(.numericText(value: shown))
                .accessibilityLabel("Score \(result.total.formatted(.number.precision(.fractionLength(2))))")
            HStack(spacing: 10) {
                Text(result.grade)
                    .font(ArcadeStyle.display(22))
                    .foregroundStyle(DromeTheme.contrastingInk(on: accent))
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .background(Capsule().fill(accent))
                if model.newBest {
                    Text("NEW BEST")
                        .font(ArcadeStyle.label(12))
                        .foregroundStyle(ArcadeStyle.gold)
                }
                if model.xpEarned > 0 {
                    Text("+\(model.xpEarned) XP")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            HStack(spacing: 14) {
                count("Perfect", result.perfect, KaraokeColors.judgement(.perfect))
                count("Great", result.great, KaraokeColors.judgement(.great))
                count("Good", result.good, KaraokeColors.judgement(.good))
                count("Miss", result.miss, KaraokeColors.judgement(.miss))
            }
            .padding(.top, 8)
            if result.bestCombo >= 5 {
                Text("Best run: \(result.bestCombo) \(result.spoken ? "lines" : "notes") in a row")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func count(_ label: String, _ value: Int, _ color: Color) -> some View {
        VStack(spacing: 2) {
            Text("\(value)")
                .font(ArcadeStyle.numerals(24))
                .foregroundStyle(color)
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(DromeTheme.muted)
        }
        .frame(minWidth: 56)
        .accessibilityElement(children: .combine)
    }

    private var breakdown: some View {
        card(title: "Breakdown") {
            VStack(spacing: 12) {
                bar(result.spoken ? "Flow" : "Pitch", result.pitch)
                if let rhythm = result.rhythm { bar("Rhythm", rhythm) }
                if let stability = result.stability { bar("Steady notes", stability) }
                if let expression = result.expression { bar("Like \(artistShort)", expression) }
                notes
            }
        }
    }

    private var notes: some View {
        let lines: [String] = [
            result.octaveShift < 0 ? "You sang an octave below \(artistShort). That counts." : nil,
            result.octaveShift > 0 ? "You sang an octave above \(artistShort). That counts." : nil,
            result.tendencyCents.flatMap { abs($0) >= 20 ? "On average \(Int(abs($0)))¢ \($0 < 0 ? "flat" : "sharp")." : nil },
            result.keyShift != 0 ? "Sung \(abs(result.keyShift)) semitone\(abs(result.keyShift) == 1 ? "" : "s") \(result.keyShift > 0 ? "up" : "down")." : nil,
        ].compactMap { $0 }
        return VStack(alignment: .leading, spacing: 4) {
            ForEach(lines, id: \.self) { line in
                Text(line)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var likeTheArtist: some View {
        let rows: [(String, String)] = [
            result.vibratoChances > 0 ? ("Vibrato", "\(result.vibratoMatched) of \(result.vibratoChances) long notes") : nil,
            result.slideChances > 0 ? ("Scoops and falls", "\(result.slidesMatched) of \(result.slideChances)") : nil,
            result.dynamics.map { ("Loud and soft", "\(Int($0.rounded()))% matched") },
            result.phrasing.map { ("Breaths and endings", "\(Int($0.rounded()))% matched") },
            result.singerVibratoNotes > 0 && result.vibratoChances == 0 ? ("Your vibrato", "\(result.singerVibratoNotes) notes") : nil,
        ].compactMap { $0 }
        if !rows.isEmpty {
            card(title: "Singing like \(artistShort)") {
                VStack(spacing: 10) {
                    ForEach(rows, id: \.0) { row in
                        HStack {
                            Text(row.0).font(.subheadline).foregroundStyle(.white)
                            Spacer()
                            Text(row.1).font(.subheadline.weight(.semibold)).foregroundStyle(.white.opacity(0.85))
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var voiceMatch: some View {
        if let match = result.voiceMatch {
            card(title: "Sounds like \(artistShort)") {
                HStack(spacing: 18) {
                    ZStack {
                        Circle().stroke(.white.opacity(0.1), lineWidth: 8)
                        Circle()
                            .trim(from: 0, to: max(0.02, match / 100))
                            .stroke(accent, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                        Text("\(Int(match.rounded()))%")
                            .font(ArcadeStyle.numerals(24))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 84, height: 84)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(voiceLine(match))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        ForEach(result.voiceNotes, id: \.self) { note in
                            Text(note).font(.caption).foregroundStyle(.white.opacity(0.7))
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
        } else if model.hasArtistVoice {
            EmptyView()
        }
    }

    private func voiceLine(_ match: Double) -> String {
        switch match {
        case 85...: return "Could pass for them."
        case 70..<85: return "Close in tone."
        case 55..<70: return "Some of their colour."
        default: return "Your own voice, and that's fine."
        }
    }

    private var tips: some View {
        card(title: "Next time") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(result.tips, id: \.self) { tip in
                    Label(tip, systemImage: "lightbulb")
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var partyBoard: some View {
        card(title: "Party") {
            VStack(spacing: 10) {
                ForEach(Array(model.players.sorted { $0.result.total > $1.result.total }.enumerated()), id: \.element.id) { place, player in
                    HStack(spacing: 12) {
                        Text("\(place + 1)")
                            .font(ArcadeStyle.numerals(20))
                            .foregroundStyle(.white.opacity(0.6))
                            .frame(width: 22)
                        Circle().fill(PartyColors.color(player.id)).frame(width: 14, height: 14)
                        Text(player.name).font(.headline).foregroundStyle(.white)
                        Spacer()
                        Text(player.result.total, format: .number.precision(.fractionLength(2)))
                            .font(ArcadeStyle.numerals(24))
                            .foregroundStyle(place == 0 ? ArcadeStyle.gold : .white)
                    }
                }
            }
        }
    }

    private func versus(_ challenge: ArcadeStore.ReceivedChallenge) -> some View {
        let theirs = Double(challenge.challenge.total) / 100
        let won = result.total >= theirs
        return card(title: "You vs \(challenge.challenge.from)") {
            HStack {
                VStack(alignment: .leading) {
                    Text("You").font(.caption).foregroundStyle(DromeTheme.muted)
                    Text(result.total, format: .number.precision(.fractionLength(2)))
                        .font(ArcadeStyle.numerals(30)).foregroundStyle(won ? ArcadeStyle.right : .white)
                }
                Spacer()
                Text(won ? "You won" : "They won")
                    .font(.headline)
                    .foregroundStyle(won ? ArcadeStyle.right : DromeTheme.muted)
                Spacer()
                VStack(alignment: .trailing) {
                    Text(challenge.challenge.from).font(.caption).foregroundStyle(DromeTheme.muted)
                    Text(theirs, format: .number.precision(.fractionLength(2)))
                        .font(ArcadeStyle.numerals(30)).foregroundStyle(won ? .white : ArcadeStyle.right)
                }
            }
        }
    }

    private var buttons: some View {
        VStack(spacing: 12) {
            if !model.isParty, let challenge = model.challengeToSend {
                ArcadeButton(title: "Challenge a friend", symbol: "paperplane.fill", tint: accent) {
                    let message = "I scored \(result.total.formatted(.number.precision(.fractionLength(2)))) singing \(model.launch.song.title) in Boop Karaoke. Beat it."
                    if let target = BoopShareTarget.challenge(challenge, accent: accent, message: message) {
                        BoopShare.present(target)
                    }
                }
            }
            if let onPlayAgain {
                ArcadeButton(title: "Sing it again", symbol: "arrow.counterclockwise", tint: accent, filled: false,
                             action: onPlayAgain)
            }
            Button("Done", action: onDone)
                .font(.headline)
                .foregroundStyle(.white.opacity(0.85))
                .padding(.top, 4)
        }
    }

    private var artistShort: String {
        let name = model.artistName
        return name.isEmpty ? "the artist" : name
    }

    private func card<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title.uppercased())
                .font(ArcadeStyle.label(11))
                .foregroundStyle(DromeTheme.muted)
            content()
        }
        .padding(DromeTheme.Space.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous).fill(DromeTheme.elevated))
    }

    private func bar(_ label: String, _ value: Double) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(label).font(.subheadline).foregroundStyle(.white)
                Spacer()
                Text("\(Int(value.rounded()))").font(.subheadline.weight(.bold)).monospacedDigit().foregroundStyle(.white)
            }
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.1))
                    Capsule().fill(accent).frame(width: proxy.size.width * CGFloat(min(max(value, 0), 100) / 100))
                }
            }
            .frame(height: 8)
        }
        .accessibilityElement(children: .combine)
    }
}
#endif
