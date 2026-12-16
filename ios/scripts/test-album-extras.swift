import Foundation

// Album page extras: popular-song stars (PopularTracks) and wishlist songs
// still on their way (WishlistPending). Compiled with the real AlbumExtras.swift.

@main
struct AlbumExtrasTests {
    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        if condition {
            print("  ok  \(message)")
        } else {
            failures += 1
            print("  FAIL \(message)")
        }
    }

    typealias T = PopularTracks.Track

    static func main() {
        print("title keys")
        check(PopularTracks.titleKey("Hey Jude (Remastered 2015)") == "heyjude", "bracketed version dropped")
        check(PopularTracks.titleKey("Hey Jude - 2015 Remaster") == "heyjude", "dash suffix dropped")
        check(PopularTracks.titleKey("Señorita feat. Someone") == "senorita", "feature + accent folded")
        check(PopularTracks.titleKey("Don't Stop Me Now") == "dontstopmenow", "apostrophe dropped")
        check(PopularTracks.titleKey("HUMBLE.") == "humble", "punctuation dropped")

        print("popular picks")
        let album = (1...12).map { T(id: "a\($0)", title: "Song \($0)") }
        let top = [T(id: "a5", title: "Song 5"), T(id: "x1", title: "Elsewhere"), T(id: "a2", title: "Song 2")]
        check(PopularTracks.pick(album: album, top: top) == ["a5", "a2"], "ranked album tracks, best first")
        check(PopularTracks.pick(album: album, top: []).isEmpty, "no ranking, no stars")

        let manyTop = (1...12).map { T(id: "a\($0)", title: "Song \($0)") }
        check(PopularTracks.pick(album: album, top: manyTop).count == 5, "capped at five on a 12-track album")
        let ep = (1...4).map { T(id: "e\($0)", title: "Track \($0)") }
        check(PopularTracks.pick(album: ep, top: ep).count == 2, "a third (rounded up) on a 4-track EP")
        let single = [T(id: "s1", title: "Only")]
        check(PopularTracks.pick(album: single, top: single) == ["s1"], "a single can get its star")

        let original = [T(id: "orig7", title: "Hey Jude"), T(id: "orig8", title: "Revolution")]
        let rankedFromBestOf = [T(id: "best3", title: "Hey Jude (Remastered 2015)")]
        check(PopularTracks.pick(album: original, top: rankedFromBestOf) == ["orig7"],
              "matches by title when the ranked copy is on a best-of")

        let deluxe = [T(id: "d1", title: "Hit"), T(id: "d2", title: "Hit (Live)"), T(id: "d3", title: "Other")]
        check(PopularTracks.pick(album: deluxe, top: [T(id: "d1", title: "Hit")]) == ["d1"],
              "a second copy of the same song isn't starred too")

        let deep = (1...30).map { T(id: "t\($0)", title: "Tune \($0)") }
        let lowRanked = Array(deep.prefix(25))
        let farAlbum = [T(id: "t25", title: "Tune 25"), T(id: "t24", title: "Tune 24")]
        check(PopularTracks.pick(album: farAlbum, top: lowRanked).isEmpty, "songs past the top 20 don't count")

        check(PopularTracks.isCompilationArtist("Various Artists"), "Various Artists is a compilation")
        check(!PopularTracks.isCompilationArtist("Queen"), "a real artist isn't")

        print("wishlist pending")
        func wish(_ id: Int64, _ title: String, album: String = "Abbey Road", artist: String = "The Beatles",
                  status: String? = "queued", acquired: Bool = false, kind: String = "track") -> WishlistPending.Wish {
            WishlistPending.Wish(id: id, kind: kind, title: title, artist: artist, album: album,
                                 status: status, acquired: acquired)
        }
        let wishes = [
            wish(1, "Come Together"),
            wish(2, "Something", status: "downloading"),
            wish(3, "Oh! Darling", status: "failed"),
            wish(4, "Octopus's Garden", status: "skipped"),
            wish(5, "Here Comes the Sun", status: "done", acquired: true),
            wish(6, "Because", album: "Abbey Road (Super Deluxe Edition)", status: nil),
            wish(7, "Let It Be", album: "Let It Be"),
            wish(8, "Golden Slumbers", artist: "Someone Else"),
            wish(9, "Sun King", kind: "album"),
            wish(10, "I Want You (She's So Heavy)"),
        ]
        let pending = WishlistPending.forAlbum(
            wishes, albumName: "Abbey Road", albumArtist: "The Beatles",
            ownedTitles: ["I Want You (She's So Heavy)"])
        let ids = pending.map(\.id)
        check(ids == [1, 2, 6], "queued, downloading and waiting tracks for this album only (got \(ids))")
        check(!ids.contains(3) && !ids.contains(4), "failed and skipped wishes stay off")
        check(!ids.contains(5), "arrived wishes stay off")
        check(!ids.contains(7) && !ids.contains(8), "other albums and other artists stay off")
        check(!ids.contains(9), "whole-album wishes aren't track rows")
        check(!ids.contains(10), "a song the album already has stays off")

        let compilation = WishlistPending.forAlbum(
            [wish(11, "Track", album: "Now 99", artist: "Anyone")],
            albumName: "Now 99", albumArtist: "Various Artists", ownedTitles: [])
        check(compilation.map(\.id) == [11], "compilations match on the album name alone")

        print(failures == 0 ? "\nAll album extras tests passed." : "\n\(failures) failure(s).")
        exit(failures == 0 ? 0 : 1)
    }
}
