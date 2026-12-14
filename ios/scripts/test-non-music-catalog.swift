import Foundation

// Compiled with the real NonMusicCatalog.swift; minimal stand-ins for the
// app's models (only the fields the catalog reads).

struct Song: Hashable {
    let id: String
    var albumId: String?
    var artist: String?
}

struct Album: Hashable {
    let id: String
    var artist: String?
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
enum NonMusicCatalogTests {
    static var failures = 0

    static func check(_ condition: Bool, _ label: String) {
        if condition {
            print("ok   \(label)")
        } else {
            failures += 1
            print("FAIL \(label)")
        }
    }

    static func main() {
        let catalog = NonMusicCatalog()
        let tune = Song(id: "s1", albumId: "music-1", artist: "Phoebe Bridgers")
        let calm = Song(id: "s2", albumId: "med-1", artist: "Headspace")
        let chapter = Song(id: "s3", albumId: "book-1", artist: "Some Author")
        let loose = Song(id: "s4", albumId: nil, artist: "Headspace")

        check(catalog.music([tune, calm]) == [tune, calm], "empty catalog passes everything")
        check(catalog.fingerprint.isEmpty, "empty catalog has no fingerprint")

        var posts = 0
        let token = NotificationCenter.default.addObserver(
            forName: .dromeListenCatalogChanged, object: nil, queue: nil) { _ in posts += 1 }
        defer { NotificationCenter.default.removeObserver(token) }

        catalog.replace(.meditation, with: [
            .init(albumID: "med-1", artist: "Headspace"),
            .init(albumID: "med-2", artist: "Headspace"),
            .init(albumID: "med-3", artist: "Various Artists"),
        ])
        catalog.replace(.audiobooks, with: [.init(albumID: "book-1", artist: "Some Author")])
        check(posts == 2, "each change posts once")

        check(catalog.music([tune, calm, chapter, loose]) == [tune, loose],
              "meditation and book tracks drop, music and album-less tracks stay")
        check(catalog.music([Album(id: "music-1"), Album(id: "med-2")]) == [Album(id: "music-1")],
              "meditation albums drop")

        let headspace = Artist(id: "a1", name: "Headspace", albumCount: 2)
        let mixedArtist = Artist(id: "a2", name: "Some Author", albumCount: 3)
        let various = Artist(id: "a3", name: "Various Artists", albumCount: 1)
        let band = Artist(id: "a4", name: "Phoebe Bridgers", albumCount: 4)
        check(catalog.music([headspace, mixedArtist, various, band]) == [mixedArtist, various, band],
              "Listen-only artists drop; artists with music and Various Artists stay")
        check(catalog.isListenArtistName("headspace "), "name check is case / space insensitive")
        check(!catalog.isListenArtistName("Various Artists"), "Various Artists never hidden by name")

        let mixes = [DailyMix(id: "daily-1", songs: [tune, calm, chapter])]
        check(catalog.music(mixes).first?.songs == [tune], "cached mixes lose Listen tracks")

        let stamp = catalog.fingerprint
        catalog.replace(.meditation, with: [
            .init(albumID: "med-2", artist: "Headspace"),
            .init(albumID: "med-1", artist: "Headspace"),
            .init(albumID: "med-3", artist: "Various Artists"),
        ])
        check(catalog.fingerprint == stamp && posts == 2, "same set in another order: same stamp, no post")
        catalog.replace(.meditation, with: [.init(albumID: "med-1", artist: "Headspace")])
        check(catalog.fingerprint != stamp && posts == 3, "smaller set: new stamp, posts")
        check(catalog.music([Song(id: "s5", albumId: "med-2")]).count == 1, "removed pack is music again")
        check(catalog.music([chapter]).isEmpty, "other kind kept when one kind is replaced")

        if failures > 0 {
            print("\(failures) failure(s)")
            exit(1)
        }
        print("all non-music catalog tests passed")
    }
}
