import Foundation

// Cover Peek: an album cover from the library hides under a grid of tiles.
// Flip tiles to peek, then pick the album from four. The first tile is free;
// every tile after it and every wrong guess lowers what the round is worth,
// and a wrong guess opens one more tile for nothing.

struct PeekAlbum: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var title: String
    var artist: String
    var coverArt: String?
    var year: Int?
    var genre: String?
    var songCount: Int?
}

struct PeekRound: Identifiable, Equatable, Sendable {
    let id: Int
    var album: PeekAlbum
    /// Four albums, the answer among them.
    var choices: [PeekAlbum]
}

enum PeekScoring {
    /// Tiles across (and down) the cover.
    static let side = 4
    static var tileCount: Int { side * side }
    static let full = 1000
    static let tileCost = 50
    static let wrongCost = 300
    /// A right answer is always worth something.
    static let floor = 50
    static let roundCount = 6

    /// What naming the album is worth now.
    static func worth(flipped: Int, wrong: Int) -> Int {
        max(floor, full - tileCost * max(0, flipped - 1) - wrongCost * wrong)
    }

    /// The round's square in the results grid (the Snippet colours): a few
    /// tiles green, more gold, most orange, a miss dark.
    static func step(points: Int?) -> Int {
        guard let points else { return -1 }
        switch points {
        case 900...: return 0
        case 650...: return 1
        default: return 3
        }
    }

    static func xp(total: Int) -> Int {
        max(10, total / 10)
    }

    static func headline(total: Int, rounds: Int) -> String {
        let average = rounds > 0 ? total / rounds : 0
        switch average {
        case 850...: return "Eagle eyes. You barely had to look."
        case 650...: return "Sharp. A few tiles and you had it."
        case 400...: return "Not bad. Some covers needed a closer look."
        default: return "Those covers kept their secrets."
        }
    }

    static func shareText(total: Int, steps: [Int]) -> String {
        let grid = steps.map { step -> String in
            switch step {
            case 0: return "🟩"
            case 1...2: return "🟨"
            case 3...: return "🟧"
            default: return "⬛"
            }
        }.joined()
        return "🖼️ \(total.formatted()) pts in Boop Cover Peek\n\(grid)\nName the album from a few tiles."
    }
}

/// One round in play: the open tiles and the choices ruled out.
struct PeekBoard: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case right(points: Int)
        /// A wrong guess: that choice is out and one more tile opened free.
        case wrong(opened: Int?)
        /// Wrong with only one choice left, or given up.
        case missed
    }

    let answerID: String
    let choiceIDs: [String]
    /// Open tiles, in the order they opened.
    private(set) var opened: [Int] = []
    /// Tiles the player flipped (the free ones from wrong guesses don't count).
    private(set) var paid = 0
    private(set) var wrong: [String] = []
    private(set) var ending: Outcome?

    init(round: PeekRound) {
        answerID = round.album.id
        choiceIDs = round.choices.map(\.id)
    }

    var isOver: Bool { ending != nil }
    /// A guess needs at least one tile to go on.
    var canGuess: Bool { !opened.isEmpty && !isOver }
    var worth: Int { PeekScoring.worth(flipped: paid, wrong: wrong.count) }
    var closed: [Int] { (0..<PeekScoring.tileCount).filter { !opened.contains($0) } }

    @discardableResult
    mutating func flip(_ tile: Int) -> Bool {
        guard !isOver, (0..<PeekScoring.tileCount).contains(tile), !opened.contains(tile) else { return false }
        opened.append(tile)
        paid += 1
        return true
    }

    mutating func guess(_ id: String, random: inout GameRandom) -> Outcome? {
        guard canGuess, choiceIDs.contains(id), !wrong.contains(id) else { return nil }
        if id == answerID {
            let outcome = Outcome.right(points: worth)
            ending = outcome
            return outcome
        }
        wrong.append(id)
        if choiceIDs.count - wrong.count <= 1 {
            ending = .missed
            return .missed
        }
        let free = Self.freeTile(opened: opened, random: &random)
        if let free { opened.append(free) }
        return .wrong(opened: free)
    }

    mutating func giveUp() {
        guard !isOver else { return }
        ending = .missed
    }

    /// A closed tile beside an open one, so the free peek widens the view;
    /// any closed tile when none borders.
    static func freeTile(opened: [Int], random: inout GameRandom) -> Int? {
        let side = PeekScoring.side
        let open = Set(opened)
        let closed = (0..<PeekScoring.tileCount).filter { !open.contains($0) }
        guard !closed.isEmpty else { return nil }
        let beside = closed.filter { tile in
            let row = tile / side
            let col = tile % side
            let neighbours = [(row - 1, col), (row + 1, col), (row, col - 1), (row, col + 1)]
            return neighbours.contains { neighbour in
                let (r, c) = neighbour
                return r >= 0 && r < side && c >= 0 && c < side && open.contains(r * side + c)
            }
        }
        let pool = beside.isEmpty ? closed : beside
        return pool[random.int(below: pool.count)]
    }
}

enum PeekDeck {
    /// Fewer songs than this is a single or an EP, which often reuses its
    /// album's cover: two choices with one picture would both be right.
    static let minimumSongs = 4

    /// One album per title and artist ("Album" and "Album (Deluxe)" are one),
    /// each with a cover, a real title and enough songs to be an album.
    static func usable(_ albums: [PeekAlbum]) -> [PeekAlbum] {
        var seen = Set<String>()
        return albums.filter { album in
            guard let cover = album.coverArt, !cover.isEmpty else { return false }
            if let songs = album.songCount, songs < minimumSongs { return false }
            let key = key(album)
            return !key.isEmpty && seen.insert(key).inserted
        }
    }

    static func key(_ album: PeekAlbum) -> String {
        let title = PopularTracks.titleKey(album.title)
        guard !title.isEmpty else { return "" }
        return title + "|" + GameDeck.artistKey(album.artist)
    }

    /// Answers in play order: two albums the listener plays for every one
    /// from the rest of the library, one per artist while there's choice.
    static func answers(played: [PeekAlbum], others: [PeekAlbum], count: Int,
                        random: inout GameRandom) -> [PeekAlbum] {
        guard count > 0 else { return [] }
        let mine = random.shuffled(played)
        let rest = random.shuffled(others)
        var ordered: [PeekAlbum] = []
        var i = 0
        var j = 0
        while i < mine.count || j < rest.count {
            for _ in 0..<2 where i < mine.count {
                ordered.append(mine[i])
                i += 1
            }
            if j < rest.count {
                ordered.append(rest[j])
                j += 1
            }
        }
        var keys = Set<String>()
        var artists = Set<String>()
        var picked: [PeekAlbum] = []
        for album in ordered where picked.count < count {
            let artist = GameDeck.artistKey(album.artist)
            guard !artists.contains(artist), keys.insert(key(album)).inserted else { continue }
            artists.insert(artist)
            picked.append(album)
        }
        // A small library: repeat artists rather than a short game.
        for album in ordered where picked.count < count {
            guard keys.insert(key(album)).inserted else { continue }
            picked.append(album)
        }
        return picked
    }

    /// Three wrong albums: one by the same artist when there is one (an
    /// artist's covers often look alike), then the same genre or era, and
    /// never another copy of the answer.
    static func distractors(for answer: PeekAlbum, from pool: [PeekAlbum], count: Int = 3,
                            random: inout GameRandom) -> [PeekAlbum] {
        let answerArtist = GameDeck.artistKey(answer.artist)
        var titles: Set<String> = [PopularTracks.titleKey(answer.title)]
        let candidates = random.shuffled(pool).filter { $0.id != answer.id }
        let sameArtist = candidates.filter { GameDeck.artistKey($0.artist) == answerArtist }
        let others = candidates.filter { GameDeck.artistKey($0.artist) != answerArtist }
        func similar(_ album: PeekAlbum) -> Bool {
            if let genre = answer.genre, let other = album.genre,
               genre.caseInsensitiveCompare(other) == .orderedSame { return true }
            if let year = answer.year, let other = album.year, abs(year - other) <= 6 { return true }
            return false
        }
        var picked: [PeekAlbum] = []
        func take(_ list: [PeekAlbum], upTo limit: Int) {
            for album in list where picked.count < limit {
                let title = PopularTracks.titleKey(album.title)
                guard !title.isEmpty, titles.insert(title).inserted else { continue }
                picked.append(album)
            }
        }
        take(sameArtist, upTo: 1)
        take(others.filter(similar) + others.filter { !similar($0) }, upTo: count)
        take(sameArtist, upTo: count)
        return picked
    }

    // MARK: Covers

    /// An 8×8 average hash of a cover's grey thumbnail (64 values, 0…255).
    /// A server's placeholder art is one picture for every album, so two
    /// albums with the same hash are both showing it.
    static func signature(gray: [UInt8]) -> UInt64 {
        guard gray.count == 64 else { return 0 }
        let mean = gray.reduce(0) { $0 + Int($1) } / gray.count
        var hash: UInt64 = 0
        for (index, value) in gray.enumerated() where Int(value) > mean {
            hash |= 1 << UInt64(index)
        }
        return hash
    }

    /// Next to nothing to look at: one flat colour, or nearly.
    static func isFlat(gray: [UInt8]) -> Bool {
        guard !gray.isEmpty else { return true }
        let values = gray.map(Double.init)
        let mean = values.reduce(0, +) / Double(values.count)
        let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
        return variance.squareRoot() < 6
    }

    /// Covers not worth a round: flat ones, ones already known to be a
    /// placeholder, and any picture two albums share. `signatures` are the
    /// pictures to remember as placeholders: shared across different artists
    /// (one artist's albums can share art honestly; a placeholder spans them).
    static func placeholders(_ covers: [(id: String, artist: String, gray: [UInt8])],
                             known: Set<UInt64> = []) -> (ids: Set<String>, signatures: Set<UInt64>) {
        var byHash: [UInt64: [(id: String, artist: String)]] = [:]
        var ids = Set<String>()
        var signatures = Set<UInt64>()
        for cover in covers {
            if isFlat(gray: cover.gray) {
                ids.insert(cover.id)
                continue
            }
            let hash = signature(gray: cover.gray)
            if known.contains(hash) {
                ids.insert(cover.id)
            } else {
                byHash[hash, default: []].append((cover.id, GameDeck.artistKey(cover.artist)))
            }
        }
        for (hash, shared) in byHash where shared.count > 1 {
            ids.formUnion(shared.map(\.id))
            if Set(shared.map(\.artist)).count > 1 { signatures.insert(hash) }
        }
        return (ids, signatures)
    }
}
