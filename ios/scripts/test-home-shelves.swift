import Foundation

// Compiled with the real HomeShelves.swift and NonMusicCatalog.swift;
// minimal stand-ins for the app's models (only the fields they read).

struct Song: Hashable {
    let id: String
    var albumId: String?
}

struct Album: Hashable {
    let id: String
    var name: String = ""
    var artist: String?
    var genre: String?
}

struct Artist: Hashable {
    let id: String
    var name: String
    var albumCount: Int?
}

struct DailyMix: Hashable {
    var id: String
    var songs: [Song]
}

extension Notification.Name {
    static let dromeListenCatalogChanged = Notification.Name("test.listenCatalogChanged")
}

@main
enum HomeShelvesTests {
    static var failures = 0

    static func check(_ condition: Bool, _ label: String) {
        if condition {
            print("ok   \(label)")
        } else {
            failures += 1
            print("FAIL \(label)")
        }
    }

    typealias Plays = FavoriteArtists.Plays

    static func plays(_ id: String?, _ name: String?, album: String = "al", count: Int,
                      genre: String? = nil, title: String? = nil, cover: String? = nil) -> Plays {
        Plays(artistId: id, artist: name, albumId: album, album: title, genre: genre,
              cover: cover, count: count)
    }

    static func main() {
        favoriteChecks()
        randomChecks()
        if failures > 0 {
            print("\(failures) failure(s)")
            exit(1)
        }
        print("home shelves tests passed")
    }

    static func favoriteChecks() {
        let listen = NonMusicCatalog()

        // Server counts and phone history are the same plays when scrobbled:
        // the larger count wins, never the sum.
        let local = [
            plays("a1", "Phoebe Bridgers", album: "p1", count: 30, cover: "al-p1"),
            plays("a1", "Phoebe Bridgers", album: "p2", count: 10, cover: "al-p2"),
            plays("a2", "Big Thief", album: "b1", count: 25),
            plays("a3", "Carter Vail feat. Someone", album: "c1", count: 6),
            plays("a3", "Carter Vail", album: "c2", count: 9),
        ]
        let server = [
            plays("a1", "Phoebe Bridgers", album: "p1", count: 35),
            plays("a2", "Big Thief", album: "b1", count: 20),
            plays("a4", "Bon Iver", album: "i1", count: 50, cover: "al-i1"),
        ]
        let ranked = FavoriteArtists.rank(local: local, server: server, listen: listen)
        check(ranked.map(\.id) == ["a4", "a1", "a2", "a3"], "most played first: \(ranked.map(\.id))")
        check(ranked.first { $0.id == "a1" }?.plays == 40, "phone's 40 beats the server's 35 (no sum)")
        check(ranked.first { $0.id == "a2" }?.plays == 25, "phone's 25 beats the server's 20")
        check(ranked.first { $0.id == "a4" }?.plays == 50, "server-only artist counts")
        check(ranked.first { $0.id == "a3" }?.name == "Carter Vail",
              "the credit played most names the artist, not \"feat.\"")
        check(ranked.first { $0.id == "a1" }?.cover == "al-p1", "cover is the most played album's")
        check(ranked.allSatisfy { $0.photo == nil && !$0.photoChecked }, "photos are looked up later")

        // Compilations, nameless and id-less credits never get a circle.
        let noise = [
            plays("va", "Various Artists", count: 99),
            plays("u1", "[Unknown Artist]", count: 99),
            plays("u2", "", count: 99),
            plays(nil, "No Id", count: 99),
            plays("z", "Zero", count: 0),
            plays("a5", "Real One", count: 2),
        ]
        check(FavoriteArtists.rank(local: noise, server: [], listen: listen).map(\.id) == ["a5"],
              "compilations, unknowns, missing ids and zero counts are skipped")

        // Meditation and books never count, whichever way they're known.
        let catalog = NonMusicCatalog()
        catalog.replace(.meditation, with: [.init(albumID: "med-1", artist: "Tara Brach")])
        let calm = [
            plays("t1", "Tara Brach", album: "med-2", count: 80),
            plays("t2", "Calm Co", album: "x1", count: 70, genre: "Meditation"),
            plays("t3", "Sleep Lab", album: "x2", count: 60, title: "Guided Sleep for Kids"),
            plays("t4", "Somebody", album: "med-1", count: 50),
            plays("t5", "Reader", album: "x3", count: 40, genre: "Audiobook"),
            plays("a1", "Phoebe Bridgers", album: "p1", count: 5),
        ]
        check(FavoriteArtists.rank(local: calm, server: calm, listen: catalog).map(\.id) == ["a1"],
              "Listen teachers, Listen albums and meditation / book genres or titles never rank")

        let many = (0..<30).map { plays("x\($0)", "Artist \($0)", count: 100 - $0) }
        let capped = FavoriteArtists.rank(local: many, server: [], listen: listen)
        check(capped.count == FavoriteArtists.limit && capped.first?.id == "x0", "capped at the limit, top kept")

        let ties = [plays("b", "Beta", count: 3), plays("a", "alpha", count: 3)]
        check(FavoriteArtists.rank(local: ties, server: [], listen: listen).map(\.name) == ["alpha", "Beta"],
              "ties sort by name, ignoring case")
    }

    static func randomChecks() {
        let listen = NonMusicCatalog()
        listen.replace(.audiobooks, with: [.init(albumID: "book-1", artist: "Some Author")])
        let albums = [
            Album(id: "r1", name: "In Rainbows", artist: "Radiohead", genre: "Alternative"),
            Album(id: "r2", name: "Deep Sleep Meditation", artist: "Calm Co", genre: "New Age"),
            Album(id: "r3", name: "Body Scan Basics", artist: "Rest Lab"),
            Album(id: "book-1", name: "A Novel", artist: "Some Author"),
            Album(id: "r4", name: "Calm Mornings", artist: "Waves", genre: "Relaxation"),
            Album(id: "r1", name: "In Rainbows", artist: "Radiohead", genre: "Alternative"),
            Album(id: "r5", name: "   ", artist: "Nameless"),
            Album(id: "r6", name: "Blonde", artist: "Frank Ocean", genre: "R&B"),
        ]
        let dealt = RandomAlbums.pick(albums, listen: listen)
        check(dealt.map(\.id) == ["r1", "r6"],
              "random albums: no meditation, sleep, book, repeat or nameless album: \(dealt.map(\.id))")

        let lots = (0..<50).map { Album(id: "a\($0)", name: "Album \($0)", artist: "Band") }
        let capped = RandomAlbums.pick(lots, listen: listen)
        check(capped.count == RandomAlbums.limit && capped.first?.id == "a0",
              "a hand on screen keeps its order when filtered again, capped")

        // Each launch deals a new hand: shuffled on the phone too, so a
        // server that repeats its "random" list still shows something new.
        var first = SeededGenerator(seed: 1)
        var second = SeededGenerator(seed: 2)
        let handA = RandomAlbums.deal(lots, listen: listen, using: &first)
        let handB = RandomAlbums.deal(lots, listen: listen, using: &second)
        check(handA.count == RandomAlbums.limit && handB.count == RandomAlbums.limit,
              "a dealt hand is full")
        check(handA.map(\.id) != handB.map(\.id),
              "the same server list deals a different hand: \(handA.prefix(3).map(\.id)) vs \(handB.prefix(3).map(\.id))")
        check(handA.map(\.id) != capped.map(\.id), "a hand isn't just the server's first albums")
        var third = SeededGenerator(seed: 3)
        let shuffled = RandomAlbums.deal(albums, listen: listen, using: &third)
        check(shuffled.count == 2 && Set(shuffled.map(\.id)) == ["r1", "r6"],
              "a shuffled hand still drops meditation, books, repeats and nameless albums: \(shuffled.map(\.id))")
        check(RandomAlbums.deal(lots, listen: listen).count == RandomAlbums.limit,
              "the app's deal (system randomness) is full too")
    }
}

/// SplitMix64: the same seed deals the same hand, so the checks repeat.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
