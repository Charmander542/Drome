// Tests for ListenerMemory steering: early skips and Tune Your Taste picks.
// Run: ios/scripts/run-taste-steering-tests.sh
import Foundation

@main
struct TasteSteeringTests {
    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        if condition {
            print("  ok  \(message)")
        } else {
            failures += 1
            print("  FAIL \(message)")
        }
    }

    static let day: TimeInterval = 24 * 3600
    static let t0: TimeInterval = 1_800_000_000

    static func main() {
        print("Taste steering")

        // No signal → no opinion.
        let empty = ListenerMemory.empty
        check(empty.steer(genre: "Rock", artist: "a1") == 1, "empty memory leaves songs alone")

        // Skips push an artist down, more than its genre.
        var skipped = ListenerMemory.empty
        skipped.observeSkip(genre: "Metal", artist: "dad", undoPlay: false, at: t0)
        skipped.observeSkip(genre: "Metal", artist: "dad", undoPlay: false, at: t0 + 60)
        let artistSteer = skipped.steer(genre: "Metal", artist: "dad")
        let genreOnly = skipped.steer(genre: "Metal", artist: "other")
        check(artistSteer < 0.5, "two skips roughly halve an artist (\(artistSteer))")
        check(genreOnly > 0.75 && genreOnly < 1, "same genre, other artist, only nudged (\(genreOnly))")
        check(skipped.steer(genre: "Pop", artist: "kid") == 1, "unrelated songs untouched")

        // Skip weight never bans.
        var many = ListenerMemory.empty
        for i in 0..<40 { many.observeSkip(genre: "Metal", artist: "dad", undoPlay: false, at: t0 + Double(i)) }
        check(many.steer(genre: "Metal", artist: "dad") >= 0.12, "never reaches zero")

        // Skips fade with the three-week half-life.
        var fading = skipped
        fading.observe(genre: nil, artist: nil, amount: 0, at: t0 + 63 * day)
        let faded = fading.steer(genre: "Metal", artist: "dad")
        check(faded > 0.85, "skips mostly wear off after nine weeks (\(faded))")

        // Live skip takes back the play counted at start.
        var live = ListenerMemory.empty
        live.observe(genre: "Jazz", artist: "j", amount: 1, at: t0)
        live.observeSkip(genre: "Jazz", artist: "j", undoPlay: true, at: t0 + 10)
        check((live.artist["j"] ?? 0) == 0 && live.mass == 0, "live skip undoes the start's play")

        // Tune Your Taste "less" artist.
        var tuned = ListenerMemory.empty
        tuned.tunedArtists["dad"] = -1
        check(tuned.hasTuning, "tuning counts as signal")
        check(tuned.steer(genre: "Metal", artist: "dad") <= 0.3, "less artist plays much less")

        // "Less" genre, but a "more" artist inside it is spared.
        tuned.tunedGenres["Metal"] = -1
        tuned.tunedArtists["kidband"] = 1
        check(tuned.steer(genre: "Metal", artist: "x") < 0.5, "less genre leans down")
        check(tuned.steer(genre: "Metal", artist: "kidband") == 1, "more artist overrides less genre")
        check(tuned.isTunedUp(genre: "Metal", artist: "kidband"), "more artist is tuned up")
        check(!tuned.isTunedUp(genre: "Metal", artist: "x"), "less genre is not tuned up")

        // Their own listening outranks an up-front "less".
        var changedMind = ListenerMemory.empty
        changedMind.tunedArtists["dad"] = -1
        for i in 0..<10 {
            changedMind.observe(genre: "Metal", artist: "dad", amount: 1, at: t0 + Double(i) * 60)
        }
        check(changedMind.steer(genre: "Metal", artist: "dad") >= 0.8, "plays soften a less pick")

        print(failures == 0 ? "All passed" : "\(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
