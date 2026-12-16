import Foundation

/// Builds vibe queues on-device. Two ways in, one set of rules:
///
/// - `pickConnected` — the main path. Candidates come the way Daily Mixes get
///   theirs: this listener's own artists that fit the vibe, those artists' top
///   songs, and songs similar to them. The mix is kept to one genre lane (plus
///   its neighbors) so it hangs together instead of jumping trap → metal → EDM.
/// - `pick` — genre pulls from the whole library. Used with no listening
///   history to seed from, and to top up a thin mix.
///
/// Either way every song has to clear the vibe's gate (no avoided genres, in
/// the energy band, instrumental for Focus, no skits or fragments). Scores
/// energy / vocal character / genre / title and mood cues — never ratings or
/// play count — plus how this listener has steered the vibe with skips.
enum VibeEngine {
    static let mixLength = 40

    struct Taste {
        /// Normalized GenreNormalizer names this vibe wants.
        var prefer: Set<String>
        var avoid: Set<String>
        /// Genre strings to ask Navidrome for (libraries tag wildly).
        var fetch: [String]
        /// 0 = lullaby, 1 = full send.
        var energy: ClosedRange<Double>
        var vocals: Vocals
        /// Words in the title / album that say "this belongs". Single words
        /// match whole words (plurals too); "word*" matches a prefix; phrases
        /// and marks like "op." match anywhere.
        var titleBoost: [String]
        var titleAvoid: [String]
        /// Mood tags (OpenSubsonic `moods`) that fit / fight the vibe.
        var moods: [String]
        var moodAvoid: [String]
        /// Prefer longer (classical / ambient) or shorter (hype) tracks.
        var durationBias: DurationBias
        /// Odds multiplier for a song with a title cue or matching mood tag.
        /// Mood vibes lean on these hard: genre and energy can't tell a sad
        /// song from a happy one, and titles are often all a library has.
        var cueWeight: Double = 1.4
        /// Odds multiplier for a `titleAvoid` / `moodAvoid` hit.
        var avoidWeight: Double = 0.45
    }

    enum Vocals {
        /// Classical / scores — spoken lyrics fight focus.
        case instrumental
        /// Country, heartbreak, late night — words are the point.
        case lyrical
        case either
    }

    enum DurationBias {
        case longer
        case shorter
        case none
    }

    private static let sadCues = [
        "cry", "crying", "tears", "sad", "lonely", "alone", "goodbye", "hurt",
        "broken", "heartbreak", "heartache", "miss", "missing", "gone", "empty",
        "without", "sorry", "lost", "funeral", "ghost", "leaving", "regret",
    ]
    private static let partyCues = ["party", "club", "banger", "workout", "turn up", "dance floor"]

    static func taste(for vibe: MoodVibe) -> Taste {
        switch vibe {
        case .focus:
            return Taste(
                prefer: ["Jazz", "Classical", "Ambient", "Soundtrack", "Blues"],
                avoid: ["Hip-Hop", "Dance", "Pop", "Metal", "Punk", "Country", "Rock",
                        "Electronic", "Indie", "Alternative"],
                fetch: ["Jazz", "Cool Jazz", "Smooth Jazz", "Bebop", "Instrumental",
                        "Classical", "Soundtrack", "Ambient", "Piano", "Score",
                        "Minimal", "Modern Classical", "New Age", "Blues"],
                // Jazz lands ~0.34; keep room for slow instrumentals without
                // pulling in mid-tempo vocal pop.
                energy: 0.0...0.40,
                vocals: .instrumental,
                titleBoost: ["piano", "sonata", "concerto", "nocturne", "prelude",
                             "adagio", "andante", "symphony", "quartet", "trio",
                             "quintet", "suite", "etude", "étude", "op.", "movement",
                             "score", "theme", "ambient", "meditation", "instrumental",
                             "solo", "sax*", "trumpet", "improvis*"],
                titleAvoid: ["remix", "radio edit", "feat", "ft.", "rap", "vocal*",
                             "sings", "lyrics"],
                moods: ["calm", "relaxed", "peaceful", "meditative", "atmospheric", "focus"],
                moodAvoid: ["aggressive", "party", "energetic", "angry"],
                durationBias: .longer)
        case .lateNight:
            return Taste(
                prefer: ["Jazz", "Soul", "R&B", "Blues", "Folk", "Ambient"],
                avoid: ["Dance", "Metal", "Punk", "Hip-Hop"],
                fetch: ["Jazz", "Soul", "R&B", "RnB", "Neo-Soul", "Blues",
                        "Singer/Songwriter", "Singer-Songwriter", "Quiet Storm"],
                energy: 0.08...0.42,
                vocals: .lyrical,
                titleBoost: ["night", "midnight", "moon", "sleep", "dream*", "quiet",
                             "stars", "lullaby", "slow", "rain", "blue", "late"],
                titleAvoid: partyCues + ["remix"],
                moods: ["calm", "relaxed", "romantic", "sensual", "dreamy", "mellow", "melancholic"],
                moodAvoid: ["aggressive", "party", "energetic"],
                durationBias: .none)
        case .chill:
            // Laid back, with words: country, folk, soul, slow R&B. Sad songs
            // belong to Hurt, so they lean out of here even when the genre fits.
            return Taste(
                prefer: ["Country", "Folk", "Indie", "Soul", "R&B", "Reggae"],
                avoid: ["Dance", "Electronic", "Metal", "Hip-Hop", "Classical", "Punk"],
                fetch: ["Country", "Americana", "Folk", "Alt-Country", "Alt Country",
                        "Singer/Songwriter", "Singer-Songwriter", "Acoustic", "Soul",
                        "Neo-Soul", "R&B", "Reggae"],
                energy: 0.18...0.48,
                vocals: .lyrical,
                titleBoost: ["highway", "whiskey", "truck", "cowboy", "porch",
                             "acoustic", "river", "dirt", "town", "road", "home",
                             "summer", "sunday", "slow", "easy", "lazy"],
                titleAvoid: partyCues + ["remix", "edm", "cry", "crying", "tears",
                                         "funeral", "goodbye", "lonely"],
                moods: ["relaxed", "calm", "mellow", "warm", "peaceful", "chill"],
                moodAvoid: ["aggressive", "party", "sad", "angry"],
                durationBias: .none)
        case .heartbreak:
            // Pop / indie / alternative sit right at the top of the band, so
            // a sad title or a song this listener already kept here gets a
            // little more room (see `pickConnected`).
            return Taste(
                prefer: ["Indie", "Folk", "Alternative", "R&B", "Soul", "Pop"],
                avoid: ["Dance", "Metal", "Punk", "Hip-Hop", "Electronic"],
                fetch: ["Indie", "Folk", "Singer/Songwriter", "Singer-Songwriter",
                        "Alternative", "Sadcore", "Ballad", "R&B", "Soul"],
                energy: 0.10...0.56,
                vocals: .lyrical,
                titleBoost: sadCues + ["heart", "rain", "over", "never", "cold",
                                       "blue", "fade", "used to", "remember", "last"],
                titleAvoid: partyCues + ["happy", "sunshine", "celebrate", "remix"],
                moods: ["sad", "melancholic", "melancholy", "heartbreak", "lonely",
                        "bittersweet", "emotional"],
                moodAvoid: ["happy", "party", "energetic", "aggressive"],
                durationBias: .none,
                cueWeight: 2.8)
        case .feelGood:
            return Taste(
                prefer: ["Pop", "Funk", "Soul", "Reggae", "Indie", "Dance", "Latin"],
                avoid: ["Metal", "Classical", "Ambient", "Punk"],
                fetch: ["Pop", "Funk", "Disco", "Reggae", "Indie Pop", "Soul",
                        "Motown", "Ska", "Latin"],
                energy: 0.48...0.82,
                vocals: .either,
                titleBoost: ["happy", "sun", "sunny", "sunshine", "summer", "love",
                             "good", "dance", "dancing", "smile", "fun", "together",
                             "alive", "light", "golden", "shine", "sweet", "celebrate",
                             "joy", "beautiful", "groove"],
                titleAvoid: sadCues + ["dead", "die"],
                moods: ["happy", "upbeat", "joyful", "cheerful", "uplifting", "fun", "party",
                        "danceable"],
                moodAvoid: ["sad", "melancholic", "melancholy", "dark", "angry", "aggressive"],
                durationBias: .none,
                cueWeight: 2.0)
        case .hype:
            return Taste(
                prefer: ["Hip-Hop", "Dance", "Electronic", "Rock", "Punk", "Metal"],
                avoid: ["Classical", "Ambient", "Soundtrack", "Folk", "Country", "Jazz"],
                fetch: ["Hip-Hop", "Hip Hop", "Rap", "Trap", "EDM", "Dance",
                        "Electronic", "Rock", "Punk", "Metal"],
                energy: 0.62...1.0,
                vocals: .either,
                // Lift: a workout station, so gym words count as much as loud ones.
                titleBoost: ["fire", "run", "go", "up", "power", "wild", "loud", "hype",
                             "rage", "jump", "bounce", "turn up", "energy", "beast",
                             "fight", "war", "boss", "riot", "party", "workout", "gym",
                             "lift", "pump", "stronger", "harder", "sweat", "grind",
                             "champion", "unstoppable", "warrior", "go hard"],
                titleAvoid: ["lullaby", "nocturne", "adagio", "sleep", "acoustic",
                             "ballad", "unplugged", "piano version", "stripped"],
                moods: ["energetic", "aggressive", "party", "intense", "powerful", "angry",
                        "danceable"],
                moodAvoid: ["calm", "relaxed", "sad", "melancholic", "mellow", "sleepy"],
                durationBias: .shorter)
        case .lucky:
            return Taste(
                prefer: [],
                avoid: [],
                fetch: [],
                energy: 0...1,
                vocals: .either,
                titleBoost: [],
                titleAvoid: [],
                moods: [],
                moodAvoid: [],
                durationBias: .none)
        }
    }

    // MARK: - Listener-seeded mixes

    /// One play from history, weighted by recency, stars and ratings.
    struct Play: Sendable {
        var song: Song
        var weight: Double
    }

    /// An artist this listener plays whose songs sit in the vibe.
    struct SeedArtist: Equatable, Sendable {
        var key: String
        var id: String?
        var name: String
        /// Their most common normalized genre ("" when untagged).
        var genre: String
        /// How much this listener plays them (steered by skips / Tune Your Taste).
        var weight: Double
        /// 0…1: how well the songs we've seen from them fit the vibe.
        var fit: Double
        var songs: [Song]

        /// Play pull compressed, so one obsession doesn't own every vibe.
        var strength: Double { pow(max(weight, 0), 0.7) * fit }
    }

    /// The genre room a mix stays in.
    struct Lanes: Equatable, Sendable {
        /// Where most of the mix comes from ("" when the seeds are untagged).
        var primary: String
        /// Genres next to it that can fill in around the edges.
        var neighbors: Set<String>
        /// Seed artists whose top / similar songs get fetched, strongest first.
        var expand: [SeedArtist]
        /// Seed artists in these lanes (their played songs are candidates).
        var members: [SeedArtist]
    }

    /// Where a candidate came from. Closer to the listener ranks higher.
    enum Source: Int, Comparable, Sendable {
        /// Played in this vibe before and not skipped.
        case keptInVibe = 0
        /// A seed artist's song this listener has played.
        case seedHistory
        /// One of a seed artist's top songs.
        case seedTop
        /// Similar to a seed artist (Last.fm via Navidrome).
        case similar
        /// The lane's genre, from anywhere in the library.
        case lane
        /// The vibe's genres, from anywhere (fallback / top-up).
        case genrePool

        var factor: Double {
            switch self {
            case .keptInVibe: return 1.3
            case .seedHistory: return 1.2
            case .seedTop: return 1.12
            case .similar: return 1.08
            case .lane: return 0.95
            case .genrePool: return 0.85
            }
        }

        static func < (lhs: Source, rhs: Source) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    struct Candidate: Sendable {
        var song: Song
        var source: Source
    }

    /// This listener's artists that fit the vibe, strongest first.
    static func seedArtists(
        vibe: MoodVibe,
        plays: [Play],
        memory: ListenerMemory = .empty,
        feedback: VibeFeedback = .empty,
        now: TimeInterval = Date().timeIntervalSince1970,
        limit: Int = 24
    ) -> [SeedArtist] {
        guard vibe != .lucky else { return [] }
        return seedArtists(
            spec: taste(for: vibe), plays: plays, memory: memory, feedback: feedback,
            now: now, limit: limit)
    }

    /// This listener's artists that fit `spec` (a station's taste, or a Made
    /// for you season / weather card's), strongest first.
    static func seedArtists(
        spec: Taste,
        plays: [Play],
        memory: ListenerMemory = .empty,
        feedback: VibeFeedback = .empty,
        now: TimeInterval = Date().timeIntervalSince1970,
        limit: Int = 24
    ) -> [SeedArtist] {
        struct Tally {
            var id: String?
            var name: String
            var weight: Double = 0
            var songs: [Song] = []
            var songIDs = Set<String>()
            var genres: [String: Int] = [:]
        }
        var tallies: [String: Tally] = [:]
        for play in plays {
            let song = play.song
            guard !song.isPreview, let key = artistKey(song) else { continue }
            let name = (song.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let genre = normalizedGenre(song)
            var tally = tallies[key] ?? Tally(id: song.artistId, name: name)
            tally.weight += play.weight * memory.steer(genre: genre, artist: song.artistId)
            if tally.songIDs.insert(song.id).inserted { tally.songs.append(song) }
            if let genre { tally.genres[genre, default: 0] += 1 }
            tallies[key] = tally
        }

        var seeds: [SeedArtist] = []
        for (key, tally) in tallies {
            let genre = tally.genres.max {
                $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key
            }?.key ?? ""
            if !genre.isEmpty, spec.avoid.contains(genre) { continue }
            let fits = tally.songs.map { songFit($0, spec: spec) }
            guard !fits.isEmpty else { continue }
            let fit = fits.reduce(0, +) / Double(fits.count) * feedback.artistFactor(key, now: now)
            // ~0.45 is a wanted genre a little off the energy band (rock for
            // Hype), or an unlisted genre right in it.
            guard fit >= 0.45 else { continue }
            seeds.append(SeedArtist(
                key: key, id: tally.id, name: tally.name, genre: genre,
                weight: tally.weight, fit: fit, songs: tally.songs))
        }
        seeds.sort { $0.strength != $1.strength ? $0.strength > $1.strength : $0.key < $1.key }
        return Array(seeds.prefix(limit))
    }

    /// Who a tuner station could open its next mix with, in turn order:
    /// `circle` (strongest first) without whoever opened the last one. Those
    /// who haven't opened a mix yet go first, strongest first, then the rest,
    /// the longest ago first. `opened` is newest last.
    static func nextLeads(_ circle: [SeedArtist], opened: [String]) -> [SeedArtist] {
        var last: [String: Int] = [:]
        for (turn, key) in opened.enumerated() { last[key] = turn }
        return circle.enumerated()
            .filter { $0.element.key != opened.last }
            .sorted { a, b in
                let x = last[a.element.key] ?? -1
                let y = last[b.element.key] ?? -1
                return x != y ? x < y : a.offset < b.offset
            }
            .map(\.element)
    }

    /// 0…1: does this song sit in the vibe? 0 when it fails the gate.
    static func songFit(_ song: Song, spec: Taste) -> Double {
        guard passesHardGate(song, spec: spec) else { return 0 }
        return min(1, max(0, score(song, spec: spec) / 1.4))
    }

    /// Mostly the listener's strongest lane for the vibe, sometimes another one
    /// they also play — so Hype isn't the same room every time, but each play
    /// is one room. The room is always a genre the vibe wants when the
    /// listener has one, so a hip-hop fan's Happy doesn't turn into Hype.
    static func chooseLanes(
        _ seeds: [SeedArtist],
        vibe: MoodVibe,
        expandPrimary: Int = 5,
        expandNeighbors: Int = 2,
        random: () -> Double = { Double.random(in: 0..<1) }
    ) -> Lanes? {
        chooseLanes(
            seeds, prefer: taste(for: vibe).prefer, expandPrimary: expandPrimary,
            expandNeighbors: expandNeighbors, random: random)
    }

    /// `chooseLanes(_:vibe:)` for any taste: the room is one of `prefer`'s
    /// genres when the listener plays one.
    static func chooseLanes(
        _ seeds: [SeedArtist],
        prefer: Set<String>,
        expandPrimary: Int = 5,
        expandNeighbors: Int = 2,
        random: () -> Double = { Double.random(in: 0..<1) }
    ) -> Lanes? {
        guard !seeds.isEmpty else { return nil }
        var laneWeight: [String: Double] = [:]
        for seed in seeds { laneWeight[seed.genre, default: 0] += seed.strength }
        let ranked = laneWeight.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        let wanted = ranked.filter { prefer.contains($0.key) }
        let options = wanted.isEmpty ? ranked : wanted
        let primary = weightedChoice(options.map { ($0.key, pow($0.value, 1.5)) }, random: random)
            ?? options[0].key

        let neighbors: Set<String> = primary.isEmpty ? [] : Set(ranked.map(\.key).filter {
            !$0.isEmpty && $0 != primary && SessionFlow.genreFit(primary, $0, strict: true) >= 0.78
        })
        let primarySeeds = seeds.filter { $0.genre == primary }
        let neighborSeeds = seeds.filter { neighbors.contains($0.genre) }
        let expand = weightedPick(primarySeeds, count: expandPrimary, random: random)
            + neighborSeeds.prefix(expandNeighbors)
        return Lanes(
            primary: primary,
            neighbors: neighbors,
            expand: expand,
            members: primarySeeds + neighborSeeds)
    }

    /// The tuner's mix from listener-seeded candidates: gate, score, sample with
    /// an artist cap, then walk the energy so it doesn't lurch.
    static func pickConnected(
        vibe: MoodVibe,
        candidates: [Candidate],
        lanes: Lanes?,
        excluded: Set<String>,
        memory: ListenerMemory = .empty,
        feedback: VibeFeedback = .empty,
        count: Int = mixLength,
        now: TimeInterval = Date().timeIntervalSince1970,
        random: () -> Double = { Double.random(in: 0..<1) }
    ) -> [Song] {
        guard vibe != .lucky else { return [] }
        return pickConnected(
            spec: taste(for: vibe), candidates: candidates, lanes: lanes, excluded: excluded,
            memory: memory, feedback: feedback, count: count, now: now, random: random)
    }

    /// `pickConnected(vibe:…)` held to any taste.
    static func pickConnected(
        spec: Taste,
        candidates: [Candidate],
        lanes: Lanes?,
        excluded: Set<String>,
        memory: ListenerMemory = .empty,
        feedback: VibeFeedback = .empty,
        count: Int = mixLength,
        now: TimeInterval = Date().timeIntervalSince1970,
        random: () -> Double = { Double.random(in: 0..<1) }
    ) -> [Song] {
        // Same song from two sources: the closer source wins. Then one version
        // per song, so a remaster and the original don't both turn up.
        var best: [String: Candidate] = [:]
        for candidate in candidates
        where !excluded.contains(candidate.song.id) && !candidate.song.isPreview {
            if let old = best[candidate.song.id], old.source <= candidate.source { continue }
            best[candidate.song.id] = candidate
        }
        var versions: [String: Candidate] = [:]
        let ordered = best.values.sorted {
            $0.source != $1.source ? $0.source < $1.source : $0.song.id < $1.song.id
        }
        for candidate in ordered {
            let key = songKey(candidate.song)
            if versions[key] == nil { versions[key] = candidate }
        }

        var scored: [(Song, Double)] = []
        for candidate in versions.values {
            let song = candidate.song
            let cued = Haystack(song).hasAny(spec.titleBoost)
            let allowance = 0.06 + (cued ? 0.06 : 0) + (candidate.source == .keptInVibe ? 0.08 : 0)
            guard passesHardGate(song, spec: spec, allowance: allowance) else { continue }
            var s = personalScore(score(song, spec: spec), song: song, memory: memory)
            s *= candidate.source.factor
            s *= laneFactor(song, lanes: lanes)
            s *= feedback.songFactor(song.id, now: now)
            if let key = artistKey(song) { s *= feedback.artistFactor(key, now: now) }
            guard s > 0.4 else { continue }
            // Squared so a clearly better fit is clearly likelier (a 40-song
            // sample from a few hundred flattens small gaps), then the cues
            // as odds.
            scored.append((song, s * s * cueMultiplier(song, spec: spec)))
        }
        // Dictionary order is random; sort so a seeded `random` is repeatable.
        scored.sort { $0.0.id < $1.0.id }

        let sampled = weightedSample(scored, count: count, perArtist: max(2, count / 13), random: random)
        let weights = Dictionary(scored.map { ($0.0.id, $0.1) }, uniquingKeysWith: { a, _ in a })
        return sequence(sampled, strictGenre: true, weights: weights)
    }

    /// In the lane: full weight. Next door: most of it. Elsewhere: a little,
    /// so a great fit can still show up without changing the room.
    static func laneFactor(_ song: Song, lanes: Lanes?) -> Double {
        guard let lanes, !lanes.primary.isEmpty else { return 1 }
        guard let genre = normalizedGenre(song) else { return 0.8 }
        if genre == lanes.primary { return 1 }
        if lanes.neighbors.contains(genre)
            || SessionFlow.genreFit(lanes.primary, genre, strict: true) >= 0.78 {
            return 0.82
        }
        return 0.5
    }

    // MARK: - Genre-pool mixes

    static func pick(
        vibe: MoodVibe,
        from songs: [Song],
        excluded: Set<String>,
        memory: ListenerMemory = .empty,
        feedback: VibeFeedback = .empty,
        count: Int = mixLength
    ) -> [Song] {
        if vibe == .lucky {
            let pool = songs.filter { !excluded.contains($0.id) }.uniquedByID()
            return Array(pool.shuffled().prefix(max(1, count)))
        }
        return pick(
            spec: taste(for: vibe), strict: vibe == .focus, from: songs, excluded: excluded,
            memory: memory, feedback: feedback, count: count)
    }

    /// `pick(vibe:…)` held to any taste. `strict` never falls back to loose
    /// genre matches (Focus: untagged pop breaks an instrumental mix).
    static func pick(
        spec: Taste,
        strict: Bool = false,
        from songs: [Song],
        excluded: Set<String>,
        memory: ListenerMemory = .empty,
        feedback: VibeFeedback = .empty,
        count: Int = mixLength
    ) -> [Song] {
        let limit = max(1, count)
        let pool = songs.filter { !excluded.contains($0.id) }.uniquedByID()
        guard !pool.isEmpty else { return [] }

        // Prefer hard-gated fits. Never fall back to the full pool (that used to
        // re-admit avoid-genre tracks from untagged random pulls).
        let hard = pool.filter { passesHardGate($0, spec: spec) }
        let preferred = pool.filter { song in
            guard !isFiller(song), let g = normalizedGenre(song) else { return false }
            return spec.prefer.contains(g) && !spec.avoid.contains(g)
        }
        let soft = pool.filter { song in
            guard !isFiller(song) else { return false }
            let g = normalizedGenre(song)
            if let g, spec.avoid.contains(g) { return false }
            return true
        }

        let candidatePool: [Song]
        if hard.count >= 8 {
            candidatePool = hard
        } else if preferred.count >= 8 {
            candidatePool = preferred
        } else if !hard.isEmpty {
            candidatePool = hard
        } else if !preferred.isEmpty {
            candidatePool = preferred
        } else if strict {
            // Focus stays strict — soft untagged junk breaks the instrumental vibe.
            candidatePool = hard.isEmpty ? preferred : hard
        } else {
            candidatePool = soft
        }
        guard !candidatePool.isEmpty else { return [] }

        func steered(_ song: Song, _ value: Double) -> Double {
            var s = personalScore(value, song: song, memory: memory)
            s *= feedback.songFactor(song.id)
            if let key = artistKey(song) { s *= feedback.artistFactor(key) }
            return s * cueMultiplier(song, spec: spec)
        }

        var scored = candidatePool.compactMap { song -> (Song, Double)? in
            let s = steered(song, score(song, spec: spec))
            // Prefer-genre tracks always stay eligible even if energy is a bit off.
            if let g = normalizedGenre(song), spec.prefer.contains(g) {
                return (song, max(0.4, s))
            }
            return s > 0.35 ? (song, s) : nil
        }
        if scored.count < 12 {
            scored = candidatePool.compactMap { song -> (Song, Double)? in
                let g = normalizedGenre(song)
                if let g, spec.avoid.contains(g) { return nil }
                return (song, max(0.25, steered(song, score(song, spec: spec))))
            }
        }
        // Weighted random sample — not "always the same top band shuffled".
        let sampled = weightedSample(scored, count: limit, perArtist: max(3, limit / 10))
        return sequence(sampled, strictGenre: true, weights: Dictionary(scored.map { ($0.0.id, $0.1) }, uniquingKeysWith: { a, _ in a }))
    }

    /// Inside a vibe, lean toward artists and genres this listener actually plays.
    /// A zero-history profile leaves the score untouched, and a miss can't
    /// pull the song out of the vibe — it only reorders the room.
    /// Skips and Tune Your Taste picks lean it further, even on a cold profile.
    private static func personalScore(_ score: Double, song: Song, memory: ListenerMemory) -> Double {
        let genre = normalizedGenre(song)
        let steer = memory.steer(genre: genre, artist: song.artistId)
        guard memory.hasSignal else { return score * steer }
        let affinity = memory.affinity(genre: genre, artist: song.artistId)
        return score * (0.72 + 0.56 * affinity) * steer
    }

    /// Walk the chosen set so energy and genre don't lurch between songs.
    static func sequence(_ songs: [Song], vibe: MoodVibe, weights: [String: Double]) -> [Song] {
        sequence(songs, strictGenre: vibe != .lucky, weights: weights)
    }

    /// `strictGenre`: keep neighbours in one genre room. Off for Lucky, and
    /// for holiday cards that run across every genre.
    static func sequence(_ songs: [Song], strictGenre: Bool, weights: [String: Double]) -> [Song] {
        let tracks = songs.map { song -> FlowTrack in
            let genre = normalizedGenre(song) ?? ""
            let energy = estimatedEnergy(song, genre: genre.isEmpty ? nil : genre)
            return FlowTrack(
                id: song.id,
                artist: song.artistId ?? song.artist ?? "",
                album: song.albumId ?? song.album ?? "",
                genre: genre,
                energy: energy,
                year: song.year ?? 0,
                weight: weights[song.id] ?? 0.4)
        }
        let ordered = SessionFlow.arrange(tracks, strictGenre: strictGenre)
        var byID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let sequenced = ordered.compactMap { byID.removeValue(forKey: $0.id) }
        if sequenced.count == songs.count { return sequenced }
        return sequenced + byID.values
    }

    /// Skits, interludes and sub-minute fragments: never a station's song,
    /// however thin the pool is.
    static func isFiller(_ song: Song) -> Bool {
        if let seconds = song.duration, seconds > 0, seconds < 60 { return true }
        let words = song.title.lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) })
        return words.contains { $0 == "skit" || $0 == "interlude" }
    }

    /// Hard filters so relax paths can't pull hype/pop/electronic into Focus.
    /// `allowance` is how far above the energy band a song may sit.
    static func passesHardGate(_ song: Song, spec: Taste, allowance: Double = 0.06) -> Bool {
        if isFiller(song) { return false }
        let genre = normalizedGenre(song)
        if let genre, spec.avoid.contains(genre) { return false }

        let energy = estimatedEnergy(song, genre: genre)
        if energy > spec.energy.upperBound + allowance { return false }
        // Also reject tracks that are way too sleepy for high-energy vibes.
        if energy < spec.energy.lowerBound - 0.18 { return false }

        if spec.vocals == .instrumental, !looksInstrumental(song, hay: Haystack(song), genre: genre) {
            return false
        }
        return true
    }

    /// Sample `count` songs without replacement, weighted by fit score, with at
    /// most `perArtist` from any one artist while the pool allows it. A pool
    /// that can't fill the mix that way (one big artist) stretches the cap to
    /// double rather than coming up short.
    static func weightedSample(
        _ scored: [(Song, Double)],
        count: Int,
        perArtist: Int = .max,
        random: () -> Double = { Double.random(in: 0..<1) }
    ) -> [Song] {
        guard !scored.isEmpty else { return [] }
        var pool = scored
        var out: [Song] = []
        /// Drawn while their artist was capped, in draw order.
        var overflow: [Song] = []
        var perArtistCount: [String: Int] = [:]
        out.reserveCapacity(min(count, pool.count))
        while out.count < count, !pool.isEmpty {
            let total = pool.reduce(0.0) { $0 + max(0.05, $1.1) }
            var ticket = random() * total
            var pick = pool.count - 1
            for (i, item) in pool.enumerated() {
                ticket -= max(0.05, item.1)
                if ticket <= 0 {
                    pick = i
                    break
                }
            }
            let song = pool.remove(at: pick).0
            let artist = artistKey(song) ?? song.id
            guard perArtistCount[artist, default: 0] < perArtist else {
                overflow.append(song)
                continue
            }
            perArtistCount[artist, default: 0] += 1
            out.append(song)
        }
        let stretched = perArtist > Int.max / 2 ? perArtist : perArtist * 2
        for song in overflow where out.count < count {
            let artist = artistKey(song) ?? song.id
            guard perArtistCount[artist, default: 0] < stretched else { continue }
            perArtistCount[artist, default: 0] += 1
            out.append(song)
        }
        return out
    }

    static func score(_ song: Song, spec: Taste) -> Double {
        let genre = normalizedGenre(song)
        let hay = Haystack(song)

        var score = 0.45

        if let genre {
            if spec.prefer.contains(genre) { score += 0.38 }
            if spec.avoid.contains(genre) { score -= 0.55 }
        } else {
            score -= 0.08
        }

        let energy = estimatedEnergy(song, genre: genre)
        if spec.energy.contains(energy) {
            score += 0.28
        } else {
            let mid = (spec.energy.lowerBound + spec.energy.upperBound) / 2
            let dist = abs(energy - mid)
            score -= min(0.4, dist * 0.7)
        }

        switch spec.vocals {
        case .instrumental:
            if looksInstrumental(song, hay: hay, genre: genre) { score += 0.22 }
            else { score -= 0.18 }
        case .lyrical:
            if looksInstrumental(song, hay: hay, genre: genre) { score -= 0.16 }
            else { score += 0.14 }
        case .either:
            break
        }

        if hay.hasAny(spec.titleBoost) { score += 0.2 }
        if hay.hasAny(spec.titleAvoid) { score -= 0.28 }

        // Mood tags are the one real mood signal a library can carry.
        if let moods = song.moods?.map({ $0.lowercased() }), !moods.isEmpty {
            if moods.contains(where: { m in spec.moods.contains { m.contains($0) } }) { score += 0.3 }
            if moods.contains(where: { m in spec.moodAvoid.contains { m.contains($0) } }) { score -= 0.3 }
        }

        let seconds = song.duration ?? 0
        switch spec.durationBias {
        case .longer:
            if seconds >= 240 { score += 0.1 }
            if seconds >= 360 { score += 0.08 }
            if seconds > 0 && seconds < 150 { score -= 0.12 }
        case .shorter:
            if seconds > 0 && seconds <= 210 { score += 0.08 }
            if seconds >= 360 { score -= 0.12 }
        case .none:
            break
        }

        return score
    }

    /// Title words and mood tags as odds, not a nudge. For Hurt and Happy
    /// they're the only per-song mood evidence most libraries carry.
    static func cueMultiplier(_ song: Song, spec: Taste) -> Double {
        let hay = Haystack(song)
        var odds = 1.0
        if hay.hasAny(spec.titleBoost) { odds *= spec.cueWeight }
        if hay.hasAny(spec.titleAvoid) { odds *= spec.avoidWeight }
        if let moods = song.moods?.map({ $0.lowercased() }), !moods.isEmpty {
            if moods.contains(where: { tag in spec.moods.contains { tag.contains($0) } }) {
                odds *= spec.cueWeight
            }
            if moods.contains(where: { tag in spec.moodAvoid.contains { tag.contains($0) } }) {
                odds *= spec.avoidWeight
            }
        }
        return odds
    }

    static func normalizedGenre(_ song: Song) -> String? {
        guard let raw = song.genre, !raw.isEmpty else { return nil }
        return GenreNormalizer.shared.normalize(raw)
    }

    /// Who a song is by, for artist caps and per-vibe skips.
    static func artistKey(_ song: Song) -> String? {
        if let id = song.artistId, !id.isEmpty { return id }
        let name = (song.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return name.isEmpty ? nil : name
    }

    /// Artist + title with release-version noise trimmed, so one song's
    /// remaster, single, and album cut count as one song.
    static func songKey(_ song: Song) -> String {
        var title = song.title.lowercased()
        let versionMarks = [" (remaster", " - remaster", " [remaster", " (deluxe", " - single",
                            " (single", " (album version", " - album version", " (explicit",
                            " (clean", " [explicit", " - explicit"]
        for mark in versionMarks {
            if let range = title.range(of: mark) { title = String(title[..<range.lowerBound]) }
        }
        let artist = (song.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(artist)|\(title.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    /// Energy 0…1 from genre + title when the library has no BPM.
    /// Uses Aura-adapted `Energy` keyword table, then nudges by normalized genre.
    /// A tagged tempo, ReplayGain loudness or mood tag reshapes the guess.
    static func estimatedEnergy(_ song: Song, genre: String?) -> Double {
        var e = Energy.score(song)
        // Prefer the normalized GenreNormalizer bucket when it disagrees with raw tags.
        if let genre {
            let keyed = Energy.score(genre: genre)
            e = (e + keyed) / 2
        }
        if let tempo = tempoEnergy(song.bpm) { e = e * 0.7 + tempo * 0.3 }
        // Loudness only ever brings the guess down. Nearly everything mastered
        // since the 2000s is loud whatever it feels like — a gentle country
        // song reads like a banger — while a quiet master really is a calm one.
        if let loud = loudnessEnergy(song.replayGain), loud < e { e = e * 0.75 + loud * 0.25 }
        e += moodEnergyNudge(song.moods)
        return min(1, max(0, e))
    }

    /// 60 bpm ≈ 0.15, 100 ≈ 0.55, 128 ≈ 0.8. Half-time hip-hop (85–95) lands
    /// mid-scale rather than "slow"; the genre estimate carries the rest.
    static func tempoEnergy(_ bpm: Int?) -> Double? {
        guard let bpm, (40...240).contains(bpm) else { return nil }
        let curve: [(bpm: Double, energy: Double)] = [
            (40, 0.05), (60, 0.15), (80, 0.38), (100, 0.55),
            (120, 0.70), (128, 0.80), (150, 0.88), (175, 0.95),
        ]
        let x = Double(bpm)
        guard x < curve[curve.count - 1].bpm else { return curve[curve.count - 1].energy }
        for i in 1..<curve.count where x <= curve[i].bpm {
            let a = curve[i - 1], b = curve[i]
            return a.energy + (b.energy - a.energy) * (x - a.bpm) / (b.bpm - a.bpm)
        }
        return nil
    }

    /// ReplayGain is a loudness reading: a loud master needs a big cut
    /// (~2 dB for quiet acoustic, ~10 dB for a brickwalled banger). Navidrome
    /// sends 0 dB / peak 1 for untagged files — treated as unknown.
    static func loudnessEnergy(_ gain: ReplayGainInfo?) -> Double? {
        guard let trackGain = gain?.measuredTrackGain else { return nil }
        return min(1, max(0, (Double(-trackGain) - 1) / 10))
    }

    private static let energeticMoods = ["energetic", "aggressive", "party", "upbeat",
                                         "intense", "powerful", "excited", "angry",
                                         "danceable"]
    private static let calmMoods = ["calm", "relaxed", "mellow", "peaceful", "sad",
                                    "melanchol", "dreamy", "chill", "soft", "sleepy",
                                    "meditative"]
    /// The words drome-audio-tag writes besides "instrumental": any of them
    /// means the song went through its models.
    static let analyzerMoods: Set<String> = ["happy", "sad", "relaxed", "aggressive", "party",
                                             "danceable", "acoustic", "electronic"]

    static func moodEnergyNudge(_ moods: [String]?) -> Double {
        guard let moods, !moods.isEmpty else { return 0 }
        let lower = moods.map { $0.lowercased() }
        let up = lower.contains { m in energeticMoods.contains { m.contains($0) } }
        let down = lower.contains { m in calmMoods.contains { m.contains($0) } }
        guard up != down else { return 0 }
        return up ? 0.12 : -0.12
    }

    static func looksInstrumental(_ song: Song, hay: Haystack, genre: String?) -> Bool {
        // The companion's audio tagger hears it directly (Essentia's
        // voice/instrumental model) and writes it as a mood.
        let moods = song.moods?.map { $0.lowercased() } ?? []
        if moods.contains("instrumental") {
            return true
        }
        // Kept even when the tagger hesitated: its voice model can take a
        // solo violin or cello for a singer.
        if genre == "Classical" || genre == "Ambient" || genre == "Soundtrack" {
            return true
        }
        if hay.has("instrumental") {
            return true
        }
        // The tagger listened and didn't call it instrumental (it needs to be
        // 75% sure): most likely there's a voice, so the guesses below would
        // let vocal jazz into Focus.
        if moods.contains(where: analyzerMoods.contains) {
            return false
        }
        // Jazz/Blues are often instrumental; treat as such unless clearly vocal.
        if genre == "Jazz" || genre == "Blues" {
            return !hay.hasAny(["vocal*", "sings", "feat", "ft.", "lyrics"])
        }
        return hay.hasAny(["instrumental", "piano", "sonata", "concerto", "symphony",
                           "quartet", "trio", "quintet", "nocturne", "etude", "étude",
                           "op.", "score", "solo piano"])
    }

    /// Title, album, artist and genre, for cue words.
    struct Haystack {
        let text: String
        let words: Set<String>

        init(_ song: Song) {
            self.init(text: [song.title, song.album, song.artist, song.genre]
                .compactMap { $0 }
                .joined(separator: " "))
        }

        /// Any text, such as a title alone.
        init(text raw: String) {
            text = raw.lowercased()
            words = Set(text
                .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") })
                .map(String.init))
        }

        /// Whole words (and their plural), so "go" no longer hits "gone" and
        /// "rain" no longer hits "train". "word*" matches a prefix; phrases and
        /// marks like "op." match anywhere in the text.
        func has(_ cue: String) -> Bool {
            if cue.hasSuffix("*") {
                let stem = String(cue.dropLast())
                return words.contains { $0.hasPrefix(stem) }
            }
            if cue.allSatisfy({ $0.isLetter || $0 == "'" }) {
                return words.contains(cue) || words.contains(cue + "s")
            }
            return text.contains(cue)
        }

        func hasAny(_ cues: [String]) -> Bool { cues.contains(where: has) }
    }

    // MARK: - Sampling helpers

    private static func weightedChoice<T>(_ items: [(T, Double)], random: () -> Double) -> T? {
        let total = items.reduce(0.0) { $0 + max(0, $1.1) }
        guard total > 0 else { return items.first?.0 }
        var ticket = random() * total
        for item in items {
            ticket -= max(0, item.1)
            if ticket <= 0 { return item.0 }
        }
        return items.last?.0
    }

    /// Up to `count` seeds, weighted by strength, without replacement.
    private static func weightedPick(
        _ seeds: [SeedArtist], count: Int, random: () -> Double
    ) -> [SeedArtist] {
        var pool = seeds
        var out: [SeedArtist] = []
        while out.count < count, !pool.isEmpty {
            guard let chosen = weightedChoice(pool.map { ($0.key, $0.strength) }, random: random),
                  let index = pool.firstIndex(where: { $0.key == chosen }) else { break }
            out.append(pool.remove(at: index))
        }
        return out
    }
}
