import Foundation

/// On-device Made for you shelf — time-of-day mix, a season (or holiday) mix,
/// a weather mix when that's turned on, numbered Daily Mix packs, and (with
/// wishlist companion) New Picks from the discover inbox.
/// Vibes stay on the Vibe Tuner dial; genre cards are not part of this rail.
@MainActor
enum MadeForYouStore {
    private static let maxDailyMixes = 5
    private static let minSongs = 8
    private static let minNewPicks = 4
    private static let staleAfter: TimeInterval = 8 * 3600

    private static let mixPalettes: [[String]] = [
        ["#1DB954", "#191414"],
        ["#509BF5", "#283EA2"],
        ["#E91429", "#410000"],
        ["#AF2896", "#2D0735"],
        ["#E8115B", "#450014"],
        ["#F59B23", "#3D2200"],
    ]

    // MARK: - Daypart

    enum Daypart: String, CaseIterable {
        case morning, afternoon, evening, night

        static var current: Daypart {
            switch Calendar.current.component(.hour, from: Date()) {
            case 5..<12: return .morning
            case 12..<17: return .afternoon
            case 17..<22: return .evening
            default: return .night
            }
        }

        var title: String {
            switch self {
            case .morning: return "Morning Mix"
            case .afternoon: return "Afternoon Mix"
            case .evening: return "Evening Mix"
            case .night: return "Late Night Mix"
            }
        }

        var subtitle: String {
            switch self {
            case .morning: return "Ease into the day"
            case .afternoon: return "Keep the afternoon moving"
            case .evening: return "Settle in for the evening"
            case .night: return "Quiet hours"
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

        var colors: [String] {
            switch self {
            case .morning: return ["#F4A261", "#9B2226"]
            case .afternoon: return ["#E76F51", "#6D2E4B"]
            // Warm dusk into slate — sits with morning/afternoon, not neon purple.
            case .evening: return ["#E07A5F", "#243B55"]
            case .night: return ["#1D3557", "#0B132B"]
            }
        }
    }

    // MARK: - Public

    static func cached(userKey: String) -> [DailyMix] {
        guard let data = UserDefaults.standard.data(forKey: contentsKey(userKey)),
              let mixes = try? JSONDecoder().decode([DailyMix].self, from: data)
        else { return [] }
        return mixes
    }

    static func generatedAt(userKey: String) -> Date? {
        UserDefaults.standard.object(forKey: dateKey(userKey)) as? Date
    }

    /// Persist a freshly re-signed Deezer preview URL into the cached shelf
    /// without resetting the Daily Mix pack clock.
    static func patchPreviewURL(songId: String, preview: String?, userKey: String) {
        guard let preview, !preview.isEmpty else { return }
        var mixes = cached(userKey: userKey)
        var changed = false
        for i in mixes.indices {
            guard let j = mixes[i].songs.firstIndex(where: { $0.id == songId }) else { continue }
            var song = mixes[i].songs[j]
            guard song.preview != preview else { continue }
            song.preview = preview
            mixes[i].songs[j] = song
            changed = true
        }
        guard changed else { return }
        let bucket = UserDefaults.standard.string(forKey: bucketKey(userKey))
            ?? Daypart.current.rawValue
        save(mixes, userKey: userKey, bucket: bucket, touchGeneratedAt: false)
        HomeRailCache.storeMixes(mixes, date: bucket, userKey: userKey)
    }

    /// In-flight rebuild — Home / CarPlay / Settings must not race regenerates.
    private static var rebuildTask: Task<[DailyMix], Never>?

    /// Cheap no-op when the shelf is still fresh. Daypart card can swap in place
    /// without reshuffling Daily Mix packs; New Picks never forces a full rebuild.
    static func refreshIfNeeded(session: AppSession) async -> [DailyMix] {
        let userKey = session.account.userKey
        let raw = cached(userKey: userKey)
        var mixes = usable(raw)

        // Legacy shelf shapes → one rebuild, then stick.
        if raw.contains(where: {
            $0.id.hasPrefix("mfy.vibe.")
                || $0.id.hasPrefix("mfy.genre.")
                || $0.id == "mfy.nonstop"
                || $0.id == "mfy.discovery"
        }) {
            return await regenerate(session: session)
        }

        // A shelf built before meditations / books were kept out of music
        // (or before a pack was found) gets rebuilt from music only.
        let listen = NonMusicCatalog.shared
        let hasListen = mixes.contains { $0.songs.contains(where: listen.contains) }

        if mixes.isEmpty || hasListen || needsFullRebuild(userKey: userKey) {
            return await regenerate(session: session)
        }

        var changed = false

        // Time-of-day changed: refresh only that card; keep Daily Mix packs.
        if MadeForYouPreferences.daypartEnabled {
            let daypart = Daypart.current
            let daypartID = "mfy.daypart.\(daypart.rawValue)"
            if !mixes.contains(where: { $0.id == daypartID }) {
                let next = await replaceDaypartCard(in: mixes, session: session, daypart: daypart)
                if next.map(\.id) != mixes.map(\.id)
                    || next.first(where: { $0.id.hasPrefix("mfy.daypart.") })?.contentSignature
                    != mixes.first(where: { $0.id.hasPrefix("mfy.daypart.") })?.contentSignature {
                    mixes = next
                    changed = true
                }
            }
        } else if mixes.contains(where: { $0.id.hasPrefix("mfy.daypart.") }) {
            mixes = mixes.filter { !$0.id.hasPrefix("mfy.daypart.") }
            changed = true
        }

        // Season / holiday card: swap in place when the calendar moves on
        // (Christmas starts, Halloween ends). A season card standing in for a
        // holiday the library couldn't fill stays until the next full rebuild.
        if MadeForYouPreferences.seasonalEnabled {
            let cards = MixMoments.seasonCards(on: Date(), place: currentPlace)
            let shown = mixes.first { MixMoment.shelf(of: $0.id) == .season }
            if !cards.contains(where: { $0.id == shown?.id }),
               shouldTryMoment(.season, cards, userKey: userKey) {
                let next = await replaceMomentCard(.season, with: cards, in: mixes, session: session)
                if next.map(\.id) != mixes.map(\.id) {
                    mixes = next
                    changed = true
                }
            }
        } else if mixes.contains(where: { MixMoment.shelf(of: $0.id) == .season }) {
            mixes.removeAll { MixMoment.shelf(of: $0.id) == .season }
            changed = true
        }

        // Weather card: swap in place when the weather turns (read at most
        // hourly). No reading (offline, location off): leave the shelf be.
        if MadeForYouPreferences.weatherEnabled {
            if let moment = await WeatherNow.currentMoment() {
                let shown = mixes.first { MixMoment.shelf(of: $0.id) == .weather }
                if shown?.id != moment.id, shouldTryMoment(.weather, [moment], userKey: userKey) {
                    let next = await replaceMomentCard(.weather, with: [moment], in: mixes, session: session)
                    if next.map(\.id) != mixes.map(\.id) {
                        mixes = next
                        changed = true
                    }
                }
            }
        } else if mixes.contains(where: { MixMoment.shelf(of: $0.id) == .weather }) {
            mixes.removeAll { MixMoment.shelf(of: $0.id) == .weather }
            changed = true
        }

        // Companion New Picks: try once per day when missing; never drop packs.
        if session.wishlist != nil,
           !mixes.contains(where: { $0.id == "mfy.newpicks" }),
           shouldRetryNewPicks(userKey: userKey) {
            let next = await appendNewPicksIfPossible(to: mixes, session: session)
            if next.contains(where: { $0.id == "mfy.newpicks" }) {
                mixes = next
                changed = true
                clearNewPicksRetry(userKey: userKey)
            } else {
                markNewPicksRetry(userKey: userKey)
            }
        }

        // A shelf saved in an older order is put in today's order too.
        let ordered = shelfOrder(mixes)
        if ordered.map(\.id) != mixes.map(\.id) {
            mixes = ordered
            changed = true
        }
        if changed {
            // Don't reset the 8h pack clock — only a card patch changed.
            save(mixes, userKey: userKey, bucket: Daypart.current.rawValue, touchGeneratedAt: false)
            HomeRailCache.storeMixes(mixes, date: Daypart.current.rawValue, userKey: userKey)
        }
        return mixes
    }

    /// Settings changed what the shelf holds (weather turned on, packs off,
    /// taste tuned): rebuild, then hand Home the new shelf to show as it is.
    @discardableResult
    static func rebuildForSettings(session: AppSession) async -> [DailyMix] {
        let built = await regenerate(session: session)
        NotificationCenter.default.post(
            name: .dromeMadeForYouRebuilt,
            object: nil,
            userInfo: ["userKey": session.account.userKey, "mixes": built])
        return built
    }

    static func regenerate(session: AppSession) async -> [DailyMix] {
        if let existing = rebuildTask {
            return await existing.value
        }
        let task = Task<[DailyMix], Never> { @MainActor in
            await rebuildShelf(session: session)
        }
        rebuildTask = task
        let result = await task.value
        if rebuildTask != nil { rebuildTask = nil }
        return result
    }

    private static func rebuildShelf(session: AppSession) async -> [DailyMix] {
        guard MadeForYouPreferences.anyShelfEnabled else {
            clear(userKey: session.account.userKey)
            return []
        }

        let userKey = session.account.userKey
        let previous = usable(cached(userKey: userKey))
        let length = MadeForYouPreferences.length
        let daypart = Daypart.current
        let daySeed = shelfSeed(userKey: userKey)
        let served = servedIDs(userKey: userKey)
        var used = Set<String>()
        /// Cover art ids already claimed by earlier Made for you cards on this shelf.
        var usedCovers = Set<String>()
        var built: [DailyMix] = []

        func append(id: String, index: Int, title: String, subtitle: String,
                    colors: [String], songs: [Song], minimum: Int = minSongs,
                    coverTitle: String? = nil) -> Bool {
            guard songs.count >= minimum, built.count < maxCards else { return false }
            let covers = coverIDs(from: songs, excluding: usedCovers)
            usedCovers.formUnion(covers)
            built.append(DailyMix(
                id: id,
                index: index,
                title: title,
                subtitle: subtitle,
                colors: colors,
                coverArtIds: covers,
                songs: songs,
                coverTitle: coverTitle))
            used.formUnion(songs.map(\.id))
            return true
        }

        if MadeForYouPreferences.daypartEnabled {
            let songs = await buildVibe(
                daypart.vibe,
                session: session,
                length: length,
                used: used,
                served: served)
            _ = append(
                id: "mfy.daypart.\(daypart.rawValue)",
                index: 0,
                title: daypart.title,
                subtitle: daypart.subtitle,
                colors: daypart.colors,
                songs: songs)
        }

        // Today's holiday when the library can fill it, else the season.
        if MadeForYouPreferences.seasonalEnabled {
            for moment in MixMoments.seasonCards(on: Date(), place: currentPlace) {
                let songs = await buildMoment(
                    moment, session: session, length: length, used: used, served: served)
                if append(id: moment.id, index: 0, title: moment.title, subtitle: moment.subtitle,
                          colors: moment.colors, songs: songs, coverTitle: moment.coverTitle) {
                    break
                }
            }
        }

        if MadeForYouPreferences.weatherEnabled, let moment = await WeatherNow.currentMoment() {
            let songs = await buildMoment(
                moment, session: session, length: length, used: used, served: served)
            _ = append(id: moment.id, index: 0, title: moment.title, subtitle: moment.subtitle,
                       colors: moment.colors, songs: songs, coverTitle: moment.coverTitle)
        }

        if MadeForYouPreferences.dailyMixesEnabled {
            let clusters = await listeningClusters(session: session, seed: daySeed)
            var packIndex = 0
            var takenDailyTitles = Set<String>()
            for (clusterIndex, cluster) in clusters.enumerated() {
                guard packIndex < maxDailyMixes else { break }
                let songs = await fillCluster(
                    cluster,
                    session: session,
                    length: length,
                    used: used,
                    served: served,
                    seed: daySeed &+ UInt64(clusterIndex) &+ 17)
                let next = packIndex + 1
                let name = dailyMixName(
                    songs: songs, genreHint: cluster.genre, leads: cluster.artistNames,
                    index: next, taken: &takenDailyTitles)
                if append(
                    id: "daily-\(next)",
                    index: next,
                    title: name.title,
                    subtitle: cluster.subtitle,
                    colors: mixPalettes[(next - 1) % mixPalettes.count],
                    songs: songs,
                    coverTitle: name.coverTitle)
                {
                    packIndex = next
                }
            }

            // Prefer a stable pack count: fill gaps from the previous shelf.
            if packIndex < maxDailyMixes {
                var keptSongSets = Set(
                    built.filter { $0.id.hasPrefix("daily-") }.map { Set($0.songs.map(\.id)) }
                )
                let previousPacks = previous
                    .filter { $0.id.hasPrefix("daily-") && $0.songs.count >= minSongs }
                    .sorted { $0.index < $1.index }
                for old in previousPacks {
                    guard packIndex < maxDailyMixes else { break }
                    // Keep existing slot ids; only append packs we don't already have.
                    guard !built.contains(where: { $0.id == old.id }) else { continue }
                    let songSet = Set(old.songs.map(\.id))
                    guard keptSongSets.insert(songSet).inserted else { continue }
                    packIndex += 1
                    let id = "daily-\(packIndex)"
                    // Re-derive the name from the songs: shelves cached before
                    // naming still say "Daily Mix N", and slots may renumber.
                    let name = dailyMixName(
                        songs: old.songs, genreHint: nil, leads: [],
                        index: packIndex, taken: &takenDailyTitles)
                    if old.id == id, old.index == packIndex {
                        var kept = old
                        kept.title = name.title
                        kept.coverTitle = name.coverTitle
                        built.append(kept)
                    } else {
                        built.append(DailyMix(
                            id: id,
                            index: packIndex,
                            title: name.title,
                            subtitle: old.subtitle,
                            colors: mixPalettes[(packIndex - 1) % mixPalettes.count],
                            coverArtIds: old.coverArtIds,
                            songs: old.songs,
                            coverTitle: name.coverTitle))
                    }
                    used.formUnion(old.songs.map(\.id))
                }
            }
        }

        // Wishlist companion: New Picks (optional — failure must not wipe packs).
        if session.wishlist != nil {
            let songs = await buildNewPicks(session: session, length: min(length, 30))
            if songs.count >= minNewPicks {
                let packCount = built.filter { $0.id.hasPrefix("daily-") }.count
                _ = append(
                    id: "mfy.newpicks",
                    index: packCount + 1,
                    title: "New Picks",
                    subtitle: "Fresh for you — preview, then add if you want it",
                    colors: ["#2A9D8F", "#1D3557"],
                    songs: songs,
                    minimum: minNewPicks)
            } else if let old = previous.first(where: { $0.id == "mfy.newpicks" }) {
                built.append(old)
            }
        }

        if built.isEmpty {
            if !previous.isEmpty { return previous }
            return []
        }

        built = shelfOrder(built)
        save(built, userKey: userKey, bucket: daypart.rawValue)
        recordServed(built.flatMap { $0.songs.map(\.id) }, userKey: userKey)
        HomeRailCache.storeMixes(built, date: daypart.rawValue, userKey: userKey)
        return built
    }

    private static func usable(_ mixes: [DailyMix]) -> [DailyMix] {
        mixes.filter { isShelfCard($0.id) }
    }

    /// Cards that belong on today's shelf (Home filters cached shelves with this).
    static func isShelfCard(_ id: String) -> Bool {
        id.hasPrefix("daily-")
            || id.hasPrefix("mfy.daypart.")
            || id == "mfy.newpicks"
            || MixMoment.shelf(of: id) != nil
    }

    /// Time of day, weather, the first two Daily Mixes, the season (or
    /// holiday) card, the other Daily Mixes, then New Picks: the listener's
    /// own mixes come before the calendar's.
    static func shelfOrder(_ mixes: [DailyMix]) -> [DailyMix] {
        func daily(_ index: Int) -> Int { 10 + 2 * index }
        func rank(_ mix: DailyMix) -> Int {
            if mix.id.hasPrefix("mfy.daypart.") { return 0 }
            switch MixMoment.shelf(of: mix.id) {
            case .weather: return 1
            case .season: return daily(2) + 1
            case nil: break
            }
            if mix.id.hasPrefix("daily-") { return daily(mix.index) }
            if mix.id == "mfy.newpicks" { return 10_000 }
            return 5_000
        }
        return mixes.enumerated()
            .sorted { a, b in
                let (ra, rb) = (rank(a.element), rank(b.element))
                return ra != rb ? ra < rb : a.offset < b.offset
            }
            .map(\.element)
    }

    private static func replaceDaypartCard(
        in mixes: [DailyMix],
        session: AppSession,
        daypart: Daypart
    ) async -> [DailyMix] {
        // Keep the other cards' song IDs reserved so packs don't lose their covers.
        var reserved = Set<String>()
        for mix in mixes where !mix.id.hasPrefix("mfy.daypart.") {
            reserved.formUnion(mix.songs.map(\.id))
        }
        let songs = await buildVibe(
            daypart.vibe,
            session: session,
            length: MadeForYouPreferences.length,
            used: reserved,
            served: [])
        guard songs.count >= minSongs else { return mixes }
        let takenCovers = Set(
            mixes
                .filter { !$0.id.hasPrefix("mfy.daypart.") }
                .flatMap(\.coverArtIds)
        )
        let card = DailyMix(
            id: "mfy.daypart.\(daypart.rawValue)",
            index: 0,
            title: daypart.title,
            subtitle: daypart.subtitle,
            colors: daypart.colors,
            coverArtIds: coverIDs(from: songs, excluding: takenCovers),
            songs: songs)
        var next = mixes.filter { !$0.id.hasPrefix("mfy.daypart.") }
        next.insert(card, at: 0)
        return next
    }

    /// Swap the season or weather card for the first of `candidates` that
    /// fills a card; the other cards keep their songs. Nothing fits: the old
    /// card still goes (it's out of date).
    private static func replaceMomentCard(
        _ shelf: MixMoment.Shelf,
        with candidates: [MixMoment],
        in mixes: [DailyMix],
        session: AppSession
    ) async -> [DailyMix] {
        let others = mixes.filter { MixMoment.shelf(of: $0.id) != shelf }
        let reserved = Set(others.flatMap { $0.songs.map(\.id) })
        let takenCovers = Set(others.flatMap(\.coverArtIds))
        for moment in candidates {
            let songs = await buildMoment(
                moment, session: session, length: MadeForYouPreferences.length,
                used: reserved, served: [])
            guard songs.count >= minSongs else { continue }
            let card = DailyMix(
                id: moment.id,
                index: 0,
                title: moment.title,
                subtitle: moment.subtitle,
                colors: moment.colors,
                coverArtIds: coverIDs(from: songs, excluding: takenCovers),
                songs: songs,
                coverTitle: moment.coverTitle)
            return shelfOrder(others + [card])
        }
        return others
    }

    /// One try per half hour at the same season / weather cards when they
    /// won't fill (a small library), not one per Home visit.
    private static func shouldTryMoment(
        _ shelf: MixMoment.Shelf,
        _ candidates: [MixMoment],
        userKey: String
    ) -> Bool {
        let key = "drome.mfy.momentTry.\(shelf.rawValue).\(userKey)"
        let ids = candidates.map(\.id).joined(separator: ",")
        let now = Date().timeIntervalSince1970
        if let last = UserDefaults.standard.string(forKey: key) {
            let parts = last.split(separator: "|", maxSplits: 1).map(String.init)
            if parts.count == 2, parts[0] == ids, let at = Double(parts[1]), now - at < 30 * 60 {
                return false
            }
        }
        UserDefaults.standard.set("\(ids)|\(now)", forKey: key)
        return true
    }

    /// Where the listener is for the calendar: the last weather reading's
    /// hemisphere when weather mixes are on, else the time zone.
    private static var currentPlace: MixMoments.Place {
        .current(latitude: WeatherNow.lastLatitude)
    }

    private static func appendNewPicksIfPossible(
        to mixes: [DailyMix],
        session: AppSession
    ) async -> [DailyMix] {
        let songs = await buildNewPicks(session: session, length: min(MadeForYouPreferences.length, 30))
        guard songs.count >= minNewPicks else { return mixes }
        let packCount = mixes.filter { $0.id.hasPrefix("daily-") }.count
        let takenCovers = Set(mixes.flatMap(\.coverArtIds))
        var next = mixes
        next.append(DailyMix(
            id: "mfy.newpicks",
            index: packCount + 1,
            title: "New Picks",
            subtitle: "Fresh for you — preview, then add if you want it",
            colors: ["#2A9D8F", "#1D3557"],
            coverArtIds: coverIDs(from: songs, excluding: takenCovers),
            songs: songs))
        return next
    }

    /// Stable per user + calendar day so packs don't reshuffle on every Home visit.
    private static func shelfSeed(userKey: String) -> UInt64 {
        let day = ISO8601DateFormatter().string(from: Calendar.current.startOfDay(for: Date()))
        var hash: UInt64 = 5381
        for b in (userKey + "|" + day).utf8 {
            hash = ((hash &<< 5) &+ hash) &+ UInt64(b)
        }
        return hash == 0 ? 1 : hash
    }

    /// Time of day + season + weather, the Daily Mixes, New Picks.
    private static var maxCards: Int { 3 + maxDailyMixes + 1 }

    /// Descriptive Daily Mix name, unique within the shelf; "Daily Mix N" when tags are too thin.
    private static func dailyMixName(
        songs: [Song],
        genreHint: String?,
        leads: [String],
        index: Int,
        taken: inout Set<String>
    ) -> (title: String, coverTitle: String?) {
        let tracks = songs.map {
            DailyMixNamer.Track(
                artist: $0.artist,
                genre: $0.genre.map { GenreNormalizer.shared.normalize($0) ?? $0 },
                year: $0.year)
        }
        let year = Calendar.current.component(.year, from: Date())
        if let name = DailyMixNamer.name(
            tracks: tracks, genreHint: genreHint, leadArtists: leads, currentYear: year),
           taken.insert(name.title.lowercased()).inserted {
            return (name.title, name.coverTitle)
        }
        return ("Daily Mix \(index)", nil)
    }

    // MARK: - Daily Mix clusters

    private struct ArtistCluster {
        var artistNames: [String]
        var genre: String

        var subtitle: String {
            let names = artistNames.prefix(3)
            guard !names.isEmpty else {
                return genre.isEmpty ? "From your listening" : genre
            }
            if names.count == 1 { return names[0] }
            if names.count == 2 { return "\(names[0]) · \(names[1])" }
            return "\(names[0]) · \(names[1]) · \(names[2])"
        }
    }

    /// Top listening artists grouped by genre (companion-style Daily Mix seeds).
    private static func listeningClusters(session: AppSession, seed: UInt64) async -> [ArtistCluster] {
        let listen = NonMusicCatalog.shared
        let history = ((try? session.database.playHistorySongs(
            userKey: session.account.userKey, limit: 250)) ?? [])
            .filter { !listen.contains($0.song) }
        var artistScore: [String: Double] = [:]
        var artistGenre: [String: String] = [:]
        var artistDisplay: [String: String] = [:]

        func weigh(_ song: Song, weight: Double) {
            let name = (song.artist ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            let key = name.lowercased()
            artistScore[key, default: 0] += weight
            if artistDisplay[key] == nil { artistDisplay[key] = name }
            if artistGenre[key] == nil || artistGenre[key]?.isEmpty == true {
                if let raw = song.genre, !raw.isEmpty {
                    artistGenre[key] = GenreNormalizer.shared.normalize(raw) ?? raw
                }
            }
        }

        // Skips and Tune Your Taste "less" picks shrink an artist's pull.
        let memory = session.ratings.memory
        for (i, entry) in history.enumerated() {
            let recency = max(0.35, 1.0 - Double(i) / 250.0)
            var w = recency
            if (entry.song.userRating ?? 0) >= 4 { w += 1.5 }
            if entry.song.starred != nil { w += 1.0 }
            w *= memory.steer(
                genre: GenreNormalizer.shared.normalize(entry.song.genre ?? ""),
                artist: entry.song.artistId)
            weigh(entry.song, weight: w)
        }

        if let starred = try? await session.client.starred() {
            for song in starred.song ?? [] {
                weigh(song, weight: 2.0)
            }
        }

        // Memory top artists fill gaps when history is thin.
        for name in session.ratings.memory.topPlayedArtists(limit: 20)
        where !listen.isListenArtistName(name) {
            let key = name.lowercased()
            if artistScore[key] == nil {
                artistScore[key] = 1.0
                artistDisplay[key] = name
            }
        }

        let ranked = artistScore.sorted { $0.value > $1.value }.prefix(40)
        var byGenre: [String: [(key: String, score: Double)]] = [:]
        for (key, score) in ranked {
            let genre = artistGenre[key]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let bucket = (genre?.isEmpty == false ? genre! : "Mix")
            byGenre[bucket, default: []].append((key, score))
        }

        let buckets = seededStableSort(
            byGenre.map { genre, artists -> (genre: String, artists: [(key: String, score: Double)], score: Double) in
                (genre, artists.sorted { $0.score > $1.score }, artists.reduce(0) { $0 + $1.score })
            },
            seed: seed
        ) { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.genre < rhs.genre
        }

        // A genre they turned down shouldn't headline its own Daily Mix
        // (unless that's all there is to build from).
        let wanted = buckets.filter { (memory.tunedGenres[$0.genre] ?? 0) >= 0 }
        let shelfBuckets = wanted.count >= 2 ? wanted : buckets

        var used = Set<String>()
        var clusters: [ArtistCluster] = []
        for bucket in shelfBuckets {
            var names: [String] = []
            for a in bucket.artists {
                guard !used.contains(a.key) else { continue }
                guard let display = artistDisplay[a.key] else { continue }
                names.append(display)
                used.insert(a.key)
                if names.count >= 5 { break }
            }
            guard !names.isEmpty else { continue }
            clusters.append(ArtistCluster(artistNames: names, genre: bucket.genre))
            if clusters.count >= maxDailyMixes { break }
        }

        // Artist fallback when genres collapsed into one bucket.
        if clusters.count < 3 {
            let need = maxDailyMixes - clusters.count
            var extra: [ArtistCluster] = []
            for (key, _) in ranked {
                guard !used.contains(key), let display = artistDisplay[key] else { continue }
                used.insert(key)
                extra.append(ArtistCluster(
                    artistNames: [display],
                    genre: artistGenre[key] ?? ""))
                if extra.count >= need { break }
            }
            clusters.append(contentsOf: extra)
        }

        return Array(clusters.prefix(maxDailyMixes))
    }

    private static func fillCluster(
        _ cluster: ArtistCluster,
        session: AppSession,
        length: Int,
        used: Set<String>,
        served: Set<String>,
        seed: UInt64
    ) async -> [Song] {
        let client = session.client
        var pool: [Song] = []
        await withTaskGroup(of: [Song].self) { group in
            for name in cluster.artistNames.prefix(5) {
                group.addTask {
                    var batch: [Song] = []
                    if let match = try? await client.search(
                        name, artistCount: 1, albumCount: 0, songCount: 0),
                       let artist = match.artists.first {
                        batch += (try? await client.topSongs(artistName: artist.name, count: 20)) ?? []
                        batch += (try? await client.similarSongs(artistId: artist.id, count: 25)) ?? []
                    } else {
                        batch += (try? await client.topSongs(artistName: name, count: 20)) ?? []
                    }
                    return batch
                }
            }
            for await batch in group { pool += batch }
        }
        if pool.count < length {
            pool += (try? await client.randomSongs(size: 60)) ?? []
        }
        pool = pool.filter { allows($0) }
        pool = steered(pool, memory: session.ratings.memory, keepAtLeast: length)
        return rested(pool, used: used, served: served, length: length, seed: seed)
    }

    // MARK: - Builders

    private static func buildVibe(
        _ vibe: MoodVibe,
        session: AppSession,
        length: Int,
        used: Set<String>,
        served: Set<String>
    ) async -> [Song] {
        // Same builder as the Vibe Tuner: seeded from this listener's artists,
        // held to the vibe's energy. Songs the last shelves served sit out
        // unless that leaves the card short.
        let rotation = session.rotation.excludedIDs
        return await VibeMixBuilder.build(
            vibe,
            session: session,
            length: length,
            excluded: rotation.union(used).union(served),
            relaxedExcluded: rotation.union(used),
            minimum: minSongs,
            allows: { allowsGenre($0) })
    }

    /// A season or weather card's songs. Holidays come only from songs about
    /// them; the rest are built like the time-of-day card, with songs whose
    /// titles fit pulled in from the whole library.
    private static func buildMoment(
        _ moment: MixMoment,
        session: AppSession,
        length: Int,
        used: Set<String>,
        served: Set<String>
    ) async -> [Song] {
        let rotation = session.rotation.excludedIDs
        switch moment.recipe {
        case .taste(let taste, let station):
            return await VibeMixBuilder.build(
                VibeMixBuilder.Recipe(taste: taste, station: station, titleCueSongs: true),
                session: session,
                length: length,
                excluded: rotation.union(used).union(served),
                relaxedExcluded: rotation.union(used),
                minimum: minSongs,
                allows: { allowsGenre($0) })
        case .holiday(let cues):
            let listen = NonMusicCatalog.shared
            let pool = await holidaySongs(cues, session: session)
                .filter { allowsGenre($0) && !listen.contains($0) }
            let memory = session.ratings.memory
            // Songs the last shelves served sit out unless the card runs short.
            let fresh = MixMoments.pickHoliday(
                pool, excluded: rotation.union(used).union(served), memory: memory, count: length)
            guard fresh.count < length else { return fresh }
            let more = MixMoments.pickHoliday(
                pool, excluded: rotation.union(used).union(fresh.map(\.id)), memory: memory,
                count: length - fresh.count)
            guard !more.isEmpty else { return fresh }
            return VibeEngine.sequence(fresh + more, strictGenre: false, weights: [:])
        }
    }

    /// Every song in the library about the holiday: from the phone's library
    /// index once it holds the whole library, otherwise from server searches.
    private static func holidaySongs(_ cues: HolidayCues, session: AppSession) async -> [Song] {
        let library = session.library
        let serverKey = session.account.serverKey
        let local: [Song]? = await Task.detached(priority: .userInitiated) {
            guard (try? library.isComplete(kind: .songs, serverKey: serverKey)) == true else {
                return nil
            }
            return (try? library.songs(serverKey: serverKey) { title, album, genre in
                cues.matches(title: title, album: album, genre: genre)
            }) ?? []
        }.value
        if let local { return local }
        return await serverHolidaySongs(cues, client: session.client)
    }

    private static func serverHolidaySongs(_ cues: HolidayCues, client: SubsonicClient) async -> [Song] {
        let tags = ((try? await client.genres()) ?? [])
            .map(\.value)
            .filter { cues.isHolidayGenre($0) }
        var found: [Song] = []
        await withTaskGroup(of: [Song].self) { group in
            for term in cues.searchTerms {
                group.addTask {
                    (try? await client.search(
                        term, artistCount: 0, albumCount: 0, songCount: 300))?.songs ?? []
                }
            }
            for tag in tags.prefix(6) {
                group.addTask { (try? await client.songsByGenre(tag, count: 500)) ?? [] }
            }
            for await batch in group { found += batch }
        }
        return found.uniquedByID().filter { cues.matches($0) }
    }

    /// Companion discover inbox → Deezer preview songs for the New Picks card.
    /// Dedupes by Spotify id and title+artist so remasters / shared Deezer hits
    /// can't show up twice in the shelf (or the play queue).
    private static func buildNewPicks(session: AppSession, length: Int) async -> [Song] {
        guard let client = session.wishlist else { return [] }
        var picks = (try? await client.discoverPicks()) ?? []
        if picks.isEmpty {
            if session.ratings.memory.topPlayedArtists(limit: 1).isEmpty {
                await session.ratings.rebuildMemory()
            }
            let artists = session.ratings.memory.topPlayedArtists(limit: 6)
            picks = (try? await client.outsidePicks(artists: artists)) ?? []
        }
        guard !picks.isEmpty else { return [] }

        // Oversample: Deezer misses + title/artist collisions shrink the list.
        let poolLimit = max(length * 3, length + 12)
        let slice = uniquedOutsidePicks(picks, limit: poolLimit)
        var resolved: [Song?] = Array(repeating: nil, count: slice.count)
        await withTaskGroup(of: (Int, Song?).self) { group in
            for (i, pick) in slice.enumerated() {
                group.addTask {
                    let link = pick.spotifyUrl.isEmpty
                        ? "https://open.spotify.com/track/\(pick.spotifyId)"
                        : pick.spotifyUrl
                    let song = await DeezerCatalog.previewSong(
                        title: pick.title,
                        artist: pick.artist,
                        album: pick.album,
                        coverURL: pick.coverUrl,
                        spotifyURL: link,
                        spotifyId: pick.spotifyId)
                    return (i, song)
                }
            }
            for await (i, song) in group {
                resolved[i] = song
            }
        }
        return uniquedPreviewSongs(resolved.compactMap { $0 }, limit: length)
    }

    private static func uniquedOutsidePicks(_ picks: [OutsidePick], limit: Int) -> [OutsidePick] {
        var seen = Set<String>()
        var out: [OutsidePick] = []
        for pick in picks {
            let keys = NewPicksPolicy.pickKeys(
                spotifyId: pick.spotifyId, title: pick.title, artist: pick.artist)
            guard NewPicksPolicy.claim(keys, seen: &seen) else { continue }
            out.append(pick)
            if out.count >= limit { break }
        }
        return out
    }

    private static func uniquedPreviewSongs(_ songs: [Song], limit: Int) -> [Song] {
        var seen = Set<String>()
        var out: [Song] = []
        for song in songs {
            let keys = NewPicksPolicy.songKeys(
                id: song.id, title: song.title, artist: song.displayArtist)
            guard NewPicksPolicy.claim(keys, seen: &seen) else { continue }
            out.append(song)
            if out.count >= limit { break }
        }
        return out
    }

    /// Prefer songs the last two shelves didn't serve; fill from the rest.
    private static func rested(
        _ songs: [Song],
        used: Set<String>,
        served: Set<String>,
        length: Int,
        seed: UInt64
    ) -> [Song] {
        var seen = Set<String>()
        var fresh: [Song] = []
        var recycle: [Song] = []
        for song in seededShuffle(songs, seed: seed) {
            guard seen.insert(song.id).inserted else { continue }
            if used.contains(song.id) { continue }
            if !allows(song) { continue }
            if served.contains(song.id) {
                recycle.append(song)
            } else {
                fresh.append(song)
            }
            if fresh.count >= length { return Array(fresh.prefix(length)) }
        }
        return Array((fresh + recycle).prefix(length))
    }

    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1
            return state
        }
    }

    private static func seededShuffle<T>(_ items: [T], seed: UInt64) -> [T] {
        var rng = SeededGenerator(state: seed == 0 ? 1 : seed)
        return items.shuffled(using: &rng)
    }

    private static func seededStableSort<T>(
        _ items: [T],
        seed: UInt64,
        areInOrder: (T, T) -> Bool
    ) -> [T] {
        // Score-primary sort; seed only breaks equal runs so the day stays fixed.
        let keyed = items.enumerated().map { offset, value -> (T, UInt64, Int) in
            var hash = seed &+ UInt64(offset) &* 0x9E3779B97F4A7C15
            hash ^= hash &>> 30
            hash &*= 0xBF58476D1CE4E5B9
            return (value, hash, offset)
        }
        return keyed.sorted { a, b in
            if areInOrder(a.0, b.0) { return true }
            if areInOrder(b.0, a.0) { return false }
            if a.1 != b.1 { return a.1 < b.1 }
            return a.2 < b.2
        }.map(\.0)
    }

    /// Drops songs from artists / genres this listener keeps skipping or
    /// turned down, unless that would leave the mix short.
    private static func steered(_ songs: [Song], memory: ListenerMemory, keepAtLeast: Int) -> [Song] {
        let kept = songs.filter { song in
            (song.userRating ?? 0) >= 3 || memory.steer(
                genre: GenreNormalizer.shared.normalize(song.genre ?? ""),
                artist: song.artistId) >= 0.4
        }
        return kept.count >= keepAtLeast ? kept : songs
    }

    /// Left-out genres, and Christmas songs out of season, never land on a card.
    private static func allows(_ song: Song) -> Bool {
        allowsGenre(song) && !MixMoments.sitsOut(song, christmasInSeason: christmasInSeason)
    }

    private static var seasonCheck: (at: Date, inSeason: Bool)?

    /// Whether Christmas songs belong in mixes today (worked out once a minute).
    private static var christmasInSeason: Bool {
        if let check = seasonCheck, -check.at.timeIntervalSinceNow < 60 { return check.inSeason }
        let inSeason = MixMoments.christmasInSeason(on: Date(), place: currentPlace)
        seasonCheck = (Date(), inSeason)
        return inSeason
    }

    private static func allowsGenre(_ song: Song) -> Bool {
        let excluded = MadeForYouPreferences.excludedGenres
        guard !excluded.isEmpty else { return true }
        let raw = (song.genre ?? "").lowercased()
        guard !raw.isEmpty else { return true }
        if excluded.contains(raw) { return false }
        if let normalized = GenreNormalizer.shared.normalize(song.genre ?? ""),
           excluded.contains(normalized.lowercased()) {
            return false
        }
        let parts = raw.split(whereSeparator: { ";,/".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return !parts.contains(where: excluded.contains)
    }

    private static func coverIDs(
        from songs: [Song],
        limit: Int = 4,
        excluding usedCovers: Set<String> = []
    ) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        // Prefer covers not already on another Made for you card this rebuild.
        for song in songs {
            let id = song.coverArt ?? song.albumId ?? song.id
            guard !id.isEmpty, !usedCovers.contains(id), seen.insert(id).inserted else { continue }
            out.append(id)
            if out.count >= limit { break }
        }
        // Shelf was thin on unique art — fill remaining slots from this mix alone.
        if out.count < limit {
            for song in songs {
                let id = song.coverArt ?? song.albumId ?? song.id
                guard !id.isEmpty, seen.insert(id).inserted else { continue }
                out.append(id)
                if out.count >= limit { break }
            }
        }
        return out
    }

    // MARK: - Cache

    /// Full rebuild only when empty or the shelf is older than `staleAfter`.
    /// Daypart changes are handled in place — they must not reshuffle Daily Mixes.
    private static func needsFullRebuild(userKey: String) -> Bool {
        guard let last = generatedAt(userKey: userKey) else { return true }
        return Date().timeIntervalSince(last) > staleAfter
    }

    private static func save(
        _ mixes: [DailyMix],
        userKey: String,
        bucket: String,
        touchGeneratedAt: Bool = true
    ) {
        if let data = try? JSONEncoder().encode(mixes) {
            UserDefaults.standard.set(data, forKey: contentsKey(userKey))
        }
        if touchGeneratedAt {
            UserDefaults.standard.set(Date(), forKey: dateKey(userKey))
        }
        UserDefaults.standard.set(bucket, forKey: bucketKey(userKey))
    }

    private static func clear(userKey: String) {
        UserDefaults.standard.removeObject(forKey: contentsKey(userKey))
        UserDefaults.standard.removeObject(forKey: dateKey(userKey))
        UserDefaults.standard.removeObject(forKey: bucketKey(userKey))
        clearNewPicksRetry(userKey: userKey)
        HomeRailCache.storeMixes([], date: nil, userKey: userKey)
    }

    private static func newPicksRetryKey(_ userKey: String) -> String {
        "mfy.newpicks.retry.\(userKey)"
    }

    private static func shouldRetryNewPicks(userKey: String) -> Bool {
        guard let last = UserDefaults.standard.object(forKey: newPicksRetryKey(userKey)) as? Date
        else { return true }
        // Don't hammer Deezer / rediscover on every Home appear.
        return Date().timeIntervalSince(last) > 30 * 60
    }

    private static func markNewPicksRetry(userKey: String) {
        UserDefaults.standard.set(Date(), forKey: newPicksRetryKey(userKey))
    }

    private static func clearNewPicksRetry(userKey: String) {
        UserDefaults.standard.removeObject(forKey: newPicksRetryKey(userKey))
    }

    private static func servedIDs(userKey: String) -> Set<String> {
        let generations = UserDefaults.standard.array(forKey: servedKey(userKey)) as? [[String]] ?? []
        return Set(generations.joined())
    }

    private static func recordServed(_ ids: [String], userKey: String) {
        let generations = UserDefaults.standard.array(forKey: servedKey(userKey)) as? [[String]] ?? []
        UserDefaults.standard.set(Array((generations + [ids]).suffix(2)), forKey: servedKey(userKey))
    }

    private static func contentsKey(_ userKey: String) -> String { "drome.mfy.contents.\(userKey)" }
    private static func dateKey(_ userKey: String) -> String { "drome.mfy.date.\(userKey)" }
    private static func bucketKey(_ userKey: String) -> String { "drome.mfy.bucket.\(userKey)" }
    private static func servedKey(_ userKey: String) -> String { "drome.mfy.served.\(userKey)" }
}
