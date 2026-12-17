import Foundation

// Rules for Boop Arcade (Snippet and Blind Rank). Pure Foundation so the
// swiftc test runner checks the same file the app ships; the app turns
// `Song`s into `GameTrack`s and plays the clips.

// MARK: - Randomness

/// Seeded SplitMix64. The same seed gives the same picks on every phone and
/// iOS version (the standard library's shuffle isn't promised to stay the
/// same), so a challenge replays exactly the clips the sender heard.
struct GameRandom: RandomNumberGenerator, Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform-enough in `0..<upper` (modulo bias is irrelevant at game sizes).
    mutating func int(below upper: Int) -> Int {
        guard upper > 1 else { return 0 }
        return Int(next() % UInt64(upper))
    }

    /// Uniform in `0..<1`.
    mutating func unit() -> Double {
        Double(next() >> 11) / Double(UInt64(1) << 53)
    }

    mutating func shuffle<T>(_ items: inout [T]) {
        guard items.count > 1 else { return }
        for i in stride(from: items.count - 1, to: 0, by: -1) {
            let j = int(below: i + 1)
            if i != j { items.swapAt(i, j) }
        }
    }

    mutating func shuffled<T>(_ items: [T]) -> [T] {
        var copy = items
        shuffle(&copy)
        return copy
    }

    /// FNV-1a: stable across launches, unlike `hashValue`.
    static func seed(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01B3
        }
        return hash
    }

    /// One seed per server per calendar day, so everyone on a server whose
    /// library index is complete gets the same Daily.
    static func dailySeed(serverKey: String, date: Date, calendar: Calendar = .current) -> UInt64 {
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        return seed("daily|\(serverKey)|\(day.year ?? 0)-\(day.month ?? 0)-\(day.day ?? 0)")
    }

    /// The Daily's number: days since the Arcade opened. Stats, streaks and
    /// seeds key on it; screens show the date (`dailyLabel`).
    static func dailyNumber(date: Date, calendar: Calendar = .current) -> Int {
        guard let origin = dailyOrigin(calendar) else { return 1 }
        let days = calendar.dateComponents([.day], from: origin, to: calendar.startOfDay(for: date)).day ?? 0
        return max(1, days + 1)
    }

    /// The day a Daily number belongs to (the inverse of `dailyNumber`).
    static func dailyDate(number: Int, calendar: Calendar = .current) -> Date {
        let origin = dailyOrigin(calendar) ?? calendar.startOfDay(for: Date())
        return calendar.date(byAdding: .day, value: max(1, number) - 1, to: origin) ?? origin
    }

    /// How a Daily is named on screen and in shares: its date, "Dec 16".
    static func dailyLabel(number: Int, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
            .month(.abbreviated)
            .day()
        return dailyDate(number: number, calendar: calendar).formatted(style)
    }

    private static func dailyOrigin(_ calendar: Calendar) -> Date? {
        var start = DateComponents()
        start.year = 2026
        start.month = 12
        start.day = 1
        return calendar.date(from: start).map { calendar.startOfDay(for: $0) }
    }
}

// MARK: - Tracks

/// How often the listener plays a song, relative to the rest of their pool.
/// Rarer songs are worth more: knowing your deep cuts is the skill (the
/// "rare answers score more" idea, played with your own library).
enum GameRarity: String, Codable, Sendable, CaseIterable {
    case heavyRotation
    case regular
    case deepCut
    case fresh

    var multiplier: Double {
        switch self {
        case .heavyRotation: return 1.0
        case .regular: return 1.25
        case .deepCut: return 1.6
        case .fresh: return 2.0
        }
    }

    var label: String {
        switch self {
        case .heavyRotation: return "Heavy rotation"
        case .regular: return "Regular"
        case .deepCut: return "Deep cut"
        case .fresh: return "Never played"
        }
    }
}

struct GameTrack: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var title: String
    var artist: String
    var album: String?
    var albumId: String?
    var coverArt: String?
    var year: Int?
    var genre: String?
    /// Seconds.
    var duration: Int
    var playCount: Int
    /// Where the clip starts, in seconds.
    var clipStart: Double = 0
    var rarity: GameRarity = .regular
}

// MARK: - Decks

enum GameDeck {
    /// Long enough for every reveal, with a real title, one copy per song.
    static func eligible(_ tracks: [GameTrack]) -> [GameTrack] {
        var seen = Set<String>()
        var kept: [GameTrack] = []
        for track in tracks where track.duration >= 75 {
            let title = PopularTracks.titleKey(track.title)
            guard !title.isEmpty else { continue }
            let key = title + "|" + artistKey(track.artist)
            guard seen.insert(key).inserted else { continue }
            kept.append(track)
        }
        return kept
    }

    static func artistKey(_ artist: String) -> String {
        var tokens = LyricsFuzzySearch.tokens(from: artist)
        if tokens.first == "the", tokens.count > 1 { tokens.removeFirst() }
        return tokens.joined()
    }

    /// Tags each track against the listener's own play counts: the top
    /// quarter of played songs is heavy rotation, the bottom quarter deep
    /// cuts, never-played songs fresh.
    static func assignRarity(_ tracks: [GameTrack]) -> [GameTrack] {
        let played = tracks.map(\.playCount).filter { $0 > 0 }.sorted()
        guard !played.isEmpty else {
            return tracks.map { var t = $0; t.rarity = t.playCount > 0 ? .regular : .fresh; return t }
        }
        let low = played[played.count / 4]
        let high = played[min(played.count - 1, (played.count * 3) / 4)]
        return tracks.map { track in
            var t = track
            if t.playCount <= 0 {
                t.rarity = .fresh
            } else if t.playCount >= high, high > low {
                t.rarity = .heavyRotation
            } else if t.playCount <= low, high > low {
                t.rarity = .deepCut
            } else {
                t.rarity = .regular
            }
            return t
        }
    }

    enum Mix: String, Codable, Sendable, CaseIterable {
        /// Mostly songs you play, a few deep cuts.
        case myMix
        case heavyRotation
        case deepCuts
        /// Anything in the pool, played or not.
        case anything
    }

    /// `count` tracks with at most `perArtist` from one artist. The pool
    /// should come in a stable order (the result depends only on pool,
    /// seed and mix). Falls back to looser picks when a mix runs short.
    static func pick(
        _ pool: [GameTrack],
        count: Int,
        seed: UInt64,
        mix: Mix = .myMix,
        perArtist: Int = 1
    ) -> [GameTrack] {
        guard count > 0 else { return [] }
        var random = GameRandom(seed: seed)
        let tagged = assignRarity(eligible(pool))
        let byTier = Dictionary(grouping: tagged, by: \.rarity)
        func tier(_ rarity: GameRarity) -> [GameTrack] { random.shuffled(byTier[rarity] ?? []) }

        var ordered: [GameTrack]
        switch mix {
        case .myMix:
            // Two deep cuts in seven, the rest from songs you play.
            let deep = tier(.deepCut)
            let known = random.shuffled(tier(.heavyRotation) + tier(.regular))
            let deepShare = max(1, Int((Double(count) * 0.3).rounded()))
            ordered = interleave(Array(known.prefix(count - deepShare)), Array(deep.prefix(deepShare)),
                                 random: &random)
            ordered += known.dropFirst(count - deepShare) + deep.dropFirst(deepShare) + tier(.fresh)
        case .heavyRotation:
            ordered = tier(.heavyRotation) + tier(.regular) + tier(.deepCut) + tier(.fresh)
        case .deepCuts:
            ordered = tier(.deepCut) + tier(.regular) + tier(.fresh) + tier(.heavyRotation)
        case .anything:
            ordered = random.shuffled(tagged)
        }

        var perArtistCount: [String: Int] = [:]
        var picked: [GameTrack] = []
        for track in ordered where picked.count < count {
            let artist = artistKey(track.artist)
            if perArtistCount[artist, default: 0] >= perArtist { continue }
            perArtistCount[artist, default: 0] += 1
            picked.append(track)
        }
        // Small libraries: allow repeat artists rather than a short game.
        if picked.count < count {
            let chosen = Set(picked.map(\.id))
            picked += ordered.filter { !chosen.contains($0.id) }.prefix(count - picked.count)
        }
        return picked
    }

    private static func interleave(_ a: [GameTrack], _ b: [GameTrack], random: inout GameRandom) -> [GameTrack] {
        var result = a
        for track in b {
            result.insert(track, at: random.int(below: result.count + 1))
        }
        return result
    }

    /// A clip start in the body of the song (past the intro, before the
    /// outro, with room for the longest reveal), or 0 for intro rounds.
    static func clipStart(duration: Int, fromTop: Bool, random: inout GameRandom) -> Double {
        guard !fromTop else { return 0 }
        let length = Double(duration)
        let longest = SnippetScoring.ladder.last ?? 16
        let low = max(12, length * 0.28)
        let high = max(low, min(length * 0.62, length - longest - 4))
        return (low + (high - low) * random.unit()).rounded()
    }

    /// Three wrong answers for multiple choice: same genre or decade first
    /// (so it isn't obvious), never the same song or artist as the answer.
    /// `sameArtist` is for one-artist games (an album, an artist): there the
    /// wrong titles must be by that artist too, or the answer gives itself away.
    static func distractors(
        for answer: GameTrack,
        from pool: [GameTrack],
        count: Int = 3,
        byArtist: Bool = false,
        sameArtist: Bool = false,
        /// Choices already on screen (a top-up), so none repeats.
        avoiding: [GameTrack] = [],
        random: inout GameRandom
    ) -> [GameTrack] {
        let answerTitle = PopularTracks.titleKey(answer.title)
        let answerArtist = artistKey(answer.artist)
        var usedKeys: Set<String> = [byArtist ? answerArtist : answerTitle]
        for track in avoiding {
            usedKeys.insert(byArtist ? artistKey(track.artist) : PopularTracks.titleKey(track.title))
        }
        let candidates = random.shuffled(pool).filter { track in
            guard track.id != answer.id else { return false }
            let artist = artistKey(track.artist)
            return sameArtist && !byArtist ? artist == answerArtist : artist != answerArtist
        }
        func similar(_ track: GameTrack) -> Bool {
            if let genre = answer.genre, let other = track.genre,
               genre.caseInsensitiveCompare(other) == .orderedSame { return true }
            if let year = answer.year, let other = track.year, abs(year - other) <= 6 { return true }
            return false
        }
        var picked: [GameTrack] = []
        for track in candidates.filter(similar) + candidates.filter({ !similar($0) }) {
            guard picked.count < count else { break }
            let key = byArtist ? artistKey(track.artist) : PopularTracks.titleKey(track.title)
            guard !key.isEmpty, usedKeys.insert(key).inserted else { continue }
            picked.append(track)
        }
        return picked
    }
}

// MARK: - Snippet

enum SnippetRoundKind: String, Codable, Sendable, CaseIterable {
    /// A clip from the middle; name the song.
    case hook
    /// The very first seconds; name the song.
    case intro
    /// Name the artist.
    case artist
    /// Guess the release year.
    case year
    /// One half-second flash, one guess, double points.
    case flash

    var title: String {
        switch self {
        case .hook: return "Name that song"
        case .intro: return "From the top"
        case .artist: return "Who's that?"
        case .year: return "Year drop"
        case .flash: return "Flash"
        }
    }

    var prompt: String {
        switch self {
        case .hook: return "Name the song from the clip."
        case .intro: return "The first seconds of a song. Name it."
        case .artist: return "Name the artist."
        case .year: return "What year did it come out?"
        case .flash: return "Half a second. One guess. Double points."
        }
    }

    var answersArtist: Bool { self == .artist }
    var answersYear: Bool { self == .year }

    /// Clip lengths, revealed one at a time on a miss or skip.
    var ladder: [Double] {
        switch self {
        case .flash: return [0.5]
        case .year: return [10]
        default: return SnippetScoring.ladder
        }
    }
}

enum SnippetScoring {
    /// Seconds of audio at each reveal.
    static let ladder: [Double] = [1, 2, 4, 7, 11, 16]
    static let stepPoints: [Int] = [1000, 800, 600, 450, 300, 200]
    /// Multiple choice is the easy way in.
    static let choicesFactor = 0.6

    /// Consecutive right answers, counting this one.
    static func streakMultiplier(_ streak: Int) -> Double {
        min(1.5, 1 + 0.1 * Double(max(0, streak - 1)))
    }

    static func points(
        kind: SnippetRoundKind,
        step: Int,
        rarity: GameRarity,
        streak: Int,
        choices: Bool
    ) -> Int {
        guard kind != .year else { return 0 }
        let base: Double
        if kind == .flash {
            base = Double(stepPoints[0]) * 2
        } else {
            guard stepPoints.indices.contains(step) else { return 0 }
            base = Double(stepPoints[step])
        }
        var total = base * rarity.multiplier * streakMultiplier(streak)
        if choices { total *= choicesFactor }
        return Int((total / 10).rounded()) * 10
    }

    /// Year drop: closeness, not exactness.
    static func yearPoints(guess: Int, actual: Int, rarity: GameRarity? = nil) -> Int {
        let off = abs(guess - actual)
        let base: Double
        switch off {
        case 0: base = 1000
        case 1: base = 750
        case 2: base = 550
        case 3...4: base = 350
        case 5...7: base = 150
        default: base = 0
        }
        return Int((base * (rarity?.multiplier ?? 1) / 10).rounded()) * 10
    }

    /// Year drop: guesses within this many years still score.
    static let yearBand = 7
    /// Year drop: within this many years counts as close and keeps a streak.
    static let yearClose = 2

    /// The Daily: seven rounds, a different twist each time.
    static let dailyPlan: [SnippetRoundKind] = [.intro, .hook, .artist, .hook, .year, .hook, .flash]

    /// Quick play: mostly "name that song", one artist round, one year drop
    /// when the songs carry years.
    static func quickPlan(count: Int, hasYears: Bool) -> [SnippetRoundKind] {
        guard count > 0 else { return [] }
        var plan = Array(repeating: SnippetRoundKind.hook, count: count)
        if count >= 4 { plan[2] = .artist }
        if count >= 6, hasYears { plan[count - 2] = .year }
        if count >= 5 { plan[0] = .intro }
        return plan
    }
}

/// How close a Year drop guess landed, for the reveal: the tier picks the
/// colour and words, the window is the stretch of years its timeline shows.
struct YearVerdict: Equatable, Sendable {
    enum Tier: Equatable, Sendable {
        /// Dead on.
        case exact
        /// Within `SnippetScoring.yearClose`: keeps a streak going.
        case close
        /// Still inside the scoring band.
        case near
        /// Outside the band: no points.
        case far
    }

    let guess: Int
    let actual: Int

    var off: Int { abs(guess - actual) }

    var tier: Tier {
        switch off {
        case 0: return .exact
        case ...SnippetScoring.yearClose: return .close
        case ...SnippetScoring.yearBand: return .near
        default: return .far
        }
    }

    /// The round's square in the results grid, matching a song round's.
    var step: Int {
        switch tier {
        case .exact: return 0
        case .close: return 1
        case .near: return 3
        case .far: return -1
        }
    }

    /// "Spot on", "1 year off", "12 years off".
    var headline: String {
        off == 0 ? "Spot on" : "\(off) year\(off == 1 ? "" : "s") off"
    }

    /// "You said 1994 · too early".
    var detail: String {
        guard off > 0 else { return "You said \(guess)" }
        return "You said \(guess) · too \(guess < actual ? "early" : "late")"
    }

    /// The years the timeline spans: both years, the whole scoring band around
    /// the real one, and a little room past the ends.
    var window: ClosedRange<Int> {
        let low = min(guess, actual - SnippetScoring.yearBand)
        let high = max(guess, actual + SnippetScoring.yearBand)
        let pad = max(2, (high - low) / 10)
        return (low - pad)...(high + pad)
    }

    /// Where a year falls across the timeline, 0…1.
    func position(of year: Int) -> Double {
        let span = Double(window.upperBound - window.lowerBound)
        guard span > 0 else { return 0.5 }
        return min(1, max(0, Double(year - window.lowerBound) / span))
    }
}

// MARK: - Answers

enum GameAnswer {
    /// A typed song title vs. the right one: forgiving about case, accents,
    /// "(Remastered)", "feat." and a typo or two, never a different song.
    static func titleMatches(_ guess: String, _ answer: String) -> Bool {
        let typed = PopularTracks.titleKey(guess)
        let right = PopularTracks.titleKey(answer)
        guard !typed.isEmpty, !right.isEmpty else { return false }
        if typed == right { return true }
        // Leading "the"/"a" is often dropped: "Less I Know the Better". Whole
        // words only, so "Men" isn't "Amen" and "Rapy" isn't "Therapy".
        let typedBare = PopularTracks.titleKey(dropLeadingArticle(guess))
        let rightBare = PopularTracks.titleKey(dropLeadingArticle(answer))
        if !typedBare.isEmpty, typedBare == rightBare { return true }
        let allowed = allowedTypos(right.count)
        guard allowed > 0, sameStart(typed, right) else { return false }
        return LyricsFuzzySearch.damerauLevenshtein(typed, right, threshold: allowed) <= allowed
    }

    /// Short answers only forgive a typo after the first letter, so a
    /// different word one letter off ("Gain" for "Again") isn't a match.
    private static func sameStart(_ typed: String, _ right: String) -> Bool {
        right.count >= 9 || typed.first == right.first
    }

    /// Artist names: also ignores "The", "&" vs "and", and a typo or two.
    static func artistMatches(_ guess: String, _ answer: String) -> Bool {
        let typed = normalizedArtist(guess)
        let right = normalizedArtist(answer)
        guard !typed.isEmpty, !right.isEmpty else { return false }
        if typed == right { return true }
        // "Beyonce" for "Beyoncé feat. JAY-Z": the lead artist is enough.
        if let lead = right.split(separator: "|").first, String(lead) == typed { return true }
        let allowed = allowedTypos(right.count)
        guard allowed > 0, sameStart(typed, right) else { return false }
        return LyricsFuzzySearch.damerauLevenshtein(typed, right, threshold: allowed) <= allowed
    }

    private static func normalizedArtist(_ raw: String) -> String {
        var text = raw.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
        for marker in [" feat. ", " feat ", " ft. ", " featuring ", " with ", " x ", ", "] {
            text = text.replacingOccurrences(of: marker, with: "|")
        }
        text = text.replacingOccurrences(of: "&", with: " and ")
        let parts = text.split(separator: "|").map { part -> String in
            var tokens = LyricsFuzzySearch.tokens(from: String(part))
            if tokens.first == "the", tokens.count > 1 { tokens.removeFirst() }
            return tokens.joined()
        }
        return parts.filter { !$0.isEmpty }.joined(separator: "|")
    }

    /// "The Less I Know the Better" → "Less I Know the Better"; a title that
    /// is only the article stays as it is.
    static func dropLeadingArticle(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let space = trimmed.firstIndex(where: \.isWhitespace) else { return trimmed }
        let first = trimmed[..<space].lowercased()
        guard ["the", "a", "an"].contains(first) else { return trimmed }
        let rest = trimmed[space...].trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? trimmed : rest
    }

    /// Short titles must be exact; longer ones forgive more.
    static func allowedTypos(_ length: Int) -> Int {
        switch length {
        case ..<5: return 0
        case 5..<9: return 1
        case 9..<15: return 2
        default: return 3
        }
    }
}

// MARK: - Blind Rank

/// Five songs, one at a time; each must take an empty slot before the next
/// plays. No moving them afterwards.
struct BlindRank: Codable, Sendable, Equatable {
    static let size = 5

    private(set) var tracks: [GameTrack]
    /// Slot (0 = #1) → index into `tracks`.
    private(set) var slots: [Int?]
    /// Index of the song waiting for a slot.
    private(set) var currentIndex: Int

    init(tracks: [GameTrack]) {
        self.tracks = Array(tracks.prefix(Self.size))
        slots = Array(repeating: nil, count: Self.size)
        currentIndex = 0
    }

    var current: GameTrack? {
        tracks.indices.contains(currentIndex) ? tracks[currentIndex] : nil
    }

    var isFinished: Bool { currentIndex >= tracks.count }

    func track(inSlot slot: Int) -> GameTrack? {
        guard slots.indices.contains(slot), let index = slots[slot] else { return nil }
        return tracks[index]
    }

    func isOpen(_ slot: Int) -> Bool {
        slots.indices.contains(slot) && slots[slot] == nil
    }

    /// Places the current song; false if the slot is taken or the game is over.
    @discardableResult
    mutating func place(inSlot slot: Int) -> Bool {
        guard !isFinished, isOpen(slot) else { return false }
        slots[slot] = currentIndex
        currentIndex += 1
        return true
    }

    /// Song IDs from #1 down.
    var ranking: [String] {
        slots.compactMap { $0 }.map { tracks[$0].id }
    }

    /// Restores a finished ranking (a friend's, from a challenge).
    static func finished(tracks: [GameTrack], ranking: [String]) -> BlindRank? {
        var game = BlindRank(tracks: tracks)
        guard ranking.count == game.tracks.count else { return nil }
        for (slot, id) in ranking.enumerated() {
            guard let index = game.tracks.firstIndex(where: { $0.id == id }) else { return nil }
            game.slots[slot] = index
        }
        game.currentIndex = game.tracks.count
        return game
    }

    /// How alike two rankings of the same songs are, 0–100. Based on how far
    /// each song moved (Spearman's footrule), so one swap of neighbours still
    /// reads as a close match.
    static func match(_ a: [String], _ b: [String]) -> Int {
        let n = a.count
        guard n > 1, Set(a) == Set(b), b.count == n else { return 0 }
        var position: [String: Int] = [:]
        for (index, id) in b.enumerated() { position[id] = index }
        let distance = a.enumerated().reduce(0) { sum, item in
            sum + abs(item.offset - (position[item.element] ?? item.offset))
        }
        let worst = (n * n) / 2
        return Int((100 * (1 - Double(distance) / Double(worst))).rounded())
    }

    /// Per song: their rank minus yours (positive = they ranked it lower).
    static func moves(_ mine: [String], _ theirs: [String]) -> [String: Int] {
        var theirPosition: [String: Int] = [:]
        for (index, id) in theirs.enumerated() { theirPosition[id] = index }
        var result: [String: Int] = [:]
        for (index, id) in mine.enumerated() {
            if let other = theirPosition[id] { result[id] = other - index }
        }
        return result
    }

    static func matchLine(_ percent: Int) -> String {
        switch percent {
        case 100: return "Same brain."
        case 80...: return "Basically twins."
        case 60..<80: return "Mostly in sync."
        case 40..<60: return "Agree to disagree."
        case 20..<40: return "Very different ears."
        default: return "Opposite days."
        }
    }
}

// MARK: - Challenges

/// A finished game sent to a friend: the same songs and clips, plus how the
/// sender did. Travels inside a link, so no server is needed; the friend
/// must be on the same music server for the songs to play.
struct GameChallenge: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable {
        case snippet
        case blindRank
        case karaoke
    }

    /// Karaoke: the song as it was sung.
    struct Karaoke: Codable, Sendable, Equatable {
        /// `KaraokeDifficulty` raw value.
        var difficulty: String
        /// Semitones the key was moved.
        var key: Int = 0
        var title: String
        var artist: String
    }

    struct Round: Codable, Sendable, Equatable {
        var id: String
        /// Clip start, tenths of a second (keeps the link short).
        var t: Int
        var kind: SnippetRoundKind?
        var rarity: GameRarity?
    }

    var v: Int = 1
    var kind: Kind
    var rounds: [Round]
    /// Sender's display name.
    var from: String
    /// Short fingerprint of the sender's server.
    var server: String
    /// Snippet: points per round. Blind Rank: unused.
    var points: [Int] = []
    /// Snippet: reveal step per round (-1 = missed).
    var steps: [Int] = []
    /// Blind Rank: song IDs from #1 down.
    var ranking: [String] = []
    var choices: Bool = false
    /// "Daily #12" etc.
    var label: String?
    /// Karaoke only. Points hold the score × 100.
    var karaoke: Karaoke?

    var total: Int { points.reduce(0, +) }

    static let scheme = "drome"
    static let host = "game"

    /// `drome://game?c=…` (base64url JSON).
    var url: URL? {
        guard let token = encodedToken else { return nil }
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = Self.host
        components.queryItems = [URLQueryItem(name: "c", value: token)]
        return components.url
    }

    var encodedToken: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return nil }
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(token: String) -> GameChallenge? {
        var base64 = token
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64.append("=") }
        guard let data = Data(base64Encoded: base64),
              let challenge = try? JSONDecoder().decode(GameChallenge.self, from: data),
              challenge.v == 1, !challenge.rounds.isEmpty
        else { return nil }
        // Clip starts within a long song (tenths of a second, up to 2 hours).
        guard challenge.rounds.allSatisfy({ (0...72_000).contains($0.t) && !$0.id.isEmpty }),
              Set(challenge.rounds.map(\.id)).count == challenge.rounds.count
        else { return nil }
        switch challenge.kind {
        case .snippet:
            guard challenge.rounds.count <= 20,
                  challenge.points.count == challenge.rounds.count,
                  challenge.steps.isEmpty || challenge.steps.count == challenge.rounds.count,
                  challenge.points.allSatisfy({ (0...10_000).contains($0) })
            else { return nil }
        case .blindRank:
            // The ranking is the same five songs, each once.
            guard challenge.rounds.count == BlindRank.size,
                  challenge.ranking.count == BlindRank.size,
                  Set(challenge.ranking) == Set(challenge.rounds.map(\.id))
            else { return nil }
        case .karaoke:
            // One song, one score out of 100.00.
            guard challenge.rounds.count == 1,
                  challenge.points.count == 1,
                  (0...10_000).contains(challenge.points[0]),
                  let karaoke = challenge.karaoke,
                  ["easy", "normal", "hard"].contains(karaoke.difficulty),
                  (-6...6).contains(karaoke.key),
                  karaoke.title.count <= 200, karaoke.artist.count <= 200
            else { return nil }
        }
        return challenge
    }

    /// Reads `drome://game?c=…` or any https link carrying `c=` (share pages).
    static func from(url: URL) -> GameChallenge? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let token = components.queryItems?.first(where: { $0.name == "c" })?.value
        else { return nil }
        if url.scheme == scheme, url.host != host { return nil }
        return decode(token: token)
    }

    /// Short, stable, not reversible: lets the receiver tell "same server".
    static func serverFingerprint(_ serverKey: String) -> String {
        String(format: "%08llx", GameRandom.seed("server|" + serverKey.lowercased()) & 0xFFFF_FFFF)
    }
}

// MARK: - Party (one phone, same room)

/// Pass-and-play scoring: whoever buzzes first answers; a wrong answer
/// locks that player out of the round and costs a little.
struct PartyScoreboard: Codable, Sendable, Equatable {
    struct Player: Codable, Sendable, Equatable, Identifiable {
        var id: Int
        var name: String
        var score: Int = 0
    }

    static let wrongPenalty = 100

    private(set) var players: [Player]
    /// Players who already missed this round.
    private(set) var lockedOut: Set<Int> = []

    init(names: [String]) {
        players = names.enumerated().map { Player(id: $0.offset, name: $0.element) }
    }

    func canBuzz(_ id: Int) -> Bool {
        players.contains { $0.id == id } && !lockedOut.contains(id)
    }

    var everyoneLockedOut: Bool { lockedOut.count >= players.count }

    mutating func answered(_ id: Int, correct: Bool, points: Int) {
        guard let index = players.firstIndex(where: { $0.id == id }) else { return }
        if correct {
            players[index].score += points
        } else {
            players[index].score = max(0, players[index].score - Self.wrongPenalty)
            lockedOut.insert(id)
        }
    }

    mutating func nextRound() {
        lockedOut = []
    }

    /// Highest score first; ties keep seat order.
    var standings: [Player] {
        players.enumerated()
            .sorted { $0.element.score != $1.element.score ? $0.element.score > $1.element.score : $0.offset < $1.offset }
            .map(\.element)
    }
}
