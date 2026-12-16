import Foundation

/// Aura-style full library corpus at session start.
///
/// Stamp (`lastScan|count`) + 6h rebuild TTL gate a parallel paged download of
/// every song, album, and artist into SQLite (`LibraryIndex`). Single-flight,
/// never awaited on the Home critical path — same role as Aura's
/// `LibraryIndex.refreshIfNeeded` at app open.
@MainActor
enum LibraryMirrorSync {
    private static var inflight: Task<Void, Never>?

    private static let pageSize = 500
    private static let rebuildEvery: TimeInterval = 6 * 3600
    /// Past this, a full in-phone corpus outweighs what we should hold; keep light sync.
    private static let maxSongs = 150_000

    static func refreshIfNeeded(session: AppSession, force: Bool = false) {
        guard inflight == nil else { return }
        inflight = Task {
            defer { inflight = nil }
            await run(session: session, force: force)
        }
    }

    static func isReady(serverKey: String, library: LibraryIndex) -> Bool {
        (try? library.isCorpusReady(serverKey: serverKey)) ?? false
    }

    private static func run(session: AppSession, force: Bool) async {
        let key = session.account.serverKey
        let index = session.library
        let client = session.client

        // Meditation packs / books never belong in the music library copy.
        let listenIDs = NonMusicCatalog.shared.allAlbumIDs
        if !listenIDs.isEmpty {
            let removed = (try? await Task.detached(priority: .utility) {
                try index.purgeAlbums(listenIDs, serverKey: key)
            }.value) ?? 0
            if removed > 0 {
                DromeDiagnostics.logNetwork("libraryMirror dropped \(removed) meditation / book rows")
                NotificationCenter.default.post(
                    name: .dromeLibraryIndexUpdated, object: nil, userInfo: ["serverKey": key])
            }
        }

        let status: ScanStatus
        do {
            status = try await client.scanStatus()
        } catch {
            DromeDiagnostics.logNetwork(
                "libraryMirror scanStatus failed: \(error.localizedDescription)")
            await lightWarm(client: client, index: index, key: key)
            return
        }

        if status.scanning == true {
            await lightWarm(client: client, index: index, key: key)
            return
        }

        let songCount = status.count ?? 0
        if songCount > maxSongs {
            DromeDiagnostics.logNetwork(
                "libraryMirror skip full corpus: \(songCount) songs > \(maxSongs)")
            await lightWarm(client: client, index: index, key: key)
            return
        }

        // The Listen fingerprint rides in the stamp: when the set of meditation
        // packs / books changes (or a corpus predates the filter), rebuild so
        // they drop out of the phone's library copy.
        let listenStamp = NonMusicCatalog.shared.fingerprint
        let stamp = "\(status.lastScan ?? "")|\(status.count ?? -1)|listen:\(listenStamp)"
        let meta = try? index.corpusMeta(serverKey: key)
        let corpusReady = (try? index.isCorpusReady(serverKey: key)) ?? false
        let listenChanged = corpusReady && !listenStamp.isEmpty
            && meta.map { !$0.scanStamp.hasSuffix("|listen:\(listenStamp)") } ?? false

        if !force && !listenChanged {
            if corpusReady, meta?.scanStamp == stamp {
                return
            }
            // Library tab (or a prior fill) already completed the index without a
            // stamp — adopt it under the current scan so we don't re-download.
            if corpusReady, meta == nil {
                try? await Task.detached(priority: .utility) {
                    try index.setCorpusStamp(stamp, serverKey: key)
                }.value
                return
            }
            // Aura mtime TTL: stamp may have moved, but don't re-fetch the whole
            // library more than once per rebuildEvery window. A routine rescan
            // only moves the scan time; a new song count means music was added
            // or removed, and that rebuilds now so it reaches the phone's copy.
            if corpusReady, let meta,
               countInStamp(meta.scanStamp) == (status.count ?? -1),
               Date().timeIntervalSince(Date(timeIntervalSince1970: meta.rebuiltAt)) < rebuildEvery {
                await lightWarm(client: client, index: index, key: key)
                return
            }
        }

        do {
            let built = try await download(client: client, index: index, serverKey: key)
            try await Task.detached(priority: .utility) {
                try index.setCorpusStamp(stamp, serverKey: key)
            }.value
            DromeDiagnostics.logNetwork(
                "libraryMirror index: \(built.songs) songs, \(built.albums) albums, \(built.artists) artists")
            NotificationCenter.default.post(
                name: .dromeLibraryIndexUpdated,
                object: nil,
                userInfo: ["serverKey": key])
        } catch {
            DromeDiagnostics.logNetwork(
                "libraryMirror full corpus failed: \(error.localizedDescription)")
            await lightWarm(client: client, index: index, key: key)
        }
    }

    /// The song count a stamp (`lastScan|count|listen:…`) was taken at.
    private static func countInStamp(_ stamp: String) -> Int? {
        let parts = stamp.split(separator: "|", omittingEmptySubsequences: false)
        return parts.count > 1 ? Int(parts[1]) : nil
    }

    /// Partial newest/page append when a full rebuild is skipped or unavailable.
    private static func lightWarm(client: SubsonicClient, index: LibraryIndex, key: String) async {
        do {
            let newest = try await client.albumList(type: .newest, size: 40)
            try? await Task.detached(priority: .utility) {
                try index.appendAlbums(newest, serverKey: key, isComplete: false)
            }.value
        } catch {
            DromeDiagnostics.logNetwork(
                "libraryMirror albums failed: \(error.localizedDescription)")
        }

        do {
            let page = try await client.nativeSongs(start: 0, end: 200)
            if !page.isEmpty {
                try? await Task.detached(priority: .utility) {
                    try index.appendSongs(page, serverKey: key, isComplete: false)
                }.value
            }
        } catch {
            DromeDiagnostics.logNetwork(
                "libraryMirror songs skipped: \(error.localizedDescription)")
        }
    }

    // MARK: - Download

    private struct BuiltCounts: Sendable {
        var songs: Int
        var albums: Int
        var artists: Int
    }

    private enum CorpusError: Error {
        case emptySongs
    }

    /// Artists → albums → songs into SQLite incrementally so Search can use
    /// partial rows mid-build. Marks each kind complete when its pages finish.
    private static func download(
        client: SubsonicClient,
        index: LibraryIndex,
        serverKey: String
    ) async throws -> BuiltCounts {
        let listen = NonMusicCatalog.shared
        let artists = try await client.artists().flatMap(\.artists)
        try await Task.detached(priority: .utility) {
            try index.replaceArtists(artists, serverKey: serverKey)
        }.value

        let albumCount = try await pages(
            fetch: { offset in
                try await client.albumList(
                    type: .alphabeticalByName, size: pageSize, offset: offset,
                    unfilteredPage: true)
            },
            write: { rawPage, isFirst, isComplete in
                let page = listen.music(rawPage)
                try await Task.detached(priority: .utility) {
                    if isFirst {
                        try index.replaceAlbums(page, serverKey: serverKey, isComplete: isComplete)
                    } else {
                        try index.appendAlbums(page, serverKey: serverKey, isComplete: isComplete)
                    }
                }.value
            })

        let writeSongs: @Sendable ([Song], Bool, Bool) async throws -> Void = { rawPage, isFirst, isComplete in
            let page = listen.music(rawPage)
            try await Task.detached(priority: .utility) {
                if isFirst {
                    try index.replaceSongs(page, serverKey: serverKey, isComplete: isComplete)
                } else {
                    try index.appendSongs(page, serverKey: serverKey, isComplete: isComplete)
                }
            }.value
        }

        var songCount = 0
        do {
            songCount = try await pages(
                fetch: { offset in
                    try await client.nativeSongs(start: offset, end: offset + pageSize, unfiltered: true)
                },
                write: writeSongs)
        } catch {
            DromeDiagnostics.logNetwork(
                "libraryMirror native songs failed, falling back to search3: \(error.localizedDescription)")
        }
        if songCount == 0 {
            songCount = try await pages(
                fetch: { offset in
                    try await client.search(
                        "", artistCount: 0, albumCount: 0,
                        songCount: pageSize, songOffset: offset, unfilteredPage: true
                    ).song ?? []
                },
                write: writeSongs)
        }

        guard songCount > 0 else { throw CorpusError.emptySongs }
        return BuiltCounts(songs: songCount, albums: albumCount, artists: artists.count)
    }

    /// Fetches pages four at a time until one comes back short (Aura `pages`).
    private static func pages<T: Sendable>(
        fetch: @escaping @Sendable (Int) async throws -> [T],
        write: @escaping @Sendable (_ page: [T], _ isFirst: Bool, _ isComplete: Bool) async throws -> Void
    ) async throws -> Int {
        var total = 0
        var offset = 0
        var isFirst = true
        while true {
            let batch = 4
            let results = try await withThrowingTaskGroup(of: (Int, [T]).self) { group in
                for i in 0..<batch {
                    let o = offset + i * pageSize
                    group.addTask { (o, try await fetch(o)) }
                }
                var got: [(Int, [T])] = []
                for try await r in group { got.append(r) }
                return got.sorted { $0.0 < $1.0 }.map(\.1)
            }

            for page in results {
                let complete = page.count < pageSize
                try await write(page, isFirst, complete)
                isFirst = false
                total += page.count
                if complete { return total }
            }
            offset += batch * pageSize
            if total >= maxSongs {
                try await write([], false, true)
                return total
            }
        }
    }
}
