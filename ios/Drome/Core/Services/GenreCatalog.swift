import Foundation

/// One Search genre tile: counts plus album covers to pick art from.
struct GenreCatalogEntry: Codable, Hashable, Sendable {
    var displayName: String
    var rawTags: [String]
    var songCount: Int
    var albumCount: Int
    /// Cover art ids, most-played album first.
    var coverIds: [String]

    var genre: NormalizedGenre {
        NormalizedGenre(
            displayName: displayName, rawTags: rawTags,
            songCount: songCount, albumCount: albumCount)
    }
}

struct GenreCatalogSnapshot: Codable, Sendable {
    var entries: [GenreCatalogEntry]
    var builtAt: Date
    /// Built from the on-phone library (true) or a first-launch server fallback.
    var isLocal: Bool
}

/// Search's genre grid, built on the phone from the mirrored library
/// (`LibraryIndex`) and saved to disk so it paints on the first frame.
/// Rebuilt in the background at launch and whenever the library mirror
/// finishes; the server is only asked before the mirror exists.
@MainActor
final class GenreCatalog: ObservableObject {
    static let shared = GenreCatalog()

    @Published private(set) var snapshot: GenreCatalogSnapshot?
    private var loadedKey: String?
    private var rebuildTask: Task<Void, Never>?
    private weak var session: AppSession?
    private var observer: NSObjectProtocol?

    private static let coversPerGenre = 12
    /// Genres the first-launch server fallback looks up covers for.
    private static let prefetchCount = 12
    /// Tiles warmed ahead of opening Search. Background lane only, so they
    /// never hold up covers on screen.
    private static let tilePrefetchCount = 24

    /// Reads the saved catalog (a few KB) synchronously.
    func snapshot(for serverKey: String) -> GenreCatalogSnapshot? {
        if loadedKey != serverKey {
            loadedKey = serverKey
            snapshot = Self.read(serverKey: serverKey)
        }
        return snapshot
    }

    /// Session start: load the saved grid, warm its covers, then rebuild.
    func warm(session: AppSession) {
        self.session = session
        if let saved = snapshot(for: session.account.serverKey) {
            prefetchArt(saved, session: session)
        }
        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: .dromeLibraryIndexUpdated, object: nil, queue: .main
            ) { [weak self] note in
                let key = note.userInfo?["serverKey"] as? String
                Task { @MainActor in
                    guard let self, let session = self.session,
                          key == nil || key == session.account.serverKey else { return }
                    self.rebuild(session: session)
                }
            }
        }
        rebuild(session: session)
    }

    func rebuild(session: AppSession) {
        self.session = session
        let key = session.account.serverKey
        let library = session.library
        rebuildTask?.cancel()
        rebuildTask = Task { [weak self] in
            let built = await Task.detached(priority: .utility) {
                Self.buildLocal(library: library, serverKey: key)
            }.value
            guard let self, !Task.isCancelled else { return }
            if let built {
                self.publish(built, serverKey: key, session: session)
            } else if self.snapshot(for: key) == nil,
                      let fallback = await Self.buildFromServer(session: session) {
                guard !Task.isCancelled else { return }
                self.publish(fallback, serverKey: key, session: session)
            }
        }
    }

    // MARK: Ranking + art

    /// Genres you play first, then the biggest library buckets.
    func ranked(_ snapshot: GenreCatalogSnapshot, session: AppSession) -> [GenreCatalogEntry] {
        let boost = Self.preferenceBoost(session: session)
        func score(_ entry: GenreCatalogEntry) -> Double {
            let size = Double(max(0, entry.songCount) + max(0, entry.albumCount) * 4)
            let played: Double = boost[entry.displayName] ?? 0
            return log1p(size) * 0.55 + played * 2.4
        }
        let scored: [(entry: GenreCatalogEntry, score: Double)] = snapshot.entries.map { ($0, score($0)) }
        let sorted = scored.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.entry.displayName < rhs.entry.displayName
        }
        return sorted.map(\.entry)
    }

    /// Tile art size. The cover is drawn rotated at 55% opacity in a ~130pt
    /// box, so 300 is plenty — and it's the size album grids already load, so
    /// the server and disk usually have it. (600 meant a cold server resize
    /// per tile.) The genre page header reuses the same URL.
    static let tileArtSize = 300

    /// One distinct cover per tile, in ranked order.
    func tileArt(_ ranked: [GenreCatalogEntry], session: AppSession) -> [String: URL] {
        var used = Set<String>()
        var urls: [String: URL] = [:]
        for entry in ranked {
            guard let id = entry.coverIds.first(where: { !used.contains($0) })
                    ?? entry.coverIds.first else { continue }
            used.insert(id)
            urls[entry.displayName] = session.artworkURL(id: id, size: Self.tileArtSize)
        }
        return urls
    }

    private static func preferenceBoost(session: AppSession) -> [String: Double] {
        var boost: [String: Double] = [:]
        let normalizer = GenreNormalizer.shared
        let recent = (try? session.database.recentPlays(
            userKey: session.account.userKey, limit: 48)) ?? []
        for (index, song) in recent.enumerated() {
            guard let raw = song.genre, let name = normalizer.normalize(raw) else { continue }
            boost[name, default: 0] += 1.0 / Double(index + 2)
        }
        for (index, item) in session.player.history.prefix(24).enumerated() {
            guard let raw = item.song.genre, let name = normalizer.normalize(raw) else { continue }
            boost[name, default: 0] += 0.55 / Double(index + 2)
        }
        if let raw = session.player.current?.song.genre, let name = normalizer.normalize(raw) {
            boost[name, default: 0] += 1.2
        }
        return boost
    }

    private func publish(_ built: GenreCatalogSnapshot, serverKey: String, session: AppSession) {
        guard !built.entries.isEmpty else { return }
        // A server fallback never replaces a grid built from the library.
        if let current = snapshot(for: serverKey), current.isLocal, !built.isLocal { return }
        if snapshot?.entries != built.entries || snapshot?.isLocal != built.isLocal {
            snapshot = built
        }
        #if os(iOS)
        GenreBrowserCache.store(built.entries.map(\.genre), serverKey: serverKey)
        #endif
        prefetchArt(built, session: session)
        let toSave = built
        Task.detached(priority: .utility) { Self.write(toSave, serverKey: serverKey) }
    }

    private func prefetchArt(_ snapshot: GenreCatalogSnapshot, session: AppSession) {
        let ordered = ranked(snapshot, session: session)
        let art = tileArt(ordered, session: session)
        let urls = ordered.prefix(Self.tilePrefetchCount).compactMap { art[$0.displayName] }
        ImageLoader.shared.prefetch(urls, limit: Self.tilePrefetchCount, priority: .utility)
    }

    // MARK: Building

    /// Nil until the song mirror is complete, so a partial warm-up page
    /// never shrinks the grid.
    nonisolated static func buildLocal(library: LibraryIndex, serverKey: String) -> GenreCatalogSnapshot? {
        guard (try? library.isComplete(kind: .songs, serverKey: serverKey)) == true,
              let tallies = try? library.genreTallies(serverKey: serverKey),
              !tallies.isEmpty else { return nil }
        let covers = (try? library.albumCoverIds(serverKey: serverKey)) ?? [:]
        let normalizer = GenreNormalizer.shared

        struct Bucket {
            var tags = Set<String>()
            var songs = 0
            var albums: [String: (songs: Int, plays: Int)] = [:]
        }
        var buckets: [String: Bucket] = [:]
        for tally in tallies {
            guard let name = normalizer.normalize(tally.genre) else { continue }
            var bucket = buckets[name] ?? Bucket()
            bucket.tags.insert(tally.genre)
            bucket.songs += tally.songs
            if !tally.albumId.isEmpty {
                let prior = bucket.albums[tally.albumId] ?? (0, 0)
                bucket.albums[tally.albumId] = (prior.songs + tally.songs, prior.plays + tally.plays)
            }
            buckets[name] = bucket
        }

        let entries = buckets.compactMap { name, bucket -> GenreCatalogEntry? in
            guard bucket.songs > 0 else { return nil }
            let coverIds = bucket.albums
                .sorted {
                    if $0.value.plays != $1.value.plays { return $0.value.plays > $1.value.plays }
                    if $0.value.songs != $1.value.songs { return $0.value.songs > $1.value.songs }
                    return $0.key < $1.key
                }
                .prefix(coversPerGenre)
                .map { covers[$0.key] ?? $0.key }
            return GenreCatalogEntry(
                displayName: name,
                rawTags: bucket.tags.sorted {
                    $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
                },
                songCount: bucket.songs,
                albumCount: bucket.albums.count,
                coverIds: coverIds)
        }
        .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }

        return entries.isEmpty ? nil : GenreCatalogSnapshot(entries: entries, builtAt: Date(), isLocal: true)
    }

    /// First launch before the library mirror lands: server genres, with
    /// covers for the top of the grid only.
    private static func buildFromServer(session: AppSession) async -> GenreCatalogSnapshot? {
        let client = session.client
        guard let raw = try? await client.genres() else { return nil }
        let grouped = GenreNormalizer.shared.groupedGenres(raw)
        guard !grouped.isEmpty else { return nil }
        let top = grouped
            .sorted { $0.songCount + $0.albumCount * 4 > $1.songCount + $1.albumCount * 4 }
            .prefix(prefetchCount)
        var covers: [String: [String]] = [:]
        await withTaskGroup(of: (String, [String]).self) { group in
            for genre in top {
                group.addTask {
                    let tag = genre.rawTags.first ?? genre.displayName
                    let albums = (try? await client.albumList(type: .byGenre, size: 6, genre: tag)) ?? []
                    return (genre.id, albums.map { $0.coverArt ?? $0.id })
                }
            }
            for await (id, ids) in group { covers[id] = ids }
        }
        let entries = grouped.map {
            GenreCatalogEntry(
                displayName: $0.displayName, rawTags: $0.rawTags,
                songCount: $0.songCount, albumCount: $0.albumCount,
                coverIds: covers[$0.displayName] ?? [])
        }
        return GenreCatalogSnapshot(entries: entries, builtAt: Date(), isLocal: false)
    }

    /// Songs and albums for a genre page straight from the on-phone index.
    nonisolated static func localContents(
        _ genre: NormalizedGenre, library: LibraryIndex, serverKey: String
    ) -> (albums: [Album], songs: [Song])? {
        guard (try? library.isComplete(kind: .songs, serverKey: serverKey)) == true else { return nil }
        let tags = genre.rawTags.isEmpty ? [genre.displayName] : genre.rawTags
        guard let found = try? library.contents(genreTags: tags, serverKey: serverKey),
              !found.songs.isEmpty else { return nil }
        return found
    }

    // MARK: Disk

    nonisolated private static func fileURL(serverKey: String) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drome/GenreCatalog", isDirectory: true)
        let safe = serverKey.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "default"
        return dir.appendingPathComponent("\(safe).json")
    }

    nonisolated private static func read(serverKey: String) -> GenreCatalogSnapshot? {
        guard let data = try? Data(contentsOf: fileURL(serverKey: serverKey)) else { return nil }
        return try? JSONDecoder().decode(GenreCatalogSnapshot.self, from: data)
    }

    nonisolated private static func write(_ snapshot: GenreCatalogSnapshot, serverKey: String) {
        let url = fileURL(serverKey: serverKey)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
