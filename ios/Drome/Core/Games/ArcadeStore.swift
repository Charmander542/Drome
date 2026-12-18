#if os(iOS) || os(macOS)
import Foundation

/// Arcade progress for the signed-in listener: XP and level, the Daily
/// streak, best scores, and challenges friends sent (opened from links).
/// Kept on the phone, per user.
@MainActor
final class ArcadeStore: ObservableObject {
    static let shared = ArcadeStore()

    struct DailyResult: Codable, Equatable, Sendable {
        var number: Int
        var total: Int
        /// Reveal step per round, -1 for a miss (drives the share grid).
        var steps: [Int]
        var date: Date
    }

    struct Stats: Codable, Equatable, Sendable {
        var xp = 0
        var gamesPlayed = 0
        var roundsPlayed = 0
        var roundsRight = 0
        /// Answers in the first second.
        var firstSecond = 0
        var bestSnippet = 0
        var blindRanks = 0
        var dailyStreak = 0
        var bestDailyStreak = 0
        var lastDaily: Int?
        var dailies: [DailyResult] = []
        /// Last Daily Five ranked.
        var lastDailyFive: Int?
        /// Karaoke songs sung (optional so older saved stats still load).
        var karaokeSongs: Int?
        /// Best karaoke score, 0…100.
        var bestKaraoke: Double?
        /// Longest Bigger Hit streak (optional so older saved stats still load).
        var biggerHitBest: Int?
        /// Bigger Hit runs played.
        var biggerHitRuns: Int?
        /// Best Cover Peek game total (optional so older saved stats still load).
        var coverPeekBest: Int?
        /// Cover Peek games played.
        var coverPeekGames: Int?
    }

    /// A song's best karaoke score.
    struct KaraokeBest: Codable, Equatable, Sendable {
        var total: Double
        var difficulty: String
        var title: String
        var artist: String
        var date: Date
    }

    /// How this listener did on a set of songs, so a friend's challenge on
    /// the same songs (a reply, or the same Daily) compares straight away
    /// instead of making them play songs they've already heard.
    struct PlayedResult: Codable, Equatable, Sendable {
        var key: String
        var points: [Int]
        var steps: [Int]
        var ranking: [String]
        var date: Date
    }

    struct ReceivedChallenge: Codable, Identifiable, Equatable, Sendable {
        var id: String
        var challenge: GameChallenge
        var receivedAt: Date
        var myPoints: [Int]?
        var mySteps: [Int]?
        var myRanking: [String]?

        var isPlayed: Bool { myPoints != nil || myRanking != nil }
        var myTotal: Int { myPoints?.reduce(0, +) ?? 0 }
    }

    @Published private(set) var stats = Stats()
    @Published private(set) var received: [ReceivedChallenge] = []
    /// Song ID → best karaoke score.
    @Published private(set) var karaokeBests: [String: KaraokeBest] = [:]
    private var played: [PlayedResult] = []
    /// A challenge just opened from a link; the Arcade opens it right away.
    @Published var pendingOpen: ReceivedChallenge?

    private var userKey: String?

    private init() {}

    func bind(userKey: String) {
        guard self.userKey != userKey else { return }
        // Only links opened before anyone was signed in carry over. On an
        // account switch `received` is the other person's inbox.
        let unbound = self.userKey == nil ? received : []
        if self.userKey != nil { pendingOpen = nil }
        self.userKey = userKey
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: statsKey(userKey)),
           let saved = try? JSONDecoder().decode(Stats.self, from: data) {
            stats = saved
        } else {
            stats = Stats()
        }
        if let data = defaults.data(forKey: inboxKey(userKey)),
           let saved = try? JSONDecoder().decode([ReceivedChallenge].self, from: data) {
            received = saved
        } else {
            received = []
        }
        if let data = defaults.data(forKey: playedKey(userKey)),
           let saved = try? JSONDecoder().decode([PlayedResult].self, from: data) {
            played = saved
        } else {
            played = []
        }
        if let data = defaults.data(forKey: karaokeKey(userKey)),
           let saved = try? JSONDecoder().decode([String: KaraokeBest].self, from: data) {
            karaokeBests = saved
        } else {
            karaokeBests = [:]
        }
        // Links opened before sign-in finished.
        for item in unbound where !received.contains(where: { $0.id == item.id }) {
            received.insert(item, at: 0)
        }
        save()
    }

    // MARK: Levels

    /// Level n starts at 250·(n-1)² XP: quick early levels, slower later.
    static func level(forXP xp: Int) -> Int {
        1 + Int((Double(max(0, xp)) / 250).squareRoot())
    }

    static func xpForLevel(_ level: Int) -> Int {
        250 * (level - 1) * (level - 1)
    }

    var level: Int { Self.level(forXP: stats.xp) }

    /// 0...1 through the current level.
    var levelProgress: Double {
        let start = Self.xpForLevel(level)
        let end = Self.xpForLevel(level + 1)
        return Double(stats.xp - start) / Double(max(1, end - start))
    }

    var accuracy: Int {
        guard stats.roundsPlayed > 0 else { return 0 }
        return Int((Double(stats.roundsRight) / Double(stats.roundsPlayed) * 100).rounded())
    }

    func daily(number: Int) -> DailyResult? {
        stats.dailies.first { $0.number == number }
    }

    // MARK: Recording

    /// Returns the XP earned.
    @discardableResult
    func recordSnippet(points: [Int], steps: [Int], daily: Int?) -> Int {
        let total = points.reduce(0, +)
        let earned = max(10, total / 10)
        stats.xp += earned
        stats.gamesPlayed += 1
        stats.roundsPlayed += steps.count
        stats.roundsRight += steps.filter { $0 >= 0 }.count
        stats.firstSecond += steps.filter { $0 == 0 }.count
        stats.bestSnippet = max(stats.bestSnippet, total)
        if let daily, self.daily(number: daily) == nil {
            if stats.lastDaily == daily - 1 {
                stats.dailyStreak += 1
            } else if stats.lastDaily != daily {
                stats.dailyStreak = 1
            }
            stats.bestDailyStreak = max(stats.bestDailyStreak, stats.dailyStreak)
            stats.lastDaily = daily
            stats.dailies.insert(DailyResult(number: daily, total: total, steps: steps, date: Date()), at: 0)
            stats.dailies = Array(stats.dailies.prefix(60))
        }
        save()
        return earned
    }

    @discardableResult
    func recordBlindRank() -> Int {
        let earned = 60
        stats.xp += earned
        stats.blindRanks += 1
        stats.gamesPlayed += 1
        save()
        return earned
    }

    @discardableResult
    func recordDailyFive(number: Int) -> Int {
        let earned = recordBlindRank()
        stats.lastDailyFive = number
        save()
        return earned
    }

    /// Records a karaoke song; returns the XP earned and whether it beat the
    /// song's best.
    @discardableResult
    func recordKaraoke(songID: String, total: Double, difficulty: String, title: String,
                       artist: String) -> (xp: Int, newBest: Bool) {
        let earned = max(10, Int(total.rounded()))
        stats.xp += earned
        stats.gamesPlayed += 1
        stats.karaokeSongs = (stats.karaokeSongs ?? 0) + 1
        stats.bestKaraoke = max(stats.bestKaraoke ?? 0, total)
        let previous = karaokeBests[songID]
        let newBest = total > (previous?.total ?? -1)
        if newBest {
            karaokeBests[songID] = KaraokeBest(total: total, difficulty: difficulty, title: title,
                                               artist: artist, date: Date())
            if karaokeBests.count > 300, let oldest = karaokeBests.min(by: { $0.value.date < $1.value.date }) {
                karaokeBests[oldest.key] = nil
            }
        }
        save()
        return (earned, newBest && previous != nil)
    }

    /// Records a Bigger Hit run; returns the XP earned and whether it beat
    /// the best run before it (a first run has nothing to beat).
    @discardableResult
    func recordBiggerHit(streak: Int) -> (xp: Int, newBest: Bool) {
        let earned = BiggerHitDeck.xp(streak: streak)
        stats.xp += earned
        stats.gamesPlayed += 1
        stats.biggerHitRuns = (stats.biggerHitRuns ?? 0) + 1
        let previous = stats.biggerHitBest
        stats.biggerHitBest = max(previous ?? 0, streak)
        save()
        return (earned, previous.map { streak > $0 } ?? false)
    }

    /// Records a Cover Peek game; returns the XP earned and whether it beat
    /// the best game before it (a first game has nothing to beat).
    @discardableResult
    func recordCoverPeek(total: Int) -> (xp: Int, newBest: Bool) {
        let earned = PeekScoring.xp(total: total)
        stats.xp += earned
        stats.gamesPlayed += 1
        stats.coverPeekGames = (stats.coverPeekGames ?? 0) + 1
        let previous = stats.coverPeekBest
        stats.coverPeekBest = max(previous ?? 0, total)
        save()
        return (earned, previous.map { total > $0 } ?? false)
    }

    /// The streak only counts while yesterday's (or today's) Daily is done.
    func streak(today: Int) -> Int {
        guard let last = stats.lastDaily, last >= today - 1 else { return 0 }
        return stats.dailyStreak
    }

    // MARK: Challenges

    static func challengeID(_ challenge: GameChallenge) -> String {
        String(format: "%016llx", GameRandom.seed(challenge.encodedToken ?? challenge.from))
    }

    /// Same game type, same songs in the same order.
    static func songsKey(_ challenge: GameChallenge) -> String {
        let key = challenge.kind.rawValue + ":" + challenge.rounds.map(\.id).joined(separator: ",")
        // Karaoke scores only compare on the same difficulty.
        if let karaoke = challenge.karaoke { return key + "@" + karaoke.difficulty }
        return key
    }

    /// Call when a game ends, with the challenge it would send.
    func rememberPlayed(_ challenge: GameChallenge) {
        let key = Self.songsKey(challenge)
        played.removeAll { $0.key == key }
        played.insert(PlayedResult(key: key, points: challenge.points, steps: challenge.steps,
                                   ranking: challenge.ranking, date: Date()), at: 0)
        played = Array(played.prefix(60))
        save()
    }

    func receive(_ challenge: GameChallenge) {
        let id = Self.challengeID(challenge)
        let item: ReceivedChallenge
        if let existing = received.first(where: { $0.id == id }) {
            item = existing
        } else {
            var fresh = ReceivedChallenge(id: id, challenge: challenge, receivedAt: Date())
            if let mine = played.first(where: { $0.key == Self.songsKey(challenge) }) {
                switch challenge.kind {
                case .snippet, .karaoke:
                    fresh.myPoints = mine.points
                    fresh.mySteps = mine.steps
                case .blindRank:
                    fresh.myRanking = mine.ranking.isEmpty ? nil : mine.ranking
                }
            }
            item = fresh
            received.insert(item, at: 0)
            received = Array(received.prefix(40))
            save()
        }
        pendingOpen = item
    }

    func completeSnippet(challengeID: String, points: [Int], steps: [Int]) {
        guard let index = received.firstIndex(where: { $0.id == challengeID }) else { return }
        received[index].myPoints = points
        received[index].mySteps = steps
        save()
    }

    func completeBlindRank(challengeID: String, ranking: [String]) {
        guard let index = received.firstIndex(where: { $0.id == challengeID }) else { return }
        received[index].myRanking = ranking
        save()
    }

    func remove(_ id: String) {
        received.removeAll { $0.id == id }
        save()
    }

    // MARK: Storage

    private func statsKey(_ user: String) -> String { "arcade.stats.v1.\(user)" }
    private func inboxKey(_ user: String) -> String { "arcade.inbox.v1.\(user)" }
    private func playedKey(_ user: String) -> String { "arcade.played.v1.\(user)" }
    private func karaokeKey(_ user: String) -> String { "arcade.karaoke.v1.\(user)" }

    private func save() {
        guard let userKey else { return }
        let defaults = UserDefaults.standard
        if let data = try? JSONEncoder().encode(stats) {
            defaults.set(data, forKey: statsKey(userKey))
        }
        if let data = try? JSONEncoder().encode(received) {
            defaults.set(data, forKey: inboxKey(userKey))
        }
        if let data = try? JSONEncoder().encode(played) {
            defaults.set(data, forKey: playedKey(userKey))
        }
        if let data = try? JSONEncoder().encode(karaokeBests) {
            defaults.set(data, forKey: karaokeKey(userKey))
        }
    }
}
#endif
