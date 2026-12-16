import Foundation

// ReplayGain levelling: Navidrome's untagged placeholders, track gain for
// songs on their own, and one gain for an album played in order when the
// files carry track gain only (drome-audio-tag writes no album gain). Also
// the tagged BPM that beat-aligned crossfades snap to.
// Compiled with the real AudioFX, PlaybackResilience, Energy, GenreNormalizer
// and SubsonicModels (see run-replay-gain-tests.sh).

// MARK: - Stubs for app types the compiled files mention

enum Formatters {
    static func duration(seconds: Int) -> String { "\(seconds / 60):\(seconds % 60)" }
    static func longDuration(seconds: Int) -> String { duration(seconds: seconds) }
}

enum ArtistCredits {
    static func display(for song: Song) -> String { song.artist ?? "" }
}

// MARK: - Helpers

var failures = 0

func check(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) {
    if !condition() {
        failures += 1
        fputs("FAIL: \(message())\n", stderr)
    }
}

func near(_ a: Float?, _ b: Float, _ tolerance: Float = 0.01) -> Bool {
    guard let a else { return false }
    return abs(a - b) <= tolerance
}

/// Navidrome 0.65's shape for a file with no ReplayGain tags.
let placeholder: [String: Any] = ["trackGain": 0.0, "trackPeak": 1.0,
                                  "albumGain": 0.0, "albumPeak": 1.0]

/// drome-audio-tag's shape: a measured track gain, the album left as a placeholder.
func tagged(_ trackGain: Double, peak: Double = 0.98) -> [String: Any] {
    ["trackGain": trackGain, "trackPeak": peak, "albumGain": 0.0, "albumPeak": 1.0]
}

func song(_ id: String, album: String = "al-1", duration: Int = 240,
          replayGain: [String: Any]?, extra: [String: Any] = [:]) -> Song {
    var json: [String: Any] = [
        "id": id, "title": "Song \(id)", "artist": "Artist",
        "album": "Album", "albumId": album, "duration": duration,
    ]
    if let replayGain { json["replayGain"] = replayGain }
    for (key, value) in extra { json[key] = value }
    let data = try! JSONSerialization.data(withJSONObject: json)
    return try! JSONDecoder().decode(Song.self, from: data)
}

// MARK: - Tests

func testPlaceholders() {
    let empty = ReplayGainInfo(trackGain: 0, trackPeak: 1, albumGain: 0, albumPeak: 1)
    check(empty.measuredTrackGain == nil, "0 dB / peak 1 is Navidrome's untagged track placeholder")
    check(empty.measuredAlbumGain == nil, "0 dB / peak 1 is Navidrome's untagged album placeholder")
    let noPeak = ReplayGainInfo(trackGain: 0, trackPeak: nil, albumGain: nil, albumPeak: nil)
    check(noPeak.measuredTrackGain == nil, "0 dB with no peak reads as untagged")
    let realZero = ReplayGainInfo(trackGain: 0, trackPeak: 0.8, albumGain: nil, albumPeak: nil)
    check(realZero.measuredTrackGain == 0, "a measured 0 dB (peak below 1) is kept")
    let clipped = ReplayGainInfo(trackGain: -9.2, trackPeak: 1, albumGain: 0, albumPeak: 1)
    check(clipped.measuredTrackGain == -9.2, "a loud master peaking at 1 keeps its gain")
    check(clipped.measuredAlbumGain == nil, "the tagger's missing album gain reads as nil")
}

func testSongsOnTheirOwn() {
    let loud = song("1", replayGain: tagged(-9))
    check(ReplayGain.gainDB(for: loud) == -9, "a song in a mix plays at its track gain")
    let untagged = song("2", replayGain: placeholder)
    check(ReplayGain.gainDB(for: untagged, fallback: -6) == -6,
          "an untagged song gets the fallback, not the 0 dB placeholder")
    let bare = song("3", replayGain: nil)
    check(ReplayGain.gainDB(for: bare, fallback: -6) == -6, "no ReplayGain at all gets the fallback")
    let full = song("4", replayGain: ["trackGain": -8.0, "trackPeak": 0.9,
                                      "albumGain": -7.0, "albumPeak": 0.95])
    check(ReplayGain.gainDB(for: full) == -8, "a fully tagged song on its own uses track gain")
}

func testAlbumInOrder() {
    // drome-audio-tag files: track gain only, album gain a placeholder.
    let opener = song("1", duration: 240, replayGain: tagged(-10))
    let interlude = song("2", duration: 240, replayGain: tagged(-4))
    let run = [opener, interlude]
    let album = ReplayGain.albumGain(of: run)
    // Energy mean: 10^1 and 10^0.4 average to 6.256 → -7.96 dB.
    check(near(album, -7.963), "two equal-length songs at -10 / -4 dB level at -7.96, got \(String(describing: album))")
    let openerGain = ReplayGain.gainDB(for: opener, albumRun: run)
    let interludeGain = ReplayGain.gainDB(for: interlude, albumRun: run)
    check(openerGain != 0, "an album in order must not play at the 0 dB album placeholder")
    check(openerGain == interludeGain, "every song of the run plays at one gain, so a gapless join has no jump")
    check(near(ReplayGain.albumGain(of: run.reversed()), -7.963), "order doesn't change the album's gain")
    check(near(ReplayGain.albumGain(of: [opener, interlude, opener]), -7.963),
          "a song repeated in history counts once")

    // A short quiet interlude barely moves a long loud album.
    let long = (0..<10).map { song("L\($0)", duration: 240, replayGain: tagged(-10)) }
    let skit = song("skit", duration: 30, replayGain: tagged(-2))
    let lp = ReplayGain.albumGain(of: long + [skit])
    check(near(lp, -9.98, 0.05), "a 30 s skit shouldn't lift a 40 min album, got \(String(describing: lp))")
    check(ReplayGain.clampedVolume(gainDB: ReplayGain.gainDB(for: skit, albumRun: long + [skit]))
          < ReplayGain.clampedVolume(gainDB: ReplayGain.gainDB(for: skit)),
          "the skit stays quieter in the album than it would on its own")

    // Untagged siblings don't count; a fully untagged album uses the fallback.
    let partly = [opener, song("u", replayGain: placeholder)]
    check(near(ReplayGain.albumGain(of: partly), -10), "untagged songs are left out of the album's gain")
    let none = [song("a", replayGain: placeholder), song("b", replayGain: nil)]
    check(ReplayGain.albumGain(of: none) == nil, "no measured songs → no album gain")
    check(ReplayGain.gainDB(for: none[0], albumRun: none, fallback: -6) == -6,
          "an untagged album in order gets the fallback")

    // Files that carry a real album gain keep it.
    let scanned = song("s", replayGain: ["trackGain": -8.0, "trackPeak": 0.9,
                                         "albumGain": -7.0, "albumPeak": 0.95])
    check(ReplayGain.gainDB(for: scanned, albumRun: [scanned, opener]) == -7,
          "a real album gain wins over the worked-out one")
}

func testVolumeCurve() {
    check(near(ReplayGain.clampedVolume(gainDB: -6), 0.501, 0.002), "-6 dB ≈ half volume")
    check(ReplayGain.clampedVolume(gainDB: 6) == 1, "boosts clamp to full volume")
    check(ReplayGain.clampedVolume(gainDB: -30) == 0.15, "deep cuts floor at 0.15")
}

func testBeatGrid() {
    let tagged = song("b1", replayGain: nil, extra: ["bpm": 128, "genre": "Ambient"])
    check(MixTransition.estimatedBPM(for: tagged) == 128, "a BPM tag beats the energy guess")
    let untagged = song("b2", replayGain: nil, extra: ["bpm": 0, "genre": "Pop"])
    let guess = MixTransition.estimatedBPM(for: untagged)
    check(guess >= 72 && guess <= 138, "Navidrome's bpm 0 falls back to the energy guess, got \(guess)")
    let garbage = song("b3", replayGain: nil, extra: ["bpm": 900, "genre": "Pop"])
    check(MixTransition.estimatedBPM(for: garbage) == guess, "an implausible BPM is ignored")
    let steady = song("b4", replayGain: nil, extra: ["bpm": 120])
    check(MixTransition.beatAlignedSeconds(base: 6, song: steady) == 8,
          "6 s at 120 BPM snaps to 16 beats = 8 s")
}

@MainActor
func testController() {
    // Fresh test binary: ReplayGain on, fallback -6 (the app's defaults).
    let opener = song("1", replayGain: tagged(-10))
    let interlude = song("2", replayGain: tagged(-4))
    let fx = AudioFXController.shared
    let inMix = fx.volume(for: opener)
    let inAlbum = fx.volume(for: opener, albumRun: [opener, interlude])
    check(near(inMix, 0.316, 0.002), "-10 dB track gain in a mix ≈ 0.316, got \(inMix)")
    check(inAlbum < 0.5, "an album in order stays levelled, got \(inAlbum)")
    check(fx.volume(for: song("u", replayGain: placeholder)) < 0.6,
          "an untagged song is turned down by the fallback")
}

@main
struct ReplayGainTests {
    @MainActor
    static func main() {
        testPlaceholders()
        testSongsOnTheirOwn()
        testAlbumInOrder()
        testVolumeCurve()
        testBeatGrid()
        testController()
        if failures > 0 {
            fputs("\(failures) replay gain check(s) failed\n", stderr)
            exit(1)
        }
        print("replay gain tests passed")
    }
}
