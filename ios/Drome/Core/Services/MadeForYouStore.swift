import Foundation

/// On-device Daily Mixes shelf — numbered mixes from listening clusters,
/// plus optional Nonstop / Fresh Finds. Vibes stay on the Vibe Tuner dial;
/// genre mix cards are not part of this rail.
///
/// Built from Navidrome + play history (companion clustering removed).
/// Cached per account; rotated so the next rebuild prefers tracks that were
/// not on the last two shelves.
@MainActor
enum MadeForYouStore {
    private static let maxDailyMixes = 6
    private static let minSongs = 8
    private static let staleAfter: TimeInterval = 8 * 3600

    private static let mixPalettes: [[String]] = [
        ["#1DB954", "#191414"],
        ["#509BF5", "#283EA2"],
        ["#E91429", "#410000"],
        ["#AF2896", "#2D0735"],
        ["#E8115B", "#450014"],
        ["#F59B23", "#3D2200"],
    ]

    // MARK: - Daypart (cache bucket / clock)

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

    /// Cheap no-op when the shelf is still fresh for this daypart.
    static func refreshIfNeeded(session: AppSession) async -> [DailyMix] {
        let userKey = session.account.userKey
        let mixes = cached(userKey: userKey)
        // Drop legacy daypart / vibe / genre shelf cards.
        if mixes.contains(where: { $0.id.hasPrefix("mfy.") }) {
            return await regenerate(session: session)
        }
        let bucket = Daypart.current.rawValue
        if needsRegeneration(userKey: userKey, hasMixes: !mixes.isEmpty, bucket: bucket) {
            return await regenerate(session: session)
        }
        return mixes
    }

    static func regenerate(session: AppSession) async -> [DailyMix] {
        guard MadeForYouPreferences.anyShelfEnabled else {
            clear(userKey: session.account.userKey)
            return []
        }

        let userKey = session.account.userKey
        let length = MadeForYouPreferences.length
        let daypart = Daypart.current
        let served = servedIDs(userKey: userKey)
        var used = Set<String>()
        var built: [DailyMix] = []

        func append(id: String, index: Int, title: String, subtitle: String,
                    colors: [String], songs: [Song]) {
            guard songs.count >= minSongs, built.count < maxCards else { return }
            let covers = coverIDs(from: songs)
            built.append(DailyMix(
                id: id,
                index: index,
                title: title,
                subtitle: subtitle,
                colors: colors,
                coverArtIds: covers,
                songs: songs))
            used.formUnion(songs.map(\.id))
        }

        if MadeForYouPreferences.dailyMixesEnabled {
            let clusters = await listeningClusters(session: session)
            for (i, cluster) in clusters.enumerated() {
                guard built.count < maxDailyMixes else { break }
                let songs = await fillCluster(
                    cluster,
                    session: session,
                    length: length,
                    used: used,
                    served: served)
                let n = built.count + 1
                append(
                    id: "daily-\(n)",
                    index: n,
                    title: "Daily Mix \(n)",
                    subtitle: cluster.subtitle,
                    colors: mixPalettes[(n - 1) % mixPalettes.count],
                    songs: songs)
            }
        }

        if MadeForYouPreferences.nonstopEnabled, built.count < maxCards {
            let songs = await buildNonstop(
                session: session,
                length: max(length, 50),
                used: used,
                served: served)
            append(
                id: "mfy.nonstop",
                index: built.count + 1,
                title: "Nonstop",
                subtitle: "What you like, and more around it — without end",
                colors: ["#2A9D8F", "#0B132B"],
                songs: songs)
        }

        if MadeForYouPreferences.discoveryEnabled, built.count < maxCards {
            let songs = await buildDiscovery(
                session: session,
                length: length,
                used: used,
                served: served)
            append(
                id: "mfy.discovery",
                index: built.count + 1,
                title: "Fresh Finds",
                subtitle: "Near what you play — not the same tracks again",
                colors: ["#2A9D8F", "#1D3557"],
                songs: songs)
        }

        if built.isEmpty {
            let previous = cached(userKey: userKey).filter { !$0.id.hasPrefix("mfy.daypart.")
                && !$0.id.hasPrefix("mfy.vibe.")
                && !$0.id.hasPrefix("mfy.genre.") }
            if !previous.isEmpty { return previous }
            return []
        }

        save(built, userKey: userKey, bucket: daypart.rawValue)
        recordServed(built.flatMap { $0.songs.map(\.id) }, userKey: userKey)
        HomeRailCache.storeMixes(built, date: daypart.rawValue, userKey: userKey)
        return built
    }

    private static var maxCards: Int { maxDailyMixes + 2 }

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
    private static func listeningClusters(session: AppSession) async -> [ArtistCluster] {
        let history = (try? session.database.playHistorySongs(
            userKey: session.account.userKey, limit: 250)) ?? []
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

        for (i, entry) in history.enumerated() {
            let recency = max(0.35, 1.0 - Double(i) / 250.0)
            var w = recency
            if (entry.song.userRating ?? 0) >= 4 { w += 1.5 }
            if entry.song.starred != nil { w += 1.0 }
            weigh(entry.song, weight: w)
        }

        if let starred = try? await session.client.starred() {
            for song in starred.song ?? [] {
                weigh(song, weight: 2.0)
            }
        }

        // Memory top artists fill gaps when history is thin.
        for name in session.ratings.memory.topPlayedArtists(limit: 20) {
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

        let buckets = byGenre
            .map { genre, artists -> (genre: String, artists: [(key: String, score: Double)], score: Double) in
                (genre, artists.sorted { $0.score > $1.score }, artists.reduce(0) { $0 + $1.score })
            }
            .sorted { $0.score > $1.score }

        var used = Set<String>()
        var clusters: [ArtistCluster] = []
        for bucket in buckets {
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
        served: Set<String>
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
        pool = applyGenreExclusions(pool)
        return rested(pool, used: used, served: served, length: length)
    }

    // MARK: - Optional extras

    /// Liked + nearby + unheard — seed for Infinite Shuffle / Nonstop.
    private static func buildNonstop(
        session: AppSession,
        length: Int,
        used: Set<String>,
        served: Set<String>
    ) async -> [Song] {
        let client = session.client
        var pool: [Song] = []

        if let starred = try? await client.starred() {
            pool += starred.song ?? []
        }

        let topArtists = session.ratings.memory.topPlayedArtists(limit: 4)
        await withTaskGroup(of: [Song].self) { group in
            for name in topArtists {
                group.addTask {
                    if let match = try? await client.search(name, artistCount: 1, albumCount: 0, songCount: 0),
                       let artist = match.artists.first {
                        return (try? await client.similarSongs(artistId: artist.id, count: 25)) ?? []
                    }
                    return (try? await client.topSongs(artistName: name, count: 15)) ?? []
                }
            }
            for await batch in group { pool += batch }
        }

        if pool.count < length {
            pool += (try? await client.randomSongs(size: 80)) ?? []
        }

        pool = applyGenreExclusions(pool)
        return rested(pool, used: used, served: served, length: length)
    }

    private static func buildDiscovery(
        session: AppSession,
        length: Int,
        used: Set<String>,
        served: Set<String>
    ) async -> [Song] {
        let client = session.client
        let artists = session.ratings.memory.topPlayedArtists(limit: 5)
        var pool: [Song] = []
        await withTaskGroup(of: [Song].self) { group in
            for name in artists {
                group.addTask {
                    if let match = try? await client.search(name, artistCount: 1, albumCount: 0, songCount: 0),
                       let artist = match.artists.first {
                        return (try? await client.similarSongs(artistId: artist.id, count: 30)) ?? []
                    }
                    return (try? await client.topSongs(artistName: name, count: 20)) ?? []
                }
            }
            for await batch in group {
                pool.append(contentsOf: batch)
            }
        }
        if pool.count < 20 {
            pool += (try? await client.randomSongs(size: 80)) ?? []
        }

        let known = used
            .union(served)
            .union(session.rotation.excludedIDs)
        var seen = Set<String>()
        var fresh: [Song] = []
        for song in pool.shuffled() {
            guard seen.insert(song.id).inserted, !known.contains(song.id) else { continue }
            if !allowsGenre(song) { continue }
            fresh.append(song)
            if fresh.count >= length { break }
        }
        return fresh
    }

    /// Prefer songs the last two shelves didn't serve; fill from the rest.
    private static func rested(
        _ songs: [Song],
        used: Set<String>,
        served: Set<String>,
        length: Int
    ) -> [Song] {
        var seen = Set<String>()
        var fresh: [Song] = []
        var recycle: [Song] = []
        for song in songs.shuffled() {
            guard seen.insert(song.id).inserted else { continue }
            if used.contains(song.id) { continue }
            if !allowsGenre(song) { continue }
            if served.contains(song.id) {
                recycle.append(song)
            } else {
                fresh.append(song)
            }
            if fresh.count >= length { return Array(fresh.prefix(length)) }
        }
        return Array((fresh + recycle).prefix(length))
    }

    private static func applyGenreExclusions(_ songs: [Song]) -> [Song] {
        guard !MadeForYouPreferences.excludedGenres.isEmpty else { return songs }
        return songs.filter { allowsGenre($0) }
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

    private static func coverIDs(from songs: [Song], limit: Int = 4) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for song in songs {
            let id = song.coverArt ?? song.albumId ?? song.id
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            out.append(id)
            if out.count >= limit { break }
        }
        return out
    }

    // MARK: - Cache

    private static func needsRegeneration(userKey: String, hasMixes: Bool, bucket: String) -> Bool {
        guard hasMixes,
              UserDefaults.standard.string(forKey: bucketKey(userKey)) == bucket,
              let last = generatedAt(userKey: userKey)
        else { return true }
        return Date().timeIntervalSince(last) > staleAfter
    }

    private static func save(_ mixes: [DailyMix], userKey: String, bucket: String) {
        if let data = try? JSONEncoder().encode(mixes) {
            UserDefaults.standard.set(data, forKey: contentsKey(userKey))
        }
        UserDefaults.standard.set(Date(), forKey: dateKey(userKey))
        UserDefaults.standard.set(bucket, forKey: bucketKey(userKey))
    }

    private static func clear(userKey: String) {
        UserDefaults.standard.removeObject(forKey: contentsKey(userKey))
        UserDefaults.standard.removeObject(forKey: dateKey(userKey))
        UserDefaults.standard.removeObject(forKey: bucketKey(userKey))
        HomeRailCache.storeMixes([], date: nil, userKey: userKey)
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
