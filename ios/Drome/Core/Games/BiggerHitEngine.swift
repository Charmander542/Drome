import Foundation

// Rules for Bigger Hit: two songs from your library, pick the one that's
// bigger worldwide. Right keeps the bigger song and brings in a new one;
// one wrong pick ends the run. Pure Foundation for the swiftc test runner.

/// A song and its worldwide score (`SongPopularity`).
struct HitCard: Equatable, Hashable, Sendable, Identifiable {
    var track: GameTrack
    var rank: Int

    var id: String { track.id }
}

struct BiggerHitRun: Equatable, Sendable {
    struct Round: Equatable, Sendable {
        var top: HitCard
        var bottom: HitCard
        var pickedID: String
        var right: Bool
        /// Neither score was showing (the opening pair, or after a retirement).
        var fresh: Bool

        var picked: HitCard { pickedID == top.id ? top : bottom }
        var other: HitCard { pickedID == top.id ? bottom : top }
        var bigger: HitCard { top.rank >= bottom.rank ? top : bottom }
    }

    /// A song that stays this many rounds after winning retires, and two new
    /// songs come in. Otherwise a run's biggest song would sit there forever
    /// and every answer would be "the one that stayed".
    static let maxDefenses = 3

    /// The song that stayed, score showing (unless the pair is fresh).
    private(set) var top: HitCard
    /// The new song.
    private(set) var bottom: HitCard
    private(set) var streak = 0
    private(set) var rounds: [Round] = []
    private(set) var isOver = false
    /// Neither score is showing yet.
    private(set) var isFreshPair = true
    /// Rounds the top song has stayed since it won its spot.
    private(set) var defenses = 0

    init(top: HitCard, bottom: HitCard) {
        self.top = top
        self.bottom = bottom
    }

    var cards: [HitCard] { [top, bottom] }

    /// The bigger of the two; a tie counts for both.
    func isBigger(_ id: String) -> Bool {
        guard id == top.id || id == bottom.id else { return false }
        let picked = id == top.id ? top : bottom
        let other = id == top.id ? bottom : top
        return picked.rank >= other.rank
    }

    /// The song that stays if the pick is right (the picked one on a tie).
    func survivor(picking id: String) -> HitCard {
        id == top.id ? top : bottom
    }

    /// Whether a right pick of `id` retires it (two new songs next).
    func retires(picking id: String) -> Bool {
        !isFreshPair && id == top.id && defenses + 1 >= Self.maxDefenses
    }

    /// The song that stays on a right answer, before anyone picks.
    var winner: HitCard { top.rank >= bottom.rank ? top : bottom }

    /// Whether the next round is two new songs, if the right one is picked.
    var nextIsFreshPair: Bool { retires(picking: winner.id) }

    /// Locks in a pick and returns whether it was right.
    @discardableResult
    mutating func pick(_ id: String) -> Bool {
        guard !isOver, id == top.id || id == bottom.id else { return false }
        let right = isBigger(id)
        rounds.append(Round(top: top, bottom: bottom, pickedID: id, right: right, fresh: isFreshPair))
        guard right else {
            isOver = true
            return false
        }
        streak += 1
        if !isFreshPair && id == top.id {
            defenses += 1
        } else {
            defenses = 0
        }
        return true
    }

    /// After a right pick: whether the song that stayed is retiring.
    var isRetiring: Bool {
        guard !isOver, let last = rounds.last, last.right else { return false }
        return defenses >= Self.maxDefenses
    }

    /// The next round: the picked song moves to the top (its score now
    /// known) and `next` comes in below.
    mutating func bringIn(_ next: HitCard) {
        guard !isOver, let last = rounds.last, last.right, !isRetiring else { return }
        top = last.picked
        bottom = next
        isFreshPair = false
    }

    /// The next round after a retirement: two new songs, no scores showing.
    mutating func freshPair(_ first: HitCard, _ second: HitCard) {
        guard !isOver else { return }
        top = first
        bottom = second
        isFreshPair = true
        defenses = 0
    }

    /// The biggest song of the run so far.
    var biggestSeen: HitCard {
        (rounds.flatMap { [$0.top, $0.bottom] } + cards).max { $0.rank < $1.rank } ?? top
    }
}

enum BiggerHitDeck {
    /// How far apart two scores should be at this streak: wide early, closer
    /// (and so harder) as the run goes on.
    static func gapBand(streak: Int) -> ClosedRange<Int> {
        switch streak {
        case ..<3: return 150_000...1_000_000
        case ..<6: return 100_000...400_000
        case ..<10: return 60_000...280_000
        case ..<15: return 35_000...200_000
        default: return 15_000...140_000
        }
    }

    /// Closer than this is a coin flip; never paired when there's a choice.
    static let nearTie = 5_000

    /// Titles that aren't really their own song ("Intro", "Song (Reprise)",
    /// a karaoke track): a score for them would be the original's.
    static func isPlayable(_ track: GameTrack) -> Bool {
        let words = Set(LyricsFuzzySearch.tokens(from: track.title))
        return words.isDisjoint(with: ["intro", "outro", "interlude", "reprise", "skit", "karaoke", "instrumental"])
    }

    /// Index in `cards` of the next song to face `standing`: by another
    /// artist, a gap inside `gapBand(streak:)`, bigger about half the time so
    /// the song that stayed isn't always the answer. Falls back to the
    /// hardest pair that's too easy, then the widest that's too close.
    static func pickIndex(
        from cards: [HitCard],
        against standing: HitCard,
        streak: Int,
        random: inout GameRandom
    ) -> Int? {
        let others = cards.indices.filter { cards[$0].id != standing.id }
        guard !others.isEmpty else { return nil }
        let artist = GameDeck.artistKey(standing.track.artist)
        let otherArtists = others.filter { GameDeck.artistKey(cards[$0].track.artist) != artist }
        let candidates = otherArtists.isEmpty ? others : otherArtists
        func gap(_ index: Int) -> Int { abs(cards[index].rank - standing.rank) }

        let band = gapBand(streak: streak)
        let inBand = candidates.filter { band.contains(gap($0)) }
        if !inBand.isEmpty {
            let bigger = inBand.filter { cards[$0].rank > standing.rank }
            let smaller = inBand.filter { cards[$0].rank < standing.rank }
            let side: [Int]
            if bigger.isEmpty {
                side = smaller
            } else if smaller.isEmpty {
                side = bigger
            } else {
                side = random.unit() < 0.5 ? bigger : smaller
            }
            return side[random.int(below: side.count)]
        }
        if let hardest = candidates.filter({ gap($0) > band.upperBound }).min(by: { gap($0) < gap($1) }) {
            return hardest
        }
        let clear = candidates.filter { gap($0) >= nearTie }
        return (clear.isEmpty ? candidates : clear).max { gap($0) < gap($1) }
    }

    /// Two indices for a fresh pair (the opening, or after a retirement).
    static func pairIndices(from cards: [HitCard], streak: Int, random: inout GameRandom) -> (Int, Int)? {
        guard cards.count >= 2 else { return nil }
        let first = random.int(below: cards.count)
        guard let second = pickIndex(from: cards, against: cards[first], streak: streak, random: &random) else {
            return nil
        }
        return (first, second)
    }

    /// XP for a run.
    static func xp(streak: Int) -> Int {
        max(10, streak * 20)
    }

    static func headline(streak: Int) -> String {
        switch streak {
        case 0: return "Tricky first pair. Go again?"
        case 1...3: return "Warming up."
        case 4...7: return "Good ears for a hit."
        case 8...14: return "You know your charts."
        default: return "Chart brain. Unreal."
        }
    }

    /// The share line.
    static func shareText(streak: Int, best: Int?) -> String {
        var text = "🔥 \(streak) in a row in Boop Bigger Hit"
        if let best, best > streak { text += " (best \(best))" }
        return text + ". Which song is bigger worldwide?"
    }
}
