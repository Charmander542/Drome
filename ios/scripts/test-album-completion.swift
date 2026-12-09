import Foundation

// Compiles against AlbumCompletion.swift — do not mirror helpers here.
// Run: ios/scripts/run-album-completion-tests.sh

@main
enum AlbumCompletionTests {
    static var failures = 0
    typealias L = AlbumCompletion.LocalTrack
    typealias R = AlbumCompletion.RemoteTrack
    typealias C = AlbumCompletion.AlbumCandidate

    static func expect(_ cond: Bool, _ message: String) {
        if cond {
            print("PASS  \(message)")
        } else {
            failures += 1
            print("FAIL  \(message)")
        }
    }

    static func expectEqual<V: Equatable>(_ got: V, _ want: V, _ message: String) {
        expect(got == want, "\(message) — got \(got), want \(want)")
    }

    static func missingTitles(_ local: [L], _ remote: [R]) -> [String] {
        AlbumCompletion.missingTracks(local: local, remote: remote).map(\.title)
    }

    static func r(_ title: String, _ track: Int? = nil, disc: Int? = 1, ms: Int? = nil) -> R {
        R(id: "id-\(title)", title: title, disc: disc, track: track, durationMs: ms)
    }

    static func main() {
        print("=== title normalization ===")
        let n = AlbumCompletion.normalizeTitle
        expectEqual(n("Don’t Stop Me Now - Remastered 2011"), n("Don't Stop Me Now"), "dash remaster suffix + curly apostrophe")
        expectEqual(n("Bohemian Rhapsody (2011 Remaster)"), "bohemian rhapsody", "bracket remaster")
        expectEqual(n("Stay (feat. Justin Bieber)"), "stay", "bracket feat.")
        expectEqual(n("Stay feat. Justin Bieber"), "stay", "bare feat.")
        expectEqual(n("Stay [with Justin Bieber]"), "stay", "bracket with")
        expectEqual(n("Café Del Mar"), "cafe del mar", "accents fold")
        expectEqual(n("Rock & Roll"), "rock and roll", "ampersand")
        expectEqual(n("Hey Jude - Mono"), "hey jude", "mono suffix")
        expectEqual(n("Song - Radio Edit"), "song", "radio edit")
        expectEqual(n("Shine On You Crazy Diamond (Pts. 1-5)"), n("Shine On You Crazy Diamond (Pts 1-5)"), "kept bracket text compares")
        expectEqual(n("Paranoid Android - Live"), n("Paranoid Android (Live)"), "live stays, either spelling")
        expect(n("Paranoid Android (Live)") != n("Paranoid Android"), "live is a different recording")
        expect(n("Hurt (Acoustic)") != n("Hurt"), "acoustic is a different recording")
        expect(n("Song (Remix)") != n("Song"), "remix is a different track")
        expectEqual(n("Part 2"), n("Pt. 2"), "pt → part")

        print("=== album titles ===")
        let a = AlbumCompletion.normalizeAlbumTitle
        expectEqual(a("Rumours (Deluxe Edition)", true), "rumours", "deluxe edition dropped for base")
        expectEqual(a("Rumours (Deluxe Edition)", false), "rumours deluxe edition", "deluxe kept for exact")
        expectEqual(a("Abbey Road (Remastered)", false), "abbey road", "remaster dropped even for exact")
        expectEqual(a("Random Access Memories (10th Anniversary Edition)", true), "random access memories",
                    "whole anniversary bracket dropped")
        expectEqual(a("Nevermind - Deluxe Edition", true), "nevermind", "dash edition suffix dropped")
        expectEqual(a("Red (Taylor's Version)", false), "red taylors version", "Taylor's Version is its own album")

        print("=== album pick ===")
        let rumours = C(id: "1", title: "Rumours", artist: "Fleetwood Mac", trackCount: 11)
        let rumoursDeluxe = C(id: "2", title: "Rumours (Super Deluxe)", artist: "Fleetwood Mac", trackCount: 51)
        let tribute = C(id: "3", title: "Rumours", artist: "Tribute Band", trackCount: 11)
        expectEqual(
            AlbumCompletion.pickAlbum([rumoursDeluxe, tribute, rumours], title: "Rumours", artist: "Fleetwood Mac", localTrackCount: 7),
            .match(rumours), "exact title beats deluxe; wrong artist ignored")
        expectEqual(
            AlbumCompletion.pickAlbum([rumours, rumoursDeluxe], title: "Rumours (Super Deluxe)", artist: "Fleetwood Mac", localTrackCount: 20),
            .match(rumoursDeluxe), "library deluxe picks Spotify deluxe")
        let clean = C(id: "4", title: "Rumours", artist: "Fleetwood Mac", trackCount: 11)
        expectEqual(
            AlbumCompletion.pickAlbum([rumours, clean], title: "Rumours", artist: "Fleetwood Mac", localTrackCount: 9),
            .match(rumours), "duplicate listing (explicit/clean) is not a choice")
        let rumours12 = C(id: "5", title: "Rumours", artist: "Fleetwood Mac", trackCount: 12)
        expectEqual(
            AlbumCompletion.pickAlbum([rumours12, rumours], title: "Rumours", artist: "Fleetwood Mac", localTrackCount: 11),
            .choose([rumours, rumours12]), "two same-title editions → choose, full-count first")
        expectEqual(
            AlbumCompletion.pickAlbum([tribute], title: "Rumours", artist: "Fleetwood Mac", localTrackCount: 7),
            .none, "only other artists → none")
        expectEqual(
            AlbumCompletion.pickAlbum([C(id: "6", title: "Now 100", artist: "Adele, Drake", trackCount: 40)],
                                      title: "Now 100", artist: "Various Artists", localTrackCount: 3),
            .match(C(id: "6", title: "Now 100", artist: "Adele, Drake", trackCount: 40)), "Various Artists skips artist check")
        expectEqual(
            AlbumCompletion.pickAlbum([C(id: "7", title: "Watch the Throne", artist: "JAY-Z, Kanye West", trackCount: 12)],
                                      title: "Watch the Throne", artist: "Jay-Z & Kanye West", localTrackCount: 5),
            .match(C(id: "7", title: "Watch the Throne", artist: "JAY-Z, Kanye West", trackCount: 12)), "comma vs & artist credits")
        expectEqual(
            AlbumCompletion.pickAlbum([C(id: "8", title: "Abbey Road (2019 Mix)", artist: "The Beatles", trackCount: 17)],
                                      title: "Abbey Road", artist: "Beatles", localTrackCount: 17),
            .none, "unrelated title words don't match")

        print("=== missing tracks ===")
        let spotify = [
            r("Speak to Me", 1, ms: 67_000),
            r("Breathe (In the Air)", 2, ms: 169_000),
            r("On the Run", 3, ms: 225_000),
            r("Time", 4, ms: 413_000),
            r("Money - 2011 Remaster", 6, ms: 382_000),
        ]
        expectEqual(missingTitles([], spotify).count, 5, "nothing local → everything missing")
        expectEqual(
            missingTitles([L(title: "Speak To Me", track: 1), L(title: "Time", track: 4), L(title: "Money", track: 6)], spotify),
            ["Breathe (In the Air)", "On the Run"], "title match, case + remaster")
        expectEqual(
            missingTitles([L(title: "Breathe", disc: 1, track: 2, durationSeconds: 170)], spotify),
            ["Speak to Me", "On the Run", "Time", "Money - 2011 Remaster"], "prefix title with matching slot")
        expectEqual(
            missingTitles([L(title: "Breathe", track: 9, durationSeconds: 250)], spotify).count, 5,
            "prefix title without slot or duration evidence stays missing")
        let full = [
            L(title: "Speak to Me", track: 1, durationSeconds: 67),
            L(title: "Breathe", track: 2, durationSeconds: 169),
            L(title: "Track 03", track: 3, durationSeconds: 226),
            L(title: "Time", track: 4, durationSeconds: 413),
            L(title: "Money", track: 6, durationSeconds: 382),
        ]
        expectEqual(missingTitles(full, spotify), [], "same count: retitled tag matched by slot")
        var wrongLength = full
        wrongLength[2].durationSeconds = 600
        expectEqual(missingTitles(wrongLength, spotify), ["On the Run"], "slot match refused when durations disagree")

        print("=== discs ===")
        let twoDiscs = [r("Intro", 1, disc: 1), r("Song A", 2, disc: 1), r("Intro", 1, disc: 2), r("Song B", 2, disc: 2)]
        expectEqual(
            missingTitles([L(title: "Intro", disc: 2, track: 1), L(title: "Song A", disc: 1, track: 2)], twoDiscs),
            ["Intro", "Song B"], "repeated title uses the same disc first")
        let missingDisc1Intro = AlbumCompletion.missingTracks(
            local: [L(title: "Intro", disc: 2, track: 1), L(title: "Song A", disc: 1, track: 2)], remote: twoDiscs)
        expectEqual(missingDisc1Intro.first?.disc, 1, "the disc-1 Intro is the one missing")
        expectEqual(
            missingTitles([L(title: "Intro", disc: nil, track: 1)], [r("Intro", 1, disc: 1)]), [],
            "nil library disc counts as disc 1")

        print("=== wishlist filter ===")
        let wished = [
            AlbumCompletion.WishedTrack(spotifyId: "id-Time", title: "Time", album: "x"),
            AlbumCompletion.WishedTrack(spotifyId: "other", title: "On the Run", album: "The Dark Side of the Moon (Remastered)"),
            AlbumCompletion.WishedTrack(spotifyId: "other2", title: "Speak to Me", album: "Some Compilation"),
        ]
        expectEqual(
            AlbumCompletion.withoutWished(spotify, wished: wished, albumTitle: "The Dark Side of the Moon").map(\.title),
            ["Speak to Me", "Breathe (In the Air)", "Money - 2011 Remaster"],
            "skip by Spotify id or same title on this album only")

        print("=== messages + links ===")
        expectEqual(AlbumCompletion.resultMessage(added: 4, alreadyWished: 0), "Added 4 songs to your wishlist.", "plural")
        expectEqual(AlbumCompletion.resultMessage(added: 1, alreadyWished: 2), "Added 1 song to your wishlist.", "singular")
        expectEqual(AlbumCompletion.resultMessage(added: 0, alreadyWished: 0), "You already have every song on this album.", "complete")
        expectEqual(AlbumCompletion.resultMessage(added: 0, alreadyWished: 3),
                    "The songs you're missing are already on your wishlist.", "all wished")
        expectEqual(R(id: "abc", title: "x").link, "https://open.spotify.com/track/abc", "link falls back to id")

        print("")
        if failures > 0 {
            print("\(failures) failure(s)")
            exit(1)
        }
        print("All album completion tests passed.")
    }
}
