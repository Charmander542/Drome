import Foundation
import SwiftUI

/// Client-side overlay of track ratings (Subsonic `setRating`), backed by a
/// SQLite index so Rated collections stay stable across visits.
///
/// Session-scoped: a new `AppSession` (and thus a fresh store) is created per
/// account. Server ratings are per Navidrome user — there is no cross-account
/// cache.
///
/// Mutations always replace the dictionary (not in-place subscript) so
/// `@Published` reliably notifies SwiftUI. In-flight requests are coalesced
/// per song so rapid taps stay snappy and don't race.
@MainActor
final class RatingsStore: ObservableObject {
    @Published private(set) var ratings: [String: Int] = [:]
    /// Bumps on every visible rating change so views can key off it cheaply.
    @Published private(set) var revision: UInt64 = 0

    private let client: SubsonicClient
    private let database: AppDatabase
    private let userKey: String
    weak var rotation: RotationManager?
    /// What this listener plays and rates. Not published — shuffle reads it
    /// without redrawing every row.
    private(set) var memory = ListenerMemory.empty

    private var inFlight: [String: Task<Void, Never>] = [:]
    private var discoveryTask: Task<Void, Never>?
    private var ingestTask: Task<Void, Never>?

    init(client: SubsonicClient, database: AppDatabase, userKey: String) {
        self.client = client
        self.database = database
        self.userKey = userKey
        // Don't block AppSession / first paint on a sync ratings table read.
        Task { await self.loadCachedRatings() }
        Task { await self.rebuildMemory() }
        CloudSync.shared.bindTaste(self)
    }

    /// Fold local play history, early skips and Tune Your Taste picks into
    /// `memory`. Off the main thread for the reads.
    func rebuildMemory() async {
        let key = userKey
        let db = database
        let (rows, skips, tuning) = await Task.detached(priority: .utility) {
            ((try? db.playHistoryWeights(userKey: key, limit: 800)) ?? [],
             (try? db.tasteSkips(userKey: key)) ?? [],
             (try? db.tasteTuning(userKey: key)) ?? [])
        }.value
        memory = Self.foldMemory(history: rows, skips: skips, tuning: tuning)
    }

    /// One timeline, oldest first, so decay lands every event at its own age.
    /// Plays are counted when a song starts, so each skip takes one back.
    nonisolated static func foldMemory(
        history rows: [(song: Song, plays: Int, lastPlayed: TimeInterval)],
        skips: [TasteSkipRow],
        tuning: [TasteTuningRow]
    ) -> ListenerMemory {
        enum Event {
            case play(Song, Int)
            case skip(TasteSkipRow)
            case tune(TasteTuningRow)
        }
        var skipsPerSong: [String: Int] = [:]
        for skip in skips { skipsPerSong[skip.songId, default: 0] += 1 }

        var events: [(at: TimeInterval, event: Event)] = []
        events.reserveCapacity(rows.count + skips.count + tuning.count)
        for row in rows {
            let plays = row.plays - (skipsPerSong[row.song.id] ?? 0)
            if plays > 0 { events.append((row.lastPlayed, .play(row.song, plays))) }
        }
        for skip in skips { events.append((skip.skippedAt, .skip(skip))) }
        for pick in tuning where pick.value > 0 { events.append((pick.updatedAt, .tune(pick))) }
        events.sort { $0.at < $1.at }

        var next = ListenerMemory.empty
        for (at, event) in events {
            switch event {
            case .play(let song, let plays):
                next.observe(
                    genre: GenreNormalizer.shared.normalize(song.genre ?? ""),
                    artist: song.artistId,
                    artistName: song.artist,
                    amount: ListenerMemory.playAmount(plays),
                    at: at)
            case .skip(let skip):
                next.observeSkip(
                    genre: skip.genre, artist: skip.artistId, artistName: skip.artistName,
                    undoPlay: false, at: at)
            case .tune(let pick):
                switch pick.kind {
                case .artist:
                    next.observe(
                        genre: nil, artist: pick.key, artistName: pick.name,
                        amount: ListenerMemory.tunedArtistAmount, at: at)
                case .genre:
                    next.observe(
                        genre: pick.key, artist: nil,
                        amount: ListenerMemory.tunedGenreAmount, at: at)
                }
            }
        }
        for pick in tuning {
            switch pick.kind {
            case .artist: next.tunedArtists[pick.key] = pick.value
            case .genre: next.tunedGenres[pick.key] = pick.value
            }
        }
        return next
    }

    /// One more play, folded into the profile without rereading history.
    func notePlay(_ song: Song, at: Date = Date()) {
        let genre = GenreNormalizer.shared.normalize(song.genre ?? "")
        memory.observe(
            genre: genre,
            artist: song.artistId,
            artistName: song.artist,
            amount: 1,
            at: at.timeIntervalSince1970)
    }

    /// A shuffled / autoplayed song skipped in its first seconds.
    func noteEarlySkip(_ song: Song, at: Date = Date()) {
        guard TastePreferences.learnsFromSkips, !song.isPreview else { return }
        let genre = GenreNormalizer.shared.normalize(song.genre ?? "")
        let time = at.timeIntervalSince1970
        memory.observeSkip(
            genre: genre, artist: song.artistId, artistName: song.artist,
            undoPlay: true, at: time)
        let key = userKey
        let db = database
        Task.detached(priority: .utility) {
            try? db.recordTasteSkip(userKey: key, song: song, genre: genre, at: time)
        }
        CloudSync.shared.tasteChanged(self)
    }

    /// Forget every skip this listener has made.
    func clearSkips() async {
        let key = userKey
        let db = database
        VibeFeedbackStore.clear(userKey: key)
        await Task.detached(priority: .utility) {
            try? db.clearTasteSkips(userKey: key)
        }.value
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.skipsClearedAtKey(key))
        CloudSync.shared.tasteChanged(self)
        await rebuildMemory()
    }

    /// How many skips are still shaping the profile (for Settings).
    var activeSkipArtists: Int { memory.artistAversion.filter { $0.value >= 0.5 }.count }

    func tuning() async -> [TasteTuningRow] {
        let key = userKey
        let db = database
        return await Task.detached(priority: .utility) {
            (try? db.tasteTuning(userKey: key)) ?? []
        }.value
    }

    /// Save Tune Your Taste picks and refold the profile.
    func saveTuning(_ rows: [TasteTuningRow]) async {
        let key = userKey
        let db = database
        await Task.detached(priority: .utility) {
            try? db.replaceTasteTuning(userKey: key, rows: rows)
        }.value
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.picksSavedAtKey(key))
        CloudSync.shared.tasteChanged(self)
        await rebuildMemory()
    }

    // MARK: - iCloud

    /// Local only (not in CloudSettingsPolicy): when this device last saved
    /// Tune Your Taste / cleared skips, to weigh against iCloud's copy.
    private static func picksSavedAtKey(_ userKey: String) -> String { "boop.cloud.picksSavedAt.\(userKey)" }
    private static func skipsClearedAtKey(_ userKey: String) -> String { "boop.cloud.skipsClearedAt.\(userKey)" }

    /// Which Navidrome account this taste belongs to.
    var cloudUserKey: String { userKey }

    /// Folds iCloud's copy of this account's taste into this device and
    /// returns the merged copy for iCloud.
    func mergeCloudTaste(_ remote: CloudTaste?) async -> CloudTaste {
        let key = userKey
        let db = database
        let defaults = UserDefaults.standard
        let (skips, tuning) = await Task.detached(priority: .utility) {
            ((try? db.tasteSkips(userKey: key)) ?? [], (try? db.tasteTuning(userKey: key)) ?? [])
        }.value
        var local = CloudTaste()
        local.picksSavedAt = defaults.double(forKey: Self.picksSavedAtKey(key))
        local.picks = tuning.map {
            CloudTaste.Pick(kind: $0.kind.rawValue, key: $0.key, name: $0.name, value: $0.value, at: $0.updatedAt)
        }
        local.skipsClearedAt = defaults.double(forKey: Self.skipsClearedAtKey(key))
        local.skips = skips.suffix(CloudTaste.maxSkips).map {
            CloudTaste.Skip(songId: $0.songId, artistId: $0.artistId, artistName: $0.artistName,
                            genre: $0.genre, at: $0.skippedAt)
        }
        guard let remote else { return CloudTaste.merge(local, local) }
        let merged = CloudTaste.merge(local, remote)

        let newPicks: [TasteTuningRow]? = remote.picksSavedAt > local.picksSavedAt
            ? merged.picks.compactMap { pick in
                TasteTuningRow.Kind(rawValue: pick.kind).map {
                    TasteTuningRow(kind: $0, key: pick.key, name: pick.name, value: pick.value, updatedAt: pick.at)
                }
            }
            : nil
        let clearThrough: Double? = merged.skipsClearedAt > local.skipsClearedAt ? merged.skipsClearedAt : nil
        let have = Set(local.skips.map { $0.songId + "|" + String(Int($0.at)) })
        let incoming = merged.skips
            .filter { !have.contains($0.songId + "|" + String(Int($0.at))) }
            .map { TasteSkipRow(songId: $0.songId, artistId: $0.artistId, artistName: $0.artistName,
                                genre: $0.genre, skippedAt: $0.at) }
        guard newPicks != nil || clearThrough != nil || !incoming.isEmpty else { return merged }

        await Task.detached(priority: .utility) {
            if let newPicks { try? db.replaceTasteTuning(userKey: key, rows: newPicks) }
            if let clearThrough { try? db.deleteTasteSkips(userKey: key, through: clearThrough) }
            try? db.insertTasteSkips(userKey: key, rows: incoming)
        }.value
        if newPicks != nil { defaults.set(remote.picksSavedAt, forKey: Self.picksSavedAtKey(key)) }
        if let clearThrough { defaults.set(clearThrough, forKey: Self.skipsClearedAtKey(key)) }
        await rebuildMemory()
        return merged
    }

    private func loadCachedRatings() async {
        let key = userKey
        let db = database
        let stored = await Task.detached(priority: .utility) {
            (try? db.allSongRatings(userKey: key)) ?? [:]
        }.value
        guard !stored.isEmpty else { return }
        // Merge without clobbering anything the user already set this session.
        var next = ratings
        var changed = false
        for (id, rating) in stored where next[id] == nil {
            next[id] = rating
            changed = true
        }
        guard changed else { return }
        ratings = next
        revision &+= 1
    }

    /// Merge server `userRating` values into the local index.
    /// DB work is batched off the main actor so catalog / search ingest cannot
    /// hang the UI for seconds.
    func ingest(_ songs: [Song]) {
        guard !songs.isEmpty else { return }
        var next = ratings
        var changed = false
        var toPersist: [(song: Song, rating: Int)] = []
        toPersist.reserveCapacity(min(songs.count, 64))

        for song in songs {
            guard let serverRating = song.userRating, serverRating > 0 else { continue }
            if next[song.id] == nil {
                next[song.id] = serverRating
                changed = true
            }
            let effective = next[song.id] ?? serverRating
            // Skip rows we already indexed at this rating — the old path wrote
            // every song on every ingest and froze the main thread.
            if ratings[song.id] == effective { continue }
            var snapshot = song
            snapshot.userRating = effective
            toPersist.append((snapshot, effective))
        }

        if changed {
            ratings = next
            revision &+= 1
        }

        guard !toPersist.isEmpty else { return }
        let key = userKey
        let db = database
        ingestTask?.cancel()
        ingestTask = Task(priority: .utility) {
            await Task.detached(priority: .utility) {
                try? db.upsertSongRatings(userKey: key, songs: toPersist)
            }.value
        }
    }

    func rating(for song: Song) -> Int {
        ratings[song.id] ?? song.userRating ?? 0
    }

    func rating(forID id: String) -> Int {
        ratings[id] ?? 0
    }

    /// Instant Rated-folder contents from the local index (no network).
    func cachedSongs(minRating: Int) -> [Song] {
        (try? database.ratedSongs(userKey: userKey, minRating: minRating)) ?? []
    }

    func setRating(_ rating: Int, for song: Song) {
        let clamped = min(5, max(0, rating))
        let previous = self.rating(for: song)
        guard clamped != previous || ratings[song.id] == nil else { return }

        var next = ratings
        if clamped == 0 {
            next.removeValue(forKey: song.id)
        } else {
            next[song.id] = clamped
        }
        ratings = next
        revision &+= 1
        memory.observe(
            genre: GenreNormalizer.shared.normalize(song.genre ?? ""),
            artist: song.artistId,
            artistName: song.artist,
            amount: ListenerMemory.ratingAmount(clamped),
            at: Date().timeIntervalSince1970)

        var snapshot = song
        snapshot.userRating = clamped == 0 ? nil : clamped
        let key = userKey
        let db = database
        let songID = song.id
        Task(priority: .utility) {
            await Task.detached(priority: .utility) {
                if clamped == 0 {
                    try? db.clearSongRating(userKey: key, songId: songID)
                } else {
                    try? db.upsertSongRating(userKey: key, song: snapshot, rating: clamped)
                }
            }.value
        }

        inFlight[song.id]?.cancel()
        inFlight[songID] = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.client.setRating(id: songID, rating: clamped)
                guard !Task.isCancelled else { return }
                await self.rotation?.ratingDidChange(song: song, rating: clamped)
            } catch {
                guard !Task.isCancelled else { return }
                var rollback = self.ratings
                if previous == 0 {
                    rollback.removeValue(forKey: songID)
                    try? self.database.clearSongRating(userKey: self.userKey, songId: songID)
                } else {
                    rollback[songID] = previous
                    var rolled = song
                    rolled.userRating = previous
                    try? self.database.upsertSongRating(userKey: self.userKey, song: rolled, rating: previous)
                }
                self.ratings = rollback
                self.revision &+= 1
            }
            self.inFlight[songID] = nil
        }
    }

    /// Pulls highly rated albums / random samples from the server and merges
    /// any `userRating` values into the local index. Safe to call repeatedly.
    func discoverFromServer() async {
        if let discoveryTask {
            await discoveryTask.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let topAlbums = try await self.client.albumList(type: .highest, size: 40)
                for album in topAlbums.prefix(25) {
                    if Task.isCancelled { return }
                    let detail = try await self.client.album(id: album.id)
                    self.ingest(detail.songs)
                }
                for _ in 0..<3 {
                    if Task.isCancelled { return }
                    let batch = try await self.client.randomSongs(size: 100)
                    self.ingest(batch)
                }
            } catch {
                // Local index remains usable even if discovery fails.
            }
            await self.healDeadRatings()
        }
        discoveryTask = task
        await task.value
        discoveryTask = nil
    }

    /// Drop or rematch local rated rows whose Navidrome ids no longer resolve.
    /// Rated collections are served from `song_ratings` JSON snapshots — after a
    /// library rescan/reimport the file can still exist under a new id while the
    /// 5★ list keeps streaming the dead one.
    func healDeadRatings() async {
        let cached = cachedSongs(minRating: 1)
        guard !cached.isEmpty else { return }

        for stale in cached {
            if Task.isCancelled { return }
            let stillLive: Bool
            do {
                _ = try await client.song(id: stale.id)
                stillLive = true
            } catch SubsonicError.api(let code, _) where code == 70 {
                stillLive = false
            } catch {
                // Network / transient — leave the row alone.
                continue
            }
            if stillLive { continue }

            let replacement = await Self.matchReplacement(for: stale, client: client)
            let rating = self.rating(for: stale)
            guard rating > 0 else { continue }

            // Always clear the dead local snapshot so Rated lists stop showing
            // an unplayable row.
            var next = ratings
            next.removeValue(forKey: stale.id)
            ratings = next
            revision &+= 1
            let key = userKey
            let deadID = stale.id
            let db = database
            await Task.detached(priority: .utility) {
                try? db.clearSongRating(userKey: key, songId: deadID)
            }.value

            guard let replacement else { continue }
            if ratings[replacement.id] == nil || (ratings[replacement.id] ?? 0) < rating {
                setRating(rating, for: replacement)
            }
        }
    }

    private static func matchReplacement(for stale: Song, client: SubsonicClient) async -> Song? {
        let title = stale.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        let artist = (stale.displayArtist).trimmingCharacters(in: .whitespacesAndNewlines)
        let query = [title, artist].filter { !$0.isEmpty }.joined(separator: " ")
        do {
            let result = try await client.search(query, artistCount: 0, albumCount: 0, songCount: 20)
            let titleKey = LibraryMatcher.normalize(title)
            let artistKey = LibraryMatcher.normalize(artist)
            let albumKey = LibraryMatcher.normalize(stale.album ?? "")
            // Prefer exact title; break ties with artist then album so the
            // custom Father Stretch OG never rematches onto Pt. 1.
            let ranked = result.songs.compactMap { song -> (Song, Int)? in
                let t = LibraryMatcher.normalize(song.title)
                guard t == titleKey else { return nil }
                var score = 2
                let a = LibraryMatcher.normalize(song.displayArtist)
                if !artistKey.isEmpty, (a.contains(artistKey) || artistKey.contains(a)) {
                    score += 2
                }
                let al = LibraryMatcher.normalize(song.album ?? "")
                if !albumKey.isEmpty, al == albumKey {
                    score += 1
                }
                return (song, score)
            }
            .sorted { $0.1 > $1.1 }
            return ranked.first?.0
        } catch {
            return nil
        }
    }
}

// MARK: - Shared rating colors (1★ red → 5★ yellow)

enum RatingStyle {
    static func color(for rating: Int) -> Color {
        switch min(5, max(0, rating)) {
        case 1: return Color(red: 0.92, green: 0.22, blue: 0.24)
        case 2: return Color(red: 0.95, green: 0.42, blue: 0.16)
        case 3: return Color(red: 0.96, green: 0.62, blue: 0.12)
        case 4: return Color(red: 0.98, green: 0.78, blue: 0.14)
        case 5: return Color(red: 1.00, green: 0.86, blue: 0.18)
        default: return DromeTheme.muted
        }
    }
}
