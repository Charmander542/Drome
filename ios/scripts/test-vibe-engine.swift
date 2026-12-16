import Foundation

// Vibe Tuner engine: cue matching, energy signals, lenient song fields,
// listener seeds / lanes, the connected picker, per-vibe skip memory, the
// in-app station list, stations taking turns with their artists, and the
// companion tagger's mood words. Compiled with
// the real VibeEngine, VibeFeedback,
// MoodVibe, SessionFlow, Energy, GenreNormalizer, ListenerMemory and
// SubsonicModels (see run-vibe-engine-tests.sh).

// MARK: - Stubs for app types the compiled files mention

enum Formatters {
    static func duration(seconds: Int) -> String { "\(seconds / 60):\(seconds % 60)" }
    static func longDuration(seconds: Int) -> String { duration(seconds: seconds) }
}

enum ArtistCredits {
    static func display(for song: Song) -> String { song.artist ?? "" }
}

/// Only `Daypart` is reached (VibeFeedbackStore maps "Morning Mix" etc.).
enum MadeForYouStore {
    enum Daypart: String, CaseIterable {
        case morning, afternoon, evening, night
        var title: String {
            switch self {
            case .morning: return "Morning Mix"
            case .afternoon: return "Afternoon Mix"
            case .evening: return "Evening Mix"
            case .night: return "Late Night Mix"
            }
        }
        var vibe: MoodVibe {
            switch self {
            case .morning: return .feelGood
            case .afternoon: return .hype
            case .evening: return .chill
            case .night: return .lateNight
            }
        }
    }
}

// MARK: - Helpers

var failures = 0

func check(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) {
    if !condition() {
        failures += 1
        fputs("FAIL: \(message())\n", stderr)
    }
}

func near(_ a: Double?, _ b: Double, _ tolerance: Double = 0.001) -> Bool {
    guard let a else { return false }
    return abs(a - b) <= tolerance
}

func song(
    _ id: String,
    _ title: String,
    artist: String,
    genre: String?,
    duration: Int = 200,
    extra: [String: Any] = [:]
) -> Song {
    var json: [String: Any] = [
        "id": id,
        "title": title,
        "artist": artist,
        "artistId": "ar-\(artist.lowercased())",
        "album": "\(artist) Record",
        "albumId": "al-\(artist.lowercased())",
        "duration": duration,
    ]
    if let genre { json["genre"] = genre }
    for (key, value) in extra { json[key] = value }
    let data = try! JSONSerialization.data(withJSONObject: json)
    return try! JSONDecoder().decode(Song.self, from: data)
}

/// Repeatable "random" for the samplers.
final class Dice {
    private var state: UInt64
    init(_ seed: UInt64) { state = seed }
    func next() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double(state >> 11) / Double(UInt64(1) << 53)
    }
}

// MARK: - Tests

func testCueMatching() {
    typealias Hay = VibeEngine.Haystack
    let gone = song("c1", "Gone Too Soon", artist: "Alder", genre: "Pop")
    check(!Hay(gone).has("go"), "\"go\" matched \"Gone\"")
    check(Hay(gone).has("gone"), "\"gone\" missed \"Gone\"")
    let train = song("c2", "Night Train", artist: "Birch", genre: "Rock")
    check(!Hay(train).has("rain"), "\"rain\" matched \"Train\"")
    let rains = song("c3", "When It Rains", artist: "Cedar", genre: "Folk")
    check(Hay(rains).has("rain"), "plural \"Rains\" missed \"rain\"")
    let sax = song("c4", "Saxophone Dreams", artist: "Dogwood", genre: "Jazz")
    check(Hay(sax).has("sax*"), "prefix \"sax*\" missed \"Saxophone\"")
    check(!Hay(sax).has("sax"), "bare \"sax\" should be a whole word")
    let opus = song("c5", "Nocturne Op. 9 No. 2", artist: "Elm", genre: "Classical")
    check(Hay(opus).has("op."), "\"op.\" missed \"Op. 9\"")
    let phrase = song("c6", "Turn Up the Night", artist: "Fir", genre: "Hip-Hop")
    check(Hay(phrase).has("turn up"), "phrase \"turn up\" missed")
    check(Hay(phrase).hasAny(["zzz", "night"]), "hasAny missed \"night\"")

    // Filler never plays on a station.
    check(VibeEngine.isFiller(song("f1", "Kaira (interlude) (Cazus)", artist: "Gum", genre: "Hip-Hop")),
          "an interlude is filler")
    check(VibeEngine.isFiller(song("f2", "Skit", artist: "Gum", genre: "Hip-Hop")), "a skit is filler")
    check(VibeEngine.isFiller(song("f3", "Oryx", artist: "Hazel", genre: "Electronic", duration: 36)),
          "a 36-second fragment is filler")
    check(!VibeEngine.isFiller(song("f4", "Intro", artist: "Hazel", genre: "Electronic", duration: 128)),
          "a real song called Intro isn't filler")
    check(!VibeEngine.isFiller(song("f5", "Unknown Length", artist: "Hazel", genre: "Pop", duration: 0)),
          "an unknown length isn't filler")
}

func testTempoAndLoudness() {
    check(VibeEngine.tempoEnergy(nil) == nil, "no bpm should be unknown")
    check(VibeEngine.tempoEnergy(0) == nil, "Navidrome's 0 bpm should be unknown")
    check(VibeEngine.tempoEnergy(300) == nil, "300 bpm is a bad tag")
    check(near(VibeEngine.tempoEnergy(60), 0.15), "60 bpm ≈ 0.15")
    check(near(VibeEngine.tempoEnergy(100), 0.55), "100 bpm ≈ 0.55")
    check(near(VibeEngine.tempoEnergy(128), 0.80), "128 bpm ≈ 0.80")
    check(near(VibeEngine.tempoEnergy(200), 0.95), "fast tempos top out at 0.95")
    let ninety = VibeEngine.tempoEnergy(90) ?? 0
    check(ninety > 0.38 && ninety < 0.55, "90 bpm should land mid-scale, got \(ninety)")

    check(VibeEngine.loudnessEnergy(nil) == nil, "no ReplayGain should be unknown")
    let placeholder = ReplayGainInfo(trackGain: 0, trackPeak: 1, albumGain: 0, albumPeak: 1)
    check(VibeEngine.loudnessEnergy(placeholder) == nil, "0 dB / peak 1 is Navidrome's placeholder")
    let loud = ReplayGainInfo(trackGain: -9, trackPeak: 0.99, albumGain: nil, albumPeak: nil)
    check(near(VibeEngine.loudnessEnergy(loud), 0.8), "-9 dB ≈ 0.8")
    let quiet = ReplayGainInfo(trackGain: -2, trackPeak: 0.6, albumGain: nil, albumPeak: nil)
    check(near(VibeEngine.loudnessEnergy(quiet), 0.1), "-2 dB ≈ 0.1")
    let boosted = ReplayGainInfo(trackGain: 4, trackPeak: 0.3, albumGain: nil, albumPeak: nil)
    check(near(VibeEngine.loudnessEnergy(boosted), 0), "a boost clamps to 0")

    let slow = song("t1", "Paper Boats", artist: "Gale", genre: "Pop", extra: ["bpm": 70])
    let fast = song("t2", "Paper Planes", artist: "Gale", genre: "Pop", extra: ["bpm": 150])
    let eSlow = VibeEngine.estimatedEnergy(slow, genre: "Pop")
    let eFast = VibeEngine.estimatedEnergy(fast, genre: "Pop")
    check(eFast > eSlow + 0.1, "a tagged tempo should split same-genre songs (\(eSlow) vs \(eFast))")

    check(near(VibeEngine.moodEnergyNudge(["Energetic"]), 0.12), "energetic mood nudges up")
    check(near(VibeEngine.moodEnergyNudge(["calm"]), -0.12), "calm mood nudges down")
    check(near(VibeEngine.moodEnergyNudge(["calm", "party"]), 0), "mixed moods cancel")
    check(near(VibeEngine.moodEnergyNudge(nil), 0), "no moods, no nudge")
}

func testLenientSongFields() {
    func decode(_ json: String) -> Song? {
        try? JSONDecoder().decode(Song.self, from: Data(json.utf8))
    }
    let bad = decode(#"{"id":"1","title":"A","bpm":"fast","moods":"happy"}"#)
    check(bad != nil, "a malformed bpm / moods must not fail the whole song")
    check(bad?.bpm == nil && bad?.moods == nil, "malformed extension fields decode to nil")

    let good = decode(#"{"id":"2","title":"B","bpm":128,"moods":["sad","calm"]}"#)
    check(good?.bpm == 128, "bpm decodes")
    check(good?.moods == ["sad", "calm"], "moods decode")

    let plain = decode(#"{"id":"3","title":"C"}"#)
    check(plain != nil && plain?.bpm == nil && plain?.moods == nil, "missing fields decode to nil")

    // History stores encoded songs; both shapes have to come back intact.
    for original in [good, plain].compactMap({ $0 }) {
        let data = try! JSONEncoder().encode(original)
        let back = try? JSONDecoder().decode(Song.self, from: data)
        check(back == original, "song \(original.id) should survive an encode/decode round trip")
    }
}

/// A listener: hip-hop heavy, some folk, a little pop and metal.
func listenerPlays() -> [VibeEngine.Play] {
    var plays: [VibeEngine.Play] = []
    func add(_ artist: String, _ genre: String, _ titles: [String], weight: Double) {
        for (i, title) in titles.enumerated() {
            plays.append(VibeEngine.Play(
                song: song("\(artist)-\(i)", title, artist: artist, genre: genre),
                weight: weight))
        }
    }
    add("Kilo", "Hip-Hop", ["Big Up", "Corner Store", "Cash Flow", "Late Fee", "Bricks",
                            "Skyline", "Rent Due", "Block Party", "Northside", "Hustle"], weight: 1.5)
    add("Mako", "Hip-Hop", ["Lights", "Engine", "Wolves", "Static", "Ledger", "Hands"], weight: 1.2)
    add("Fern", "Folk", ["Porch Light", "Easy Sunday", "Paper Boats", "Creek", "Quilt",
                         "Lantern", "Harvest", "Barn"], weight: 1.0)
    add("Wren", "Folk", ["Hollow", "Fieldnotes", "Kettle", "Windmill", "Orchard"], weight: 0.8)
    add("Lumen", "Pop", ["Sunshine Girl", "Golden", "Dancing Shoes", "Glow"], weight: 0.9)
    add("Grind", "Metal", ["Anvil", "Furnace", "Iron"], weight: 0.7)
    return plays
}

func testSeedsAndLanes() {
    let plays = listenerPlays()
    let names: (MoodVibe) -> Set<String> = { vibe in
        Set(VibeEngine.seedArtists(vibe: vibe, plays: plays).map(\.name))
    }
    let hype = names(.hype)
    check(hype.isSuperset(of: ["Kilo", "Mako", "Grind"]), "Hype seeds should be the loud artists, got \(hype)")
    check(hype.isDisjoint(with: ["Fern", "Wren"]), "folk can't seed Hype, got \(hype)")

    let chill = names(.chill)
    check(chill.isSuperset(of: ["Fern", "Wren"]), "Chill seeds should be the folk artists, got \(chill)")
    check(chill.isDisjoint(with: ["Kilo", "Mako", "Grind"]), "hip-hop / metal can't seed Chill, got \(chill)")

    check(names(.focus).isEmpty, "no instrumental artists → no Focus seeds")
    check(names(.lucky).isEmpty, "Lucky never seeds")

    // A hip-hop fan's Happy still stays in a Happy genre.
    let happySeeds = VibeEngine.seedArtists(vibe: .feelGood, plays: plays)
    check(happySeeds.contains { $0.name == "Lumen" }, "pop should seed Happy")
    for roll in [0.0, 0.5, 0.999] {
        let lanes = VibeEngine.chooseLanes(happySeeds, vibe: .feelGood, random: { roll })
        check(lanes?.primary == "Pop", "Happy's room should be Pop at roll \(roll), got \(lanes?.primary ?? "nil")")
    }

    // Hype: mostly the strongest room; either way a room Hype wants.
    let hypeSeeds = VibeEngine.seedArtists(vibe: .hype, plays: plays)
    let strongest = VibeEngine.chooseLanes(hypeSeeds, vibe: .hype, random: { 0 })
    check(strongest?.primary == "Hip-Hop", "roll 0 should pick the strongest Hype room, got \(strongest?.primary ?? "nil")")
    check(strongest?.members.allSatisfy { $0.genre == "Hip-Hop" } == true,
          "Hip-Hop has no Metal neighbor, so only hip-hop seeds are members")
    check((strongest?.expand.count ?? 0) <= 7, "expand stays small")
    let other = VibeEngine.chooseLanes(hypeSeeds, vibe: .hype, random: { 0.999 })
    check(other?.primary == "Metal", "a high roll can pick the listener's other Hype room")
}

func testPickConnected() {
    let plays = listenerPlays()
    let seeds = VibeEngine.seedArtists(vibe: .hype, plays: plays)
    guard let lanes = VibeEngine.chooseLanes(seeds, vibe: .hype, random: { 0 }) else {
        check(false, "Hype lanes missing")
        return
    }

    var candidates: [VibeEngine.Candidate] = []
    for seed in lanes.members {
        for s in seed.songs { candidates.append(.init(song: s, source: .seedHistory)) }
    }
    // Another release of a seed song: only one version may play.
    candidates.append(.init(
        song: song("kilo-remaster", "Big Up (Remastered 2019)", artist: "Kilo", genre: "Hip-Hop"),
        source: .seedTop))
    // The lane's genre from across the library.
    let laneArtists = ["Axle", "Bolt", "Crank", "Drift", "Ember", "Flint", "Grit", "Hex", "Ion", "Jolt"]
    for (a, artist) in laneArtists.enumerated() {
        for n in 0..<3 {
            candidates.append(.init(
                song: song("lane-\(a)-\(n)", "Track \(a)\(n)", artist: artist, genre: "Hip-Hop"),
                source: .lane))
        }
    }
    // Hype genre, wrong room.
    for (a, artist) in ["Quartz", "Rust", "Slate", "Tin", "Umber"].enumerated() {
        for n in 0..<2 {
            candidates.append(.init(
                song: song("rock-\(a)-\(n)", "Riff \(a)\(n)", artist: artist, genre: "Rock"),
                source: .similar))
        }
    }
    // Wrong for Hype entirely (an avoid genre) — must never play.
    for n in 0..<5 {
        candidates.append(.init(
            song: song("folk-\(n)", "Tune \(n)", artist: "Vale", genre: "Folk"),
            source: .lane))
    }
    // Filler from a seed artist — must never play either.
    candidates.append(.init(
        song: song("kilo-skit", "Corner (Interlude)", artist: "Kilo", genre: "Hip-Hop", duration: 80),
        source: .seedHistory))
    candidates.append(.init(
        song: song("kilo-intro", "Doorbell", artist: "Kilo", genre: "Hip-Hop", duration: 31),
        source: .seedHistory))
    let excluded: Set<String> = ["lane-0-0"]

    var feedback = VibeFeedback.empty
    let now = Date().timeIntervalSince1970
    let skipped = "lane-1-0"
    for _ in 0..<3 { feedback.noteSkip(songID: skipped, artistKey: nil, at: now) }
    let control = "lane-1-1"

    let length = 24
    var skippedSeen = 0
    var controlSeen = 0
    var hipHopShare = 0.0
    let runs = 40
    for run in 0..<runs {
        let dice = Dice(UInt64(run + 1))
        let mix = VibeEngine.pickConnected(
            vibe: .hype, candidates: candidates, lanes: lanes, excluded: excluded,
            feedback: feedback, count: length, now: now, random: dice.next)
        check(mix.count == length, "run \(run): expected \(length) songs, got \(mix.count)")
        check(!mix.contains { $0.genre == "Folk" }, "run \(run): an avoid genre got into Hype")
        check(!mix.contains { excluded.contains($0.id) }, "run \(run): an excluded song played")
        check(!mix.contains { $0.id == "kilo-skit" || $0.id == "kilo-intro" }, "run \(run): filler played")
        let perArtist = Dictionary(grouping: mix, by: { $0.artist ?? "" }).mapValues(\.count)
        let cap = max(2, length / 13)
        check(perArtist.values.allSatisfy { $0 <= cap }, "run \(run): artist cap broken \(perArtist)")
        check(Set(mix.map(\.id)).count == mix.count, "run \(run): duplicate song")
        let bigUps = mix.filter { $0.title.hasPrefix("Big Up") }.count
        check(bigUps <= 1, "run \(run): two versions of one song")
        hipHopShare += Double(mix.filter { $0.genre == "Hip-Hop" }.count) / Double(mix.count)
        if mix.contains(where: { $0.id == skipped }) { skippedSeen += 1 }
        if mix.contains(where: { $0.id == control }) { controlSeen += 1 }
    }
    hipHopShare /= Double(runs)
    check(hipHopShare >= 0.7, "the mix should stay in its room (hip-hop share \(hipHopShare))")
    check(skippedSeen * 2 < controlSeen,
          "a song skipped in Hype should come back far less (skipped \(skippedSeen), control \(controlSeen))")

    // One big artist and a few others: the cap holds while it can, then
    // stretches to double instead of leaving a tiny mix.
    var lopsided: [(Song, Double)] = []
    for n in 0..<16 { lopsided.append((song("big-\(n)", "Big \(n)", artist: "Mono", genre: "Country"), 1)) }
    for n in 0..<4 { lopsided.append((song("other-\(n)", "Other \(n)", artist: "Other\(n)", genre: "Country"), 1)) }
    let stretched = VibeEngine.weightedSample(lopsided, count: 40, perArtist: 3, random: Dice(9).next)
    let monoCount = stretched.filter { $0.artist == "Mono" }.count
    check(stretched.count == 10, "a lopsided pool should fill to 4 others + 6 Mono, got \(stretched.count)")
    check(monoCount == 6, "the cap stretches to double, not away (Mono \(monoCount))")
    let roomy = VibeEngine.weightedSample(lopsided, count: 6, perArtist: 3, random: Dice(9).next)
    check(roomy.filter { $0.artist == "Mono" }.count <= 3, "with room to spare the cap holds")

    // The genre-pool path keeps its old guarantees too.
    let pool = [
        song("f1", "Blue in Green", artist: "Quill", genre: "Jazz", duration: 330),
        song("f2", "Piano Sonata No. 8", artist: "Reed", genre: "Classical", duration: 420),
        song("f3", "Theme for Rain", artist: "Sable", genre: "Soundtrack", duration: 260),
        song("f4", "Club Banger (feat. Someone)", artist: "Tarn", genre: "Pop"),
        song("f5", "Rage Mode", artist: "Umber", genre: "Metal"),
    ]
    let focus = VibeEngine.pick(vibe: .focus, from: pool, excluded: [])
    check(!focus.isEmpty, "Focus should find the instrumentals")
    check(focus.allSatisfy { ["Jazz", "Classical", "Soundtrack"].contains($0.genre ?? "") },
          "Focus let vocals / loud music in: \(focus.map(\.title))")
    let hype = VibeEngine.pick(vibe: .hype, from: pool, excluded: [])
    check(!hype.contains { ["Jazz", "Classical", "Soundtrack"].contains($0.genre ?? "") },
          "Hype let quiet instrumentals in: \(hype.map(\.title))")
}

func testChillAndHurtSplit() {
    let sad = ["Crying at the Station", "Tears on the Glass", "Goodbye for Now",
               "Lonely Afternoon", "Funeral Song", "Crying Again", "Tears Like Rain",
               "Goodbye Old Friend", "Lonely Winter", "Crying in the Car"]
    let easy = ["Porch Light", "Easy Sunday", "Paper Boats", "Creek Water", "Quilt",
                "Lantern", "Harvest Moon", "Barn Dance", "Orchard", "Kettle On"]
    var pool: [Song] = []
    for (i, title) in sad.enumerated() {
        pool.append(song("sad-\(i)", title, artist: "Sad\(i % 5)", genre: "Folk"))
    }
    for (i, title) in easy.enumerated() {
        pool.append(song("easy-\(i)", title, artist: "Easy\(i % 5)", genre: "Folk"))
    }
    let candidates = pool.map { VibeEngine.Candidate(song: $0, source: .lane) }
    var chillSad = 0
    var hurtSad = 0
    for run in 0..<30 {
        let chill = VibeEngine.pickConnected(
            vibe: .chill, candidates: candidates, lanes: nil, excluded: [], count: 8,
            random: Dice(UInt64(100 + run)).next)
        let hurt = VibeEngine.pickConnected(
            vibe: .heartbreak, candidates: candidates, lanes: nil, excluded: [], count: 8,
            random: Dice(UInt64(200 + run)).next)
        chillSad += chill.filter { $0.id.hasPrefix("sad") }.count
        hurtSad += hurt.filter { $0.id.hasPrefix("sad") }.count
    }
    check(hurtSad > chillSad * 2, "Hurt should lean sad and Chill away from it (Hurt \(hurtSad), Chill \(chillSad))")

    // Library-sized: one indie lane of 200, 15% with a sad title, 40 picked.
    var lane: [VibeEngine.Candidate] = []
    for i in 0..<200 {
        let title = i % 20 < 3 ? "\(sad[i % sad.count]) \(i)" : "Song \(i)"
        lane.append(.init(
            song: song("lane-\(i)", title, artist: "Artist\(i % 50)", genre: "Indie"),
            source: .lane))
    }
    func sadShare(_ vibe: MoodVibe, seed: UInt64) -> Double {
        var total = 0.0
        for run in 0..<10 {
            let mix = VibeEngine.pickConnected(
                vibe: vibe, candidates: lane, lanes: nil, excluded: [], count: 40,
                random: Dice(seed + UInt64(run)).next)
            let sadCount = mix.filter { !$0.title.hasPrefix("Song ") }.count
            total += Double(sadCount) / Double(max(1, mix.count))
        }
        return total / 10
    }
    let hurtShare = sadShare(.heartbreak, seed: 300)
    let chillShare = sadShare(.chill, seed: 400)
    print(String(format: "sad-title share, library at 15%%: Hurt %.0f%%, Chill %.0f%%",
                 hurtShare * 100, chillShare * 100))
    check(hurtShare >= 0.3, "Hurt should be well over the library's 15% sad titles, got \(hurtShare)")
    check(chillShare <= 0.08, "Chill should mostly skip sad titles, got \(chillShare)")
}

func testFeedbackMemory() {
    let now = Date().timeIntervalSince1970
    let day: TimeInterval = 24 * 3600
    var feedback = VibeFeedback.empty
    check(feedback.songFactor("x", now: now) == 1, "no skips, full weight")

    feedback.noteSkip(songID: "a", artistKey: "artist-a", at: now)
    check(near(feedback.songFactor("a", now: now), 0.3), "one skip → 0.3")
    check(near(feedback.artistFactor("artist-a", now: now), 0.8), "one artist skip → 0.8")
    check(near(feedback.songFactor("a", now: now + 45 * day), pow(0.3, 0.5)), "a skip halves after 45 days")
    check(feedback.skippedSongIDs(now: now).contains("a"), "a fresh skip counts as skipped")
    check(!feedback.skippedSongIDs(now: now + 60 * day).contains("a"), "an old skip stops counting")

    for _ in 0..<6 { feedback.noteSkip(songID: "b", artistKey: "artist-b", at: now) }
    check(near(feedback.songFactor("b", now: now), 0.08), "song factor bottoms out at 0.08")
    for _ in 0..<10 { feedback.noteSkip(songID: "c\(Int.random(in: 0...999))", artistKey: "artist-b", at: now) }
    check(near(feedback.artistFactor("artist-b", now: now), 0.45), "artist factor bottoms out at 0.45")

    var big = VibeFeedback.empty
    for i in 0..<450 { big.noteSkip(songID: "s\(i)", artistKey: nil, at: now + Double(i)) }
    check(big.songs.count <= VibeFeedback.maxSongs, "song memory is capped")
    check(big.songs["s449"] != nil && big.songs["s0"] == nil, "the cap keeps the newest skips")

    let data = try! JSONEncoder().encode(feedback)
    check((try? JSONDecoder().decode(VibeFeedback.self, from: data)) == feedback, "feedback round-trips")
}

@MainActor
func testStationsAndLabels() {
    check(MoodVibe.tunerStations == [.hype, .feelGood, .chill, .heartbreak, .focus],
          "the in-app dial is Lift, Happy, Chill, Hurt, Focus")
    check(!MoodVibe.tunerStations.contains(.lucky) && !MoodVibe.tunerStations.contains(.lateNight),
          "Lucky and Late Night are off the in-app dial")
    check(MoodVibe.spectrum.count == MoodVibe.allCases.count, "the widget keeps every station")
    check(MoodVibe.lateNight.tunerStation == .chill, "a widget Late Night lands on Chill")
    check(MoodVibe.tunerStations.contains(MoodVibe.lucky.tunerStation), "a widget Lucky lands on the dial")
    for station in MoodVibe.tunerStations {
        check(station.tunerStation == station, "\(station) should map to itself")
    }
    check(!MoodVibe.focus.blurb.contains("clasical"), "Focus blurb typo is fixed")

    check(VibeFeedbackStore.vibe(forMixLabel: "Lift") == .hype, "tuner label → vibe")
    check(VibeFeedbackStore.vibe(forMixLabel: "Hype") == .hype,
          "mixes played as Hype still count toward Lift")
    check(VibeFeedbackStore.mixLabels(for: .hype).contains("Hype"),
          "Lift reads plays logged under its old name")
    check(VibeFeedbackStore.vibe(forMixLabel: "Lucky") == nil, "Lucky never learns")
    check(VibeFeedbackStore.vibe(forMixLabel: "Morning Mix") == .feelGood, "time-of-day card → its vibe")
    check(VibeFeedbackStore.vibe(forMixLabel: "Instant Mix") == nil, "other mixes don't count")
    check(VibeFeedbackStore.vibe(forMixLabel: nil) == nil, "no label, no vibe")
    check(VibeFeedbackStore.mixLabels(for: .feelGood) == ["Feel-Good", "Morning Mix"],
          "Happy's plays include the Morning Mix card")
    check(VibeFeedbackStore.mixLabels(for: .lucky).isEmpty, "Lucky has no labels")
}

/// Each Play moves a tuner station on to the next of its artists.
@MainActor
func testLeadRotation() {
    func seed(_ key: String) -> VibeEngine.SeedArtist {
        VibeEngine.SeedArtist(key: key, id: key, name: key.uppercased(), genre: "Pop",
                              weight: 1, fit: 1, songs: [])
    }
    let circle = ["a", "b", "c", "d"].map(seed)
    func order(_ opened: [String]) -> [String] {
        VibeEngine.nextLeads(circle, opened: opened).map(\.key)
    }
    check(order([]) == ["a", "b", "c", "d"], "nobody has opened yet: strongest first")
    check(order(["a"]) == ["b", "c", "d"], "after a mix opens with a, it's b's turn, and never a's")
    check(order(["a", "b"]) == ["c", "d", "a"], "then c's")
    check(order(["b", "a"]) == ["c", "d", "b"], "those who've opened wait, longest ago first")
    check(order(["c", "a", "d", "b"]) == ["c", "a", "d"],
          "everyone has opened: the longest ago goes first")
    check(order(["x", "a", "y"]) == ["b", "c", "d", "a"],
          "artists no longer in the circle don't count")
    check(VibeEngine.nextLeads([seed("a")], opened: ["a"]).isEmpty,
          "a circle of one has nobody else (the library steps in)")

    var opened: [String] = []
    var turns: [String] = []
    for _ in 0..<6 {
        let up = order(opened)[0]
        turns.append(up)
        opened = VibeLeadRotation.noting(up, in: opened)
    }
    check(turns == ["a", "b", "c", "d", "a", "b"], "a station goes round its circle, got \(turns)")

    var long: [String] = []
    for i in 0..<40 { long = VibeLeadRotation.noting("k\(i)", in: long) }
    check(long.count == VibeLeadRotation.remembered && long.last == "k39",
          "only the newest \(VibeLeadRotation.remembered) are kept, got \(long.count)")
    check(VibeLeadRotation.noting("a", in: ["a", "b"]) == ["b", "a"],
          "opening again moves them to the end, once")
}

/// The MOOD words drome-audio-tag writes, as Navidrome hands them back.
func testAnalyzerMoodTags() {
    let focus = VibeEngine.taste(for: .focus)
    // A quiet folk guitar piece: the genre alone doesn't say instrumental.
    let plain = song("i1", "Morning Field", artist: "Ivy", genre: "Folk", extra: ["bpm": 72])
    let tagged = song("i2", "Morning Field", artist: "Ivy", genre: "Folk",
                      extra: ["bpm": 72, "moods": ["instrumental"]])
    check(!VibeEngine.passesHardGate(plain, spec: focus), "an untagged folk song isn't instrumental for Focus")
    check(VibeEngine.passesHardGate(tagged, spec: focus), "an instrumental tag lets a quiet folk piece into Focus")
    let capital = song("i3", "Morning Field", artist: "Ivy", genre: "Folk",
                       extra: ["bpm": 72, "moods": ["Instrumental", "acoustic"]])
    check(VibeEngine.passesHardGate(capital, spec: focus), "the instrumental tag is case-insensitive")
    let negated = song("i4", "Morning Field", artist: "Ivy", genre: "Folk",
                       extra: ["bpm": 72, "moods": ["not instrumental"]])
    check(!VibeEngine.passesHardGate(negated, spec: focus), "\"not instrumental\" isn't the tag")
    let untitled = song("i5", "Track 7", artist: "Ivy", genre: nil,
                        extra: ["bpm": 70, "moods": ["instrumental"]])
    check(VibeEngine.passesHardGate(untitled, spec: focus), "a tagged song with no genre can play on Focus")
    // Focus still avoids pop by genre, tag or not.
    let pop = song("i6", "Morning Field", artist: "Ivy", genre: "Pop",
                   extra: ["bpm": 72, "moods": ["instrumental"]])
    check(!VibeEngine.passesHardGate(pop, spec: focus), "Focus still avoids pop")
    let focusGain = VibeEngine.score(tagged, spec: focus) - VibeEngine.score(plain, spec: focus)
    check(near(focusGain, 0.40), "Focus should favor the tagged instrumental by 0.40, got \(focusGain)")

    // Words are the point on Chill and Hurt, so a tagged instrumental leans out.
    for vibe in [MoodVibe.chill, .heartbreak] {
        let spec = VibeEngine.taste(for: vibe)
        let cost = VibeEngine.score(plain, spec: spec) - VibeEngine.score(tagged, spec: spec)
        check(near(cost, 0.30), "\(vibe): an instrumental tag should cost 0.30, got \(cost)")
    }

    // Danceable is a Happy and Hype cue, and nothing else.
    let groove = song("d1", "Copper Wire", artist: "Juniper", genre: "Pop")
    let dance = song("d2", "Copper Wire", artist: "Juniper", genre: "Pop", extra: ["moods": ["danceable"]])
    for vibe in [MoodVibe.feelGood, .hype] {
        let spec = VibeEngine.taste(for: vibe)
        check(near(VibeEngine.cueMultiplier(groove, spec: spec), 1), "\(vibe): no cue without the tag")
        check(near(VibeEngine.cueMultiplier(dance, spec: spec), spec.cueWeight),
              "\(vibe): danceable should be a cue")
        check(VibeEngine.score(dance, spec: spec) > VibeEngine.score(groove, spec: spec),
              "\(vibe): danceable should score higher")
    }
    for vibe in [MoodVibe.chill, .heartbreak, .focus] {
        check(near(VibeEngine.cueMultiplier(dance, spec: VibeEngine.taste(for: vibe)), 1),
              "\(vibe): danceable isn't a cue")
    }
}

/// A library drome-audio-tag has been through: tempo, loudness and moods on
/// nearly every song at once.
func testTaggedLibrary() {
    let focus = VibeEngine.taste(for: .focus)
    let jazzRG: [String: Any] = ["trackGain": -1.0, "trackPeak": 0.7]
    // Heard by the tagger, not called instrumental: a singer, so not Focus.
    let vocalJazz = song("v1", "Blue Moon", artist: "Rowan", genre: "Jazz",
                         extra: ["bpm": 100, "replayGain": jazzRG, "moods": ["relaxed", "acoustic"]])
    check(!VibeEngine.passesHardGate(vocalJazz, spec: focus), "vocal jazz the tagger heard stays out of Focus")
    let trio = song("v2", "Blue Moon", artist: "Rowan", genre: "Jazz",
                    extra: ["bpm": 100, "replayGain": jazzRG, "moods": ["instrumental", "relaxed"]])
    check(VibeEngine.passesHardGate(trio, spec: focus), "tagged instrumental jazz plays on Focus")
    let untagged = song("v3", "Blue Moon", artist: "Rowan", genre: "Jazz")
    check(VibeEngine.passesHardGate(untagged, spec: focus), "an untagged library still gets jazz on Focus")
    let version = song("v4", "Blue Moon (Instrumental)", artist: "Rowan", genre: "Jazz",
                       extra: ["moods": ["relaxed"]])
    check(VibeEngine.passesHardGate(version, spec: focus), "an instrumental version plays on Focus")
    let violin = song("v5", "Partita No. 2", artist: "Rowan", genre: "Classical",
                      extra: ["moods": ["relaxed", "acoustic"]])
    check(VibeEngine.passesHardGate(violin, spec: focus),
          "classical stays instrumental when the tagger hesitates (strings can sound like a voice)")

    // Loud masters are the norm: loudness only lowers the energy guess.
    let loud: [String: Any] = ["trackGain": -9.5, "trackPeak": 0.99]
    let quiet: [String: Any] = ["trackGain": -2.0, "trackPeak": 0.6]
    let bare = song("c1", "Gravel Road", artist: "Wren", genre: "Country", extra: ["bpm": 100])
    let mastered = song("c2", "Gravel Road", artist: "Wren", genre: "Country",
                        extra: ["bpm": 100, "replayGain": loud])
    let soft = song("c3", "Gravel Road", artist: "Wren", genre: "Country",
                    extra: ["bpm": 100, "replayGain": quiet])
    let eBare = VibeEngine.estimatedEnergy(bare, genre: "Country")
    check(near(VibeEngine.estimatedEnergy(mastered, genre: "Country"), eBare),
          "a loud master doesn't raise the energy guess")
    check(VibeEngine.estimatedEnergy(soft, genre: "Country") < eBare - 0.05, "a quiet master lowers it")
    check(VibeEngine.passesHardGate(mastered, spec: VibeEngine.taste(for: .chill)),
          "a loud mid-tempo country song still plays on Chill")
    let banger = song("p1", "Neon", artist: "Kit", genre: "Pop",
                      extra: ["bpm": 122, "replayGain": ["trackGain": -11.0, "trackPeak": 0.99],
                              "moods": ["party", "danceable", "happy"]])
    let lift = VibeEngine.taste(for: .hype)
    check(lift.energy.contains(VibeEngine.estimatedEnergy(banger, genre: "Pop")),
          "a tagged party banger sits in Lift's band")

    // Reggae: happy, relaxed and danceable — the moods cancel, so Happy keeps it.
    check(near(VibeEngine.moodEnergyNudge(["danceable"]), 0.12), "danceable nudges energy up")
    let reggae = song("r1", "Island Morning", artist: "Moss", genre: "Reggae",
                      extra: ["bpm": 76, "replayGain": ["trackGain": -8.0, "trackPeak": 0.99],
                              "moods": ["happy", "relaxed", "danceable"]])
    check(VibeEngine.passesHardGate(reggae, spec: VibeEngine.taste(for: .feelGood)), "happy reggae plays on Happy")
    check(VibeEngine.passesHardGate(reggae, spec: VibeEngine.taste(for: .chill)), "and on Chill")

    // Aggressive isn't feel-good; relaxed is late-night.
    let angry = song("a1", "Iron", artist: "Flint", genre: "Hip-Hop", extra: ["moods": ["aggressive"]])
    check(VibeEngine.cueMultiplier(angry, spec: VibeEngine.taste(for: .feelGood)) < 1,
          "Happy leans away from aggressive songs")
    let mellow = song("n1", "Porchlight", artist: "Fern", genre: "Soul", extra: ["moods": ["relaxed"]])
    check(VibeEngine.cueMultiplier(mellow, spec: VibeEngine.taste(for: .lateNight)) > 1,
          "relaxed is a Late Night cue")
}

@main
struct VibeEngineTests {
    @MainActor
    static func main() {
        testCueMatching()
        testTempoAndLoudness()
        testLenientSongFields()
        testSeedsAndLanes()
        testPickConnected()
        testChillAndHurtSplit()
        testFeedbackMemory()
        testStationsAndLabels()
        testLeadRotation()
        testAnalyzerMoodTags()
        testTaggedLibrary()
        if failures > 0 {
            fputs("\(failures) vibe engine check(s) failed\n", stderr)
            exit(1)
        }
        print("vibe engine tests passed")
    }
}
