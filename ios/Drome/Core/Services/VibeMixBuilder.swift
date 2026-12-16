import Foundation

/// Fetches candidates for a vibe mix the way Daily Mixes get theirs — from
/// artists this listener actually plays — and hands them to `VibeEngine`,
/// which keeps the energy and mood right. Used by the Vibe Tuner (and the
/// widget, CarPlay and Siri stations) and Made for you's time-of-day, season
/// and weather cards (`Recipe`).
///
/// 1. Seeds: artists from play history and stars whose songs fit the vibe.
/// 2. One genre lane (plus neighbors) so the mix stays in one room.
/// 3. Candidates: songs kept in this vibe before, the seeds' played songs,
///    their top songs, songs similar to them, and the lane's genre.
/// 4. Thin? Fold in the vibe's genre pool. No seeds? Genre pool only (the
///    old path), so a fresh account still gets a mix.
@MainActor
enum VibeMixBuilder {
    /// Below this share of `length`, the genre pool tops the mix up.
    private static let topUpShare = 0.75

    /// What a mix is held to: a station's taste, or a Made for you season /
    /// weather card's.
    struct Recipe {
        var taste: VibeEngine.Taste
        /// The station whose skips and kept songs steer the mix (none: it
        /// learns nothing and leans on nothing).
        var station: MoodVibe?
        /// Never fall back to loose genre matches (Focus).
        var strict = false
        /// Also pull in songs from anywhere in the library whose titles carry
        /// the taste's cue words — "November Rain" on a rainy day.
        var titleCueSongs = false

        static func station(_ vibe: MoodVibe) -> Recipe {
            Recipe(taste: VibeEngine.taste(for: vibe), station: vibe, strict: vibe == .focus)
        }
    }

    /// A mix for `vibe`, or [] when the library has nothing that fits.
    ///
    /// - Parameters:
    ///   - excluded: song ids to leave out (out of rotation, just played).
    ///   - relaxedExcluded: tried instead when `excluded` leaves fewer than
    ///     `minimum` songs (a small library).
    ///   - allows: extra filter (Made for you's left-out genres).
    static func build(
        _ vibe: MoodVibe,
        session: AppSession,
        length: Int = VibeEngine.mixLength,
        excluded: Set<String>,
        relaxedExcluded: Set<String>? = nil,
        minimum: Int = 8,
        allows: @escaping (Song) -> Bool = { _ in true }
    ) async -> [Song] {
        guard vibe != .lucky else {
            let usable = usableFilter(allows)
            let pool = await MoodPlayer.gatherPool(vibe: vibe, session: session).filter(usable)
            var picked = VibeEngine.pick(
                vibe: vibe, from: pool, excluded: excluded, count: length)
            if picked.count < minimum, let relaxedExcluded {
                picked = VibeEngine.pick(
                    vibe: vibe, from: pool, excluded: relaxedExcluded, count: length)
            }
            return picked
        }
        return await build(
            .station(vibe), session: session, length: length, excluded: excluded,
            relaxedExcluded: relaxedExcluded, minimum: minimum, allows: allows)
    }

    /// A mix held to `recipe`, or [] when the library has nothing that fits.
    static func build(
        _ recipe: Recipe,
        session: AppSession,
        length: Int = VibeEngine.mixLength,
        excluded: Set<String>,
        relaxedExcluded: Set<String>? = nil,
        minimum: Int = 8,
        allows: @escaping (Song) -> Bool = { _ in true }
    ) async -> [Song] {
        let memory = session.ratings.memory
        let usable = usableFilter(allows)
        let taste = recipe.taste
        let userKey = session.account.userKey
        let feedback = recipe.station.map {
            VibeFeedbackStore.feedback(for: $0, userKey: userKey)
        } ?? .empty
        let client = session.client

        // Round trip 1: stars and the server's genre list, while history loads.
        async let starredFetch = withDeadline(fallback: [Song]()) {
            (try? await client.starred().song) ?? []
        }
        async let genresFetch = withDeadline(fallback: [Genre]()) {
            (try? await client.genres()) ?? []
        }
        async let cuedFetch: [Song] = recipe.titleCueSongs
            ? titleCueSongs(taste, session: session)
            : []
        let history = await listening(station: recipe.station, session: session)
        let starred = await starredFetch.filter(usable)
        let cued = await cuedFetch.filter(usable)

        let plays = weightedPlays(history.rows, starred: starred, usable: usable)

        // Scoring is pure and runs a few thousand genre lookups: keep it off
        // the main thread so the "Mixing…" spinner stays smooth.
        let seeds = await Task.detached(priority: .userInitiated) {
            VibeEngine.seedArtists(spec: taste, plays: plays, memory: memory, feedback: feedback)
        }.value
        guard let lanes = VibeEngine.chooseLanes(seeds, prefer: taste.prefer) else {
            // Nothing to seed from yet: the taste's genres across the library.
            let pool = await MoodPlayer.gatherPool(taste: taste, session: session).filter(usable)
            return poolPick(recipe, pool: pool + cued, memory: memory, feedback: feedback,
                            length: length, excluded: excluded, relaxed: relaxedExcluded,
                            minimum: minimum)
        }

        var candidates: [VibeEngine.Candidate] = []
        let skippedHere = feedback.skippedSongIDs()
        for song in history.kept where usable(song) && !skippedHere.contains(song.id) {
            candidates.append(VibeEngine.Candidate(song: song, source: .keptInVibe))
        }
        for seed in lanes.members {
            for song in seed.songs where usable(song) {
                candidates.append(VibeEngine.Candidate(song: song, source: .seedHistory))
            }
        }
        for song in cued {
            candidates.append(VibeEngine.Candidate(song: song, source: .lane))
        }

        // Round trip 2: the seeds' top and similar songs, and the lane's genre.
        let tags = laneTags(lanes, genres: await genresFetch)
        let fetched = await withTaskGroup(of: [VibeEngine.Candidate].self) { group in
            for seed in lanes.expand {
                let name = seed.name
                group.addTask {
                    await withDeadline(fallback: []) {
                        ((try? await client.topSongs(artistName: name, count: 20)) ?? [])
                            .map { VibeEngine.Candidate(song: $0, source: .seedTop) }
                    }
                }
                if let id = seed.id {
                    group.addTask {
                        await withDeadline(fallback: []) {
                            ((try? await client.similarSongs(artistId: id, count: 25)) ?? [])
                                .map { VibeEngine.Candidate(song: $0, source: .similar) }
                        }
                    }
                }
            }
            for tag in tags {
                group.addTask {
                    await withDeadline(fallback: []) {
                        ((try? await client.randomSongs(size: 60, genre: tag)) ?? [])
                            .map { VibeEngine.Candidate(song: $0, source: .lane) }
                    }
                }
            }
            var all: [VibeEngine.Candidate] = []
            for await batch in group { all += batch }
            return all
        }
        candidates += fetched.filter { usable($0.song) }

        func choose(_ excluded: Set<String>) async -> [Song] {
            let snapshot = candidates
            return await Task.detached(priority: .userInitiated) {
                VibeEngine.pickConnected(
                    spec: taste, candidates: snapshot, lanes: lanes, excluded: excluded,
                    memory: memory, feedback: feedback, count: length)
            }.value
        }

        var picked = await choose(excluded)
        if Double(picked.count) < Double(length) * topUpShare {
            let pool = await MoodPlayer.gatherPool(taste: taste, session: session).filter(usable)
            candidates += pool.map { VibeEngine.Candidate(song: $0, source: .genrePool) }
            picked = await choose(excluded)
            if picked.count < minimum, let relaxedExcluded {
                picked = await choose(relaxedExcluded)
            }
            if picked.count < minimum {
                // Last resort: the old genre-pool mix, so nothing gets worse.
                let fallback = poolPick(recipe, pool: pool + cued, memory: memory,
                                        feedback: feedback, length: length, excluded: excluded,
                                        relaxed: relaxedExcluded, minimum: minimum)
                if fallback.count > picked.count { picked = fallback }
            }
        }
        return picked
    }

    /// Each station's seed artists, strongest first (the Vibe Tuner pictures
    /// one of them). One history read and one stars fetch for all of them.
    static func leadSeeds(
        for vibes: [MoodVibe],
        session: AppSession
    ) async -> [MoodVibe: [VibeEngine.SeedArtist]] {
        let usable = usableFilter { _ in true }
        let client = session.client
        let userKey = session.account.userKey
        let memory = session.ratings.memory
        let db = session.database
        async let starredFetch = withDeadline(fallback: [Song]()) {
            (try? await client.starred().song) ?? []
        }
        let rows = await Task.detached(priority: .utility) {
            (try? db.playHistoryTaste(userKey: userKey, limit: 400)) ?? []
        }.value
        let plays = weightedPlays(rows, starred: await starredFetch, usable: usable)
        var feedback: [MoodVibe: VibeFeedback] = [:]
        for vibe in vibes {
            feedback[vibe] = VibeFeedbackStore.feedback(for: vibe, userKey: userKey)
        }
        let steering = feedback
        return await Task.detached(priority: .utility) {
            var seeds: [MoodVibe: [VibeEngine.SeedArtist]] = [:]
            for vibe in vibes {
                seeds[vibe] = VibeEngine.seedArtists(
                    vibe: vibe, plays: plays, memory: memory,
                    feedback: steering[vibe] ?? .empty)
            }
            return seeds
        }.value
    }

    /// The library's artists in `vibe`'s genres, strongest first: for a
    /// station the history has nobody to picture for (a new account, a vibe
    /// they never play, artists without a photo).
    static func librarySeeds(for vibe: MoodVibe, session: AppSession) async -> [VibeEngine.SeedArtist] {
        let usable = usableFilter { _ in true }
        let memory = session.ratings.memory
        let feedback = VibeFeedbackStore.feedback(for: vibe, userKey: session.account.userKey)
        let plays = await libraryPlays(VibeEngine.taste(for: vibe), session: session)
            .filter { usable($0.song) }
        guard !plays.isEmpty else { return [] }
        return await Task.detached(priority: .utility) {
            VibeEngine.seedArtists(vibe: vibe, plays: plays, memory: memory, feedback: feedback)
        }.value
    }

    /// Library songs in `taste`'s genres, read off the phone's library index
    /// (none until it's built), as light plays.
    private static func libraryPlays(
        _ taste: VibeEngine.Taste,
        session: AppSession,
        limit: Int = 600
    ) async -> [VibeEngine.Play] {
        let prefer = taste.prefer
        guard !prefer.isEmpty else { return [] }
        let library = session.library
        let serverKey = session.account.serverKey
        return await Task.detached(priority: .utility) {
            var matched = 0
            let songs = (try? library.songs(serverKey: serverKey) { _, _, genre in
                guard matched < limit, !genre.isEmpty,
                      let normalized = GenreNormalizer.shared.normalize(genre),
                      prefer.contains(normalized) else { return false }
                matched += 1
                return true
            }) ?? []
            return songs.map { VibeEngine.Play(song: $0, weight: 0.25) }
        }.value
    }

    // MARK: - Private

    /// Play history and stars, weighted for picking seed artists: recent,
    /// chosen, replayed, rated and starred songs count for more.
    private static func weightedPlays(
        _ rows: [PlayHistoryTasteRow],
        starred: [Song],
        usable: (Song) -> Bool
    ) -> [VibeEngine.Play] {
        var plays: [VibeEngine.Play] = []
        let span = Double(max(rows.count, 200))
        for (i, row) in rows.enumerated() where usable(row.song) {
            var weight = max(0.35, 1 - Double(i) / span)
            // Heard only inside mixes: weaker than something they put on.
            if row.chosen == 0 { weight *= 0.6 }
            weight += min(1, 0.25 * Double(max(0, row.plays - 1)))
            if (row.song.userRating ?? 0) >= 4 { weight += 1.5 }
            if row.song.starred != nil { weight += 1 }
            plays.append(VibeEngine.Play(song: row.song, weight: weight))
        }
        for song in starred where usable(song) {
            plays.append(VibeEngine.Play(song: song, weight: 2))
        }
        return plays
    }

    /// Previews, meditations / audiobooks, whatever the caller leaves out,
    /// and Christmas songs out of season never make a mix.
    private static func usableFilter(_ allows: @escaping (Song) -> Bool) -> (Song) -> Bool {
        let listen = NonMusicCatalog.shared
        let christmasInSeason = MixMoments.christmasInSeason(
            on: Date(), place: .current(latitude: WeatherNow.lastLatitude))
        return {
            !$0.isPreview && !listen.contains($0) && allows($0)
                && !MixMoments.sitsOut($0, christmasInSeason: christmasInSeason)
        }
    }

    /// Songs from anywhere in the library whose titles carry the taste's cue
    /// words, read off the phone's library index (none until it's built).
    /// Titles only: an artist called Snow Patrol isn't a snow day.
    private static func titleCueSongs(
        _ taste: VibeEngine.Taste,
        session: AppSession,
        limit: Int = 400
    ) async -> [Song] {
        let cues = taste.titleBoost
        guard !cues.isEmpty else { return [] }
        let library = session.library
        let serverKey = session.account.serverKey
        return await Task.detached(priority: .userInitiated) {
            let found = (try? library.songs(serverKey: serverKey) { title, _, _ in
                VibeEngine.Haystack(text: title).hasAny(cues)
            }) ?? []
            return found.count > limit ? Array(found.shuffled().prefix(limit)) : found
        }.value
    }

    private struct Listening: Sendable {
        var rows: [PlayHistoryTasteRow]
        /// Started in this vibe since skips have been tracked.
        var kept: [Song]
    }

    private static func listening(station: MoodVibe?, session: AppSession) async -> Listening {
        let userKey = session.account.userKey
        let labels = station.map(VibeFeedbackStore.mixLabels(for:)) ?? []
        let learns = TastePreferences.learnsFromSkips
        // Without skip tracking a started song isn't a kept one; count from
        // whenever it's back on.
        if station != nil, !learns { VibeFeedbackStore.restartTracking(userKey: userKey) }
        let since = VibeFeedbackStore.trackingSince(userKey: userKey)
        let db = session.database
        return await Task.detached(priority: .userInitiated) {
            let rows = (try? db.playHistoryTaste(userKey: userKey, limit: 400)) ?? []
            let kept = learns && !labels.isEmpty
                ? ((try? db.mixPlayHistorySongs(userKey: userKey, labels: labels, since: since)) ?? [])
                : []
            return Listening(rows: rows, kept: kept)
        }.value
    }

    /// The library's raw genre strings for the primary lane (Navidrome matches
    /// genre pulls on the exact tag), most songs first.
    private static func laneTags(_ lanes: VibeEngine.Lanes, genres: [Genre]) -> [String] {
        guard !lanes.primary.isEmpty else { return [] }
        let group = GenreNormalizer.shared.groupedGenres(genres)
            .first { $0.displayName == lanes.primary }
        var tags = Array((group?.rawTags ?? []).prefix(3))
        if tags.isEmpty { tags = [lanes.primary] }
        // One tag (a tidy library): two random pages instead of one.
        if tags.count == 1 { tags.append(tags[0]) }
        return tags
    }

    private static func poolPick(
        _ recipe: Recipe,
        pool: [Song],
        memory: ListenerMemory,
        feedback: VibeFeedback,
        length: Int,
        excluded: Set<String>,
        relaxed: Set<String>?,
        minimum: Int
    ) -> [Song] {
        var picked = VibeEngine.pick(
            spec: recipe.taste, strict: recipe.strict, from: pool, excluded: excluded,
            memory: memory, feedback: feedback, count: length)
        if picked.count < minimum, let relaxed {
            picked = VibeEngine.pick(
                spec: recipe.taste, strict: recipe.strict, from: pool, excluded: relaxed,
                memory: memory, feedback: feedback, count: length)
        }
        return picked
    }
}

/// `work`'s result, or `fallback` if it takes longer than `seconds` — one slow
/// endpoint (Last.fm lookups behind similar / top songs) shouldn't hold up
/// the mix.
private func withDeadline<T: Sendable>(
    _ seconds: Double = 4,
    fallback: T,
    _ work: @escaping @Sendable () async -> T
) async -> T {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { await work() }
        group.addTask {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first ?? fallback
    }
}
