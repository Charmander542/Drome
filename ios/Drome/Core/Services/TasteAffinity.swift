import Foundation

/// Per-listener taste signals for shared Navidrome libraries.
///
/// Unrated / high-play-count tracks on a multi-user server are often someone
/// else's favorites. Once this user has rated enough songs, we treat unrated
/// catalog as weak unless genre/artist matches their recent seeds or top ratings.
struct TasteAffinity: Sendable {
    /// Normalized genre keys this listener gravitates toward.
    let preferredGenres: Set<String>
    /// Artist IDs from seeds / high-rated context.
    let preferredArtistIDs: Set<String>
    /// How many songs this user has rated (any stars).
    let ratedCount: Int
    /// Count of 4–5★ ratings — stronger taste signal.
    let lovedCount: Int

    /// Listening memory with a half-life, so old phases fade and recent ones lead.
    let memory: ListenerMemory

    /// Enough signal to stop treating the whole catalog as “neutral 3★”.
    var isEstablished: Bool {
        lovedCount >= 5 || ratedCount >= 12 || memory.hasSignal || memory.hasTuning
    }

    static let empty = TasteAffinity(
        preferredGenres: [], preferredArtistIDs: [], ratedCount: 0, lovedCount: 0,
        memory: .empty)

    static func build(
        ratings: [String: Int],
        seeds: [Song],
        knownSongs: [Song] = [],
        memory: ListenerMemory = .empty
    ) -> TasteAffinity {
        var genres = Set<String>()
        var artists = Set<String>()

        for song in seeds {
            if let g = normalizeGenre(song.genre) { genres.insert(g) }
            if let id = song.artistId, !id.isEmpty { artists.insert(id) }
        }

        // Pull genres/artists from rated songs when we have metadata on hand.
        // Seeds often reappear in similar/random batches — never trap on dup IDs.
        let byID = Dictionary(
            (seeds + knownSongs).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first })
        for (id, rating) in ratings where rating >= 4 {
            guard let song = byID[id] else { continue }
            if let g = normalizeGenre(song.genre) { genres.insert(g) }
            if let artistID = song.artistId, !artistID.isEmpty { artists.insert(artistID) }
        }

        let genrePeak = memory.genre.values.max() ?? 0
        if genrePeak > 0 {
            for (name, weight) in memory.genre where weight >= genrePeak * 0.35 {
                genres.insert(name)
            }
        }
        let artistPeak = memory.artist.values.max() ?? 0
        if artistPeak > 0 {
            for (id, weight) in memory.artist where weight >= artistPeak * 0.35 {
                artists.insert(id)
            }
        }

        // Tune Your Taste "more" picks count as taste from day one and don't fade.
        for (id, value) in memory.tunedArtists where value > 0 { artists.insert(id) }
        for (name, value) in memory.tunedGenres where value > 0 { genres.insert(name) }
        // An artist they turned down never counts as a match through a seed.
        for (id, value) in memory.tunedArtists where value < 0 { artists.remove(id) }

        let ratedCount = ratings.values.filter { $0 > 0 }.count
        let lovedCount = ratings.values.filter { $0 >= 4 }.count
        return TasteAffinity(
            preferredGenres: genres,
            preferredArtistIDs: artists,
            ratedCount: ratedCount,
            lovedCount: lovedCount,
            memory: memory)
    }

    func matches(_ song: Song) -> Bool {
        if let id = song.artistId, preferredArtistIDs.contains(id) { return true }
        if let g = Self.normalizeGenre(song.genre), preferredGenres.contains(g) { return true }
        return false
    }

    /// Effective star weight for shuffle / autoplay. Unrated off-taste songs
    /// collapse toward ~1★ so household additions don't dominate.
    ///
    /// Skips and Tune Your Taste scale this down (never to zero); a star
    /// rating the listener gave the song always wins over both.
    func effectiveRating(for song: Song, raw: Int) -> Double {
        if raw > 0 { return Double(raw) }
        let genre = Self.normalizeGenre(song.genre)
        let steer = memory.steer(genre: genre, artist: song.artistId)
        guard isEstablished else { return 3 * steer }
        let affinity = memory.affinity(genre: genre, artist: song.artistId)
        if affinity > 0.12 { return (1.15 + affinity * 2.7) * steer }
        if matches(song) { return 2.2 * steer }
        return 1.15 * steer
    }

    /// Play-count multiplier. Shared-server counters mix every listener — only
    /// trust them when taste is cold or the track already matches this user.
    func playCountFactor(for song: Song, rawRating: Int) -> Double {
        let plays = Double(song.playCount ?? 0)
        let base = log2(2.0 + plays)
        guard isEstablished else { return base }
        if rawRating > 0 { return base }
        // Skipped / turned-down corners don't ride the household's play counts.
        let steer = memory.steer(genre: Self.normalizeGenre(song.genre), artist: song.artistId)
        if matches(song), steer >= 0.9 { return base }
        return 1.0 + (base - 1.0) * 0.12
    }

    static func normalizeGenre(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Curated name ("Jazz") so radio neighbors and Navidrome genre pulls agree.
        return GenreNormalizer.shared.normalize(trimmed) ?? trimmed
    }
}
