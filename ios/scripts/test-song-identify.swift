import Foundation

// Compiled with Drome/Shared/SongIdentifyMatching.swift + AlbumCompletion.swift:
//   ios/scripts/run-song-identify-tests.sh

@main
struct SongIdentifyTests {
    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        if !condition {
            failures += 1
            print("FAIL: \(message)")
        }
    }

    typealias C = SongIdentifyMatching.Candidate

    static func main() {
        // Search titles drop decorations.
        check(SongIdentifyMatching.searchTitle("Get Lucky (feat. Pharrell Williams)") == "Get Lucky", "feat brackets")
        check(SongIdentifyMatching.searchTitle("Heroes - 2017 Remaster") == "Heroes", "dash suffix")
        check(SongIdentifyMatching.searchTitle("(Untitled)") == "(Untitled)", "keeps a title that is all brackets")
        check(SongIdentifyMatching.leadArtist("Daft Punk feat. Pharrell Williams") == "Daft Punk", "lead artist")
        check(SongIdentifyMatching.libraryQueries(title: "Get Lucky (Radio Edit)", artist: "Daft Punk & Pharrell")
              == ["Get Lucky Daft Punk", "Get Lucky"], "library queries")
        check(SongIdentifyMatching.spotifyQueries(title: "Get Lucky", artist: "Daft Punk", isrc: "USQX91300108").first
              == "isrc:USQX91300108", "isrc first")

        // Matching.
        let library = [
            C(id: "1", title: "Get Lucky", artist: "Daft Punk"),
            C(id: "2", title: "Get Lucky", artist: "Some Cover Band"),
            C(id: "3", title: "Lose Yourself to Dance", artist: "Daft Punk"),
        ]
        check(SongIdentifyMatching.bestMatch(library, title: "Get Lucky (feat. Pharrell Williams)",
                                             artist: "Daft Punk, Pharrell Williams & Nile Rodgers", isrc: nil)?.id == "1",
              "title + overlapping artist")
        check(SongIdentifyMatching.bestMatch(library, title: "Get Lucky", artist: "Unknown Person", isrc: nil) == nil,
              "same title, other artist → no match")
        check(SongIdentifyMatching.bestMatch([C(id: "x", title: "Totally Different", artist: "Nobody", isrc: ["usqx91300108"])],
                                             title: "Get Lucky", artist: "Daft Punk", isrc: "USQX91300108")?.id == "x",
              "isrc wins, case-insensitive")
        check(SongIdentifyMatching.bestMatch([C(id: "w", title: "Blinding Lights", artist: "The Weeknd")],
                                             title: "Blinding Lights", artist: "Weeknd", isrc: nil)?.id == "w",
              "leading 'The' ignored")
        check(SongIdentifyMatching.artistsOverlap("Simon & Garfunkel", "Simon and Garfunkel"), "& vs and")
        check(!SongIdentifyMatching.artistsOverlap("Adele", "Coldplay"), "different artists")

        // Shazam links.
        let share = "I used Shazam to discover Blinding Lights by The Weeknd. https://www.shazam.com/track/498467405/blinding-lights"
        check(SongIdentifyMatching.shazamLink(in: share)?.host == "www.shazam.com", "link found")
        if let url = SongIdentifyMatching.shazamLink(in: share) {
            check(SongIdentifyMatching.shazamTrackID(from: url) == "498467405", "track id")
        }
        let song = SongIdentifyMatching.sharedSong(in: share)
        check(song?.title == "Blinding Lights" && song?.artist == "The Weeknd", "share text → \(String(describing: song))")
        check(SongIdentifyMatching.shazamTrackID(from: URL(string: "https://www.shazam.com/song/1488408568/blinding-lights")!) == nil,
              "song/ links aren't track ids")
        check(SongIdentifyMatching.shazamLink(in: "see https://example.com/track/1") == nil, "non-shazam ignored")
        let page = SongIdentifyMatching.songFromPageTitle("Blinding Lights - The Weeknd: Song Lyrics, Music Videos & Concerts")
        check(page?.title == "Blinding Lights" && page?.artist == "The Weeknd", "page title → \(String(describing: page))")

        if failures == 0 {
            print("song identify tests passed")
        } else {
            print("\(failures) failure(s)")
            exit(1)
        }
    }
}
