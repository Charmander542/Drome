import Foundation

/// Implicit taste from what this listener actually finishes and rates.
///
/// Confidence grows with repeats and decays with a three-week half-life, the
/// same shape as implicit-feedback recommenders (plays are confidence, not a
/// rating). Shared-library play counts stay out of this — only this phone's
/// history is counted.
///
/// Two steering signals sit on top:
/// - Early skips of shuffled / autoplayed songs. They fade on the same curve,
///   so one bad-mood skip doesn't bury an artist for good.
/// - Tune Your Taste picks ("more" / "less" per artist or genre). These
///   don't fade; this listener's own plays and ratings still win over them.
struct ListenerMemory: Sendable {
    var genre: [String: Double]
    var artist: [String: Double]
    /// Display name keyed by a lowercased name. Plays land here even when
    /// the song was never starred — this is what outside-library search uses.
    var artistNameWeight: [String: Double]
    var artistNameDisplay: [String: String]
    /// Decayed mass of positive observations. Cold start stays neutral below ~6.
    var mass: Double
    var updatedAt: TimeInterval
    /// Decayed early-skip weight, by artist id and normalized genre.
    var artistAversion: [String: Double] = [:]
    var genreAversion: [String: Double] = [:]
    /// Tune Your Taste: +1 more, -1 less. Artist ids / normalized genres.
    var tunedArtists: [String: Int] = [:]
    var tunedGenres: [String: Int] = [:]

    static let halfLife: TimeInterval = 21 * 24 * 3600
    static let empty = ListenerMemory(
        genre: [:], artist: [:], artistNameWeight: [:], artistNameDisplay: [:],
        mass: 0, updatedAt: 0)

    /// A skip only teaches when the song was on for less than this.
    static let earlySkipSeconds: TimeInterval = 30
    /// What one early skip adds. Artist carries most of it; a genre is broad,
    /// so it takes a run of skips before the whole genre leans down.
    static let skipArtistAmount = 1.0
    static let skipGenreAmount = 0.35
    /// What a Tune Your Taste "more" is worth, as if it were a few plays.
    static let tunedArtistAmount = 3.0
    static let tunedGenreAmount = 2.0

    var hasSignal: Bool { mass >= 6 }
    var hasTuning: Bool { !tunedArtists.isEmpty || !tunedGenres.isEmpty }

    /// Artists this listener actually returns to, strongest first.
    /// Stars are not required — repeat plays are enough.
    func topPlayedArtists(limit: Int = 6) -> [String] {
        guard limit > 0 else { return [] }
        return artistNameWeight
            .sorted { $0.value > $1.value }
            .prefix(limit)
            .compactMap { artistNameDisplay[$0.key] }
    }

    mutating func observe(
        genre name: String?,
        artist artistID: String?,
        artistName: String? = nil,
        amount: Double,
        at: TimeInterval
    ) {
        decay(to: at)
        if amount >= 0 {
            if let name, !name.isEmpty { genre[name, default: 0] += amount }
            if let artistID, !artistID.isEmpty { artist[artistID, default: 0] += amount }
            addArtistName(artistName, amount: amount)
            mass += amount
        } else {
            let cut = -amount
            if let name, !name.isEmpty { genre[name] = max(0, (genre[name] ?? 0) - cut) }
            if let artistID, !artistID.isEmpty { artist[artistID] = max(0, (artist[artistID] ?? 0) - cut) }
            addArtistName(artistName, amount: amount)
        }
        prune()
    }

    /// An early skip. `undoPlay` takes back the play that was counted when the
    /// song started (live skips); history replays already net skips out of plays.
    mutating func observeSkip(
        genre name: String?,
        artist artistID: String?,
        artistName: String? = nil,
        undoPlay: Bool,
        at: TimeInterval
    ) {
        if undoPlay {
            observe(genre: name, artist: artistID, artistName: artistName, amount: -1, at: at)
            mass = max(0, mass - 1)
        } else {
            decay(to: at)
        }
        if let artistID, !artistID.isEmpty {
            artistAversion[artistID] = min(6, (artistAversion[artistID] ?? 0) + Self.skipArtistAmount)
        }
        if let name, !name.isEmpty {
            genreAversion[name] = min(4, (genreAversion[name] ?? 0) + Self.skipGenreAmount)
        }
        prune()
    }

    /// Multiplier for how often a song should come up, from skips and Tune
    /// Your Taste. 1 means no opinion; it never reaches zero, so nothing is
    /// banned outright — Out of Rotation is still the tool for that.
    func steer(genre name: String?, artist artistID: String?) -> Double {
        var factor = 1.0
        if let artistID, let skips = artistAversion[artistID], skips > 0 {
            factor *= max(0.3, 1 / (1 + 0.55 * skips))
        }
        if let name, let skips = genreAversion[name], skips > 0 {
            factor *= max(0.55, 1 / (1 + 0.3 * skips))
        }
        let artistTune = artistID.flatMap { tunedArtists[$0] } ?? 0
        let genreTune = name.flatMap { tunedGenres[$0] } ?? 0
        if artistTune < 0 || (genreTune < 0 && artistTune <= 0) {
            // Their own listening outranks what they said up front.
            let own = affinity(genre: name, artist: artistID)
            if artistTune < 0 {
                factor *= own > 0.35 ? 0.8 : 0.3
            } else {
                factor *= own > 0.35 ? 0.85 : 0.45
            }
        }
        return max(0.12, factor)
    }

    /// Picked "more" in Tune Your Taste (artist, or genre with no "less" on the artist).
    func isTunedUp(genre name: String?, artist artistID: String?) -> Bool {
        let artistTune = artistID.flatMap { tunedArtists[$0] } ?? 0
        if artistTune != 0 { return artistTune > 0 }
        return (name.flatMap { tunedGenres[$0] } ?? 0) > 0
    }

    private mutating func addArtistName(_ raw: String?, amount: Double) {
        guard let raw else { return }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let key = trimmed.lowercased()
        if amount >= 0 {
            artistNameWeight[key, default: 0] += amount
            if artistNameDisplay[key] == nil { artistNameDisplay[key] = trimmed }
        } else {
            artistNameWeight[key] = max(0, (artistNameWeight[key] ?? 0) + amount)
        }
    }

    /// 0 when we have never heard this corner of the library, 1 at the peak.
    func affinity(genre name: String?, artist artistID: String?) -> Double {
        let genreScore = name.flatMap { genre[$0] } ?? 0
        let artistScore = artistID.flatMap { artist[$0] } ?? 0
        let genrePeak = genre.values.max() ?? 0
        let artistPeak = artist.values.max() ?? 0
        let genreNorm = genrePeak > 0 ? max(0, genreScore) / genrePeak : 0
        let artistNorm = artistPeak > 0 ? max(0, artistScore) / artistPeak : 0
        if artistNorm == 0 && genreNorm == 0 { return 0 }
        if artistNorm == 0 { return genreNorm * 0.55 }
        if genreNorm == 0 { return artistNorm * 0.85 }
        return min(1, 0.62 * artistNorm + 0.38 * genreNorm)
    }

    /// Stars are an explicit vote on top of play counts.
    static func ratingAmount(_ rating: Int) -> Double {
        switch rating {
        case 5: return 2.5
        case 4: return 1.2
        case 3: return 0.25
        case 2: return -1
        case 1: return -1.8
        default: return 0
        }
    }

    /// Repeats count, with diminishing return so one song can't own the profile.
    static func playAmount(_ plays: Int) -> Double {
        guard plays > 0 else { return 0 }
        return log2(1 + Double(plays))
    }

    private mutating func decay(to now: TimeInterval) {
        guard updatedAt > 0, now > updatedAt else {
            updatedAt = max(updatedAt, now)
            return
        }
        let factor = exp(-log(2) * (now - updatedAt) / Self.halfLife)
        if factor < 0.999 {
            for key in genre.keys { genre[key]! *= factor }
            for key in artist.keys { artist[key]! *= factor }
            for key in artistNameWeight.keys { artistNameWeight[key]! *= factor }
            for key in artistAversion.keys { artistAversion[key]! *= factor }
            for key in genreAversion.keys { genreAversion[key]! *= factor }
            mass *= factor
        }
        updatedAt = now
    }

    private mutating func prune() {
        genre = genre.filter { $0.value > 0.05 }
        artist = artist.filter { $0.value > 0.05 }
        artistNameWeight = artistNameWeight.filter { $0.value > 0.05 }
        artistNameDisplay = artistNameDisplay.filter { artistNameWeight[$0.key] != nil }
        artistAversion = artistAversion.filter { $0.value > 0.05 }
        genreAversion = genreAversion.filter { $0.value > 0.05 }
        if genre.count > 48 {
            let keep = genre.sorted { $0.value > $1.value }.prefix(48)
            genre = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        if artist.count > 200 {
            let keep = artist.sorted { $0.value > $1.value }.prefix(200)
            artist = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        if artistAversion.count > 300 {
            let keep = artistAversion.sorted { $0.value > $1.value }.prefix(300)
            artistAversion = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
    }
}

/// Per-phone switches for how the taste profile learns.
enum TastePreferences {
    static let learnsFromSkipsKey = "drome.taste.learnsFromSkips"

    /// Early skips in shuffle / autoplay / mixes play that artist less. On by default.
    static var learnsFromSkips: Bool {
        get {
            guard UserDefaults.standard.object(forKey: learnsFromSkipsKey) != nil else { return true }
            return UserDefaults.standard.bool(forKey: learnsFromSkipsKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: learnsFromSkipsKey) }
    }

    /// The Home card inviting a new listener to tune, once dismissed or done.
    static func tunePromptDismissedKey(userKey: String) -> String {
        "drome.taste.tunePromptDismissed.\(userKey)"
    }
}
