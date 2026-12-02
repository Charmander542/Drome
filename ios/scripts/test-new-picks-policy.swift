import Foundation

// Compiles against NewPicksPolicy.swift — do not mirror helpers here.
// Run: ios/scripts/run-new-picks-policy-tests.sh

@main
enum NewPicksPolicyTests {
    static var failures = 0

    static func expect(_ cond: Bool, _ message: String) {
        if cond {
            print("PASS  \(message)")
        } else {
            failures += 1
            print("FAIL  \(message)")
        }
    }

    static func main() {
        print("=== fold ===")
        expect(
            NewPicksPolicy.fold("  Café  ") == NewPicksPolicy.fold("cafe"),
            "diacritics + whitespace fold")

        print("=== pick keys / claim ===")
        var seen = Set<String>()
        let first = NewPicksPolicy.pickKeys(
            spotifyId: "abc", title: "Saturn", artist: "SZA")
        expect(NewPicksPolicy.claim(first, seen: &seen), "first pick claims")
        let sameId = NewPicksPolicy.pickKeys(
            spotifyId: "ABC", title: "Other Title", artist: "Other")
        expect(!NewPicksPolicy.claim(sameId, seen: &seen), "same Spotify id rejected")
        let sameTitle = NewPicksPolicy.pickKeys(
            spotifyId: "zzz", title: "Saturn", artist: "SZA")
        expect(!NewPicksPolicy.claim(sameTitle, seen: &seen), "same title+artist rejected")
        let other = NewPicksPolicy.pickKeys(
            spotifyId: "def", title: "Kill Bill", artist: "SZA")
        expect(NewPicksPolicy.claim(other, seen: &seen), "distinct pick accepted")

        print("=== song keys / claim ===")
        seen.removeAll()
        let songA = NewPicksPolicy.songKeys(
            id: "preview:abc", title: "Saturn", artist: "SZA")
        expect(NewPicksPolicy.claim(songA, seen: &seen), "first song claims")
        let songDupId = NewPicksPolicy.songKeys(
            id: "preview:abc", title: "Different", artist: "Name")
        expect(!NewPicksPolicy.claim(songDupId, seen: &seen), "same preview id rejected")
        let songDupTA = NewPicksPolicy.songKeys(
            id: "preview:other", title: "Saturn", artist: "SZA")
        expect(
            !NewPicksPolicy.claim(songDupTA, seen: &seen),
            "same title+artist after Deezer resolve rejected")
        let songB = NewPicksPolicy.songKeys(
            id: "preview:def", title: "Kill Bill", artist: "SZA")
        expect(NewPicksPolicy.claim(songB, seen: &seen), "distinct song accepted")

        print("")
        if failures == 0 {
            print("All New Picks policy simulations passed.")
        } else {
            print("\(failures) simulation(s) failed.")
            fatalError("new picks policy tests failed")
        }
    }
}
