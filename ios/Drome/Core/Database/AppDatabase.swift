import Foundation
import GRDB

struct CachedLyrics {
    var serverKey: String
    var songId: String
    var title: String
    var artist: String
    var album: String
    var synced: Bool
    /// Raw lyrics text: LRC when synced, plain text otherwise.
    var content: String
    var source: String // "navidrome.v2" | "lrclib.v3" | legacy | "none"
}

struct LyricsSearchMatch: Identifiable, Sendable {
    var id: String { songId }
    var songId: String
    var title: String
    var artist: String
    var album: String
    /// Display snippet (matched line, optionally with neighbors).
    var snippet: String
    /// Exact matched lyric line (for VoiceOver / highlighting).
    var matchedLine: String
    /// UTF-16 offsets into `snippet` for matched words: (location, length).
    var matchUTF16Ranges: [(location: Int, length: Int)]
    var score: Double
    var accessibilityLabel: String
    /// `local` cache hit or `server` companion merge.
    var source: String

    init(
        songId: String,
        title: String,
        artist: String,
        album: String,
        snippet: String,
        matchedLine: String? = nil,
        matchUTF16Ranges: [(location: Int, length: Int)] = [],
        score: Double = 0,
        accessibilityLabel: String? = nil,
        source: String = "local"
    ) {
        self.songId = songId
        self.title = title
        self.artist = artist
        self.album = album
        self.snippet = snippet
        let line = matchedLine ?? snippet
        self.matchedLine = line
        self.matchUTF16Ranges = matchUTF16Ranges
        self.score = score
        self.accessibilityLabel = accessibilityLabel ?? "Lyric match: \(line)"
        self.source = source
    }

    static func from(hit: LyricsFuzzySearch.Hit, source: String = "local") -> LyricsSearchMatch {
        let utf16: [(location: Int, length: Int)] = hit.matchRanges.compactMap { range in
            let ns = NSRange(range, in: hit.snippet)
            guard ns.location != NSNotFound, ns.length > 0 else { return nil }
            return (ns.location, ns.length)
        }
        return LyricsSearchMatch(
            songId: hit.songId,
            title: hit.title,
            artist: hit.artist,
            album: hit.album,
            snippet: hit.snippet,
            matchedLine: hit.matchedLine,
            matchUTF16Ranges: utf16,
            score: hit.score,
            accessibilityLabel: hit.accessibilityLabel,
            source: source
        )
    }
}

struct DownloadRecord {
    var serverKey: String
    var songId: String
    var songJSON: String
    var albumId: String
    var albumName: String
    var artist: String
    var state: String // queued | downloading | done | failed
    var relPath: String?
    var fileSize: Int64
}

/// Many-to-many: a downloaded song can belong to multiple playlists.
struct DownloadPlaylistMembership: Hashable, Identifiable {
    var id: String { "\(serverKey)|\(songId)|\(playlistId)" }
    var serverKey: String
    var songId: String
    var playlistId: String
    var playlistName: String
}

/// On-device SQLite database (GRDB): lyrics cache, FTS5 lyrics search index,
/// offline-download metadata, Out-of-Rotation manual overrides, and play history.
final class AppDatabase: @unchecked Sendable {
    let pool: DatabasePool

    init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        pool = try DatabasePool(path: url.path)
        try migrator.migrate(pool)
    }

    static func makeShared() -> AppDatabase {
        let root: URL = {
            #if os(tvOS)
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Drome", isDirectory: true)
            #else
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Drome", isDirectory: true)
            #endif
        }()
        let url = root.appendingPathComponent("drome.sqlite")
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            return try AppDatabase(url: url)
        } catch {
            fatalError("Could not open database: \(error)")
        }
    }

    private var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE lyrics (
                    server_key TEXT NOT NULL,
                    song_id    TEXT NOT NULL,
                    title      TEXT NOT NULL DEFAULT '',
                    artist     TEXT NOT NULL DEFAULT '',
                    album      TEXT NOT NULL DEFAULT '',
                    synced     INTEGER NOT NULL DEFAULT 0,
                    content    TEXT NOT NULL DEFAULT '',
                    source     TEXT NOT NULL DEFAULT 'none',
                    fetched_at TEXT NOT NULL,
                    PRIMARY KEY (server_key, song_id)
                );
                """)
            try db.execute(sql: """
                CREATE VIRTUAL TABLE lyrics_fts USING fts5(
                    server_key UNINDEXED,
                    song_id UNINDEXED,
                    title,
                    artist,
                    album UNINDEXED,
                    content,
                    tokenize='unicode61 remove_diacritics 2'
                );
                """)
            try db.execute(sql: """
                CREATE TABLE downloads (
                    server_key TEXT NOT NULL,
                    song_id    TEXT NOT NULL,
                    song_json  TEXT NOT NULL,
                    album_id   TEXT NOT NULL DEFAULT '',
                    album_name TEXT NOT NULL DEFAULT '',
                    artist     TEXT NOT NULL DEFAULT '',
                    state      TEXT NOT NULL DEFAULT 'queued',
                    rel_path   TEXT,
                    file_size  INTEGER NOT NULL DEFAULT 0,
                    created_at TEXT NOT NULL,
                    PRIMARY KEY (server_key, song_id)
                );
                """)
            try db.execute(sql: """
                CREATE TABLE rotation_overrides (
                    user_key TEXT NOT NULL,
                    song_id  TEXT NOT NULL,
                    kind     TEXT NOT NULL, -- manual_add | manual_remove | auto
                    PRIMARY KEY (user_key, song_id)
                );
                """)
            try db.execute(sql: """
                CREATE TABLE lyrics_index_state (
                    server_key   TEXT PRIMARY KEY,
                    album_offset INTEGER NOT NULL DEFAULT 0,
                    updated_at   TEXT NOT NULL
                );
                """)
        }
        migrator.registerMigration("v2") { db in
            try db.execute(sql: """
                CREATE TABLE play_history (
                    user_key   TEXT NOT NULL,
                    song_id    TEXT NOT NULL,
                    played_at  REAL NOT NULL,
                    song_json  TEXT NOT NULL
                );
                """)
            try db.execute(sql: """
                CREATE INDEX play_history_user_played_at
                ON play_history (user_key, played_at DESC);
                """)
        }
        migrator.registerMigration("v3_play_context") { db in
            try db.execute(sql: """
                ALTER TABLE play_history ADD COLUMN context_kind TEXT;
                """)
            try db.execute(sql: """
                ALTER TABLE play_history ADD COLUMN context_id TEXT;
                """)
            try db.execute(sql: """
                ALTER TABLE play_history ADD COLUMN context_label TEXT;
                """)
        }
		migrator.registerMigration("v4_song_ratings") { db in
            try db.execute(sql: """
                CREATE TABLE song_ratings (
                    user_key   TEXT NOT NULL,
                    song_id    TEXT NOT NULL,
                    rating     INTEGER NOT NULL,
                    song_json  TEXT NOT NULL,
                    updated_at REAL NOT NULL,
                    PRIMARY KEY (user_key, song_id)
                );
                """)
            try db.execute(sql: """
                CREATE INDEX song_ratings_user_rating
                ON song_ratings (user_key, rating DESC);
                """)
        }
        migrator.registerMigration("v5_artist_images") { db in
            try db.execute(sql: """
                CREATE TABLE artist_images (
                    server_key TEXT NOT NULL,
                    artist_id  TEXT NOT NULL,
                    artist_name TEXT NOT NULL DEFAULT '',
                    image_url  TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    PRIMARY KEY (server_key, artist_id)
                );
                """)
            try db.execute(sql: """
                CREATE INDEX artist_images_name
                ON artist_images (server_key, artist_name);
                """)
        }
        migrator.registerMigration("v6_download_playlists") { db in
            try db.execute(sql: """
                CREATE TABLE download_playlists (
                    server_key     TEXT NOT NULL,
                    song_id        TEXT NOT NULL,
                    playlist_id    TEXT NOT NULL,
                    playlist_name  TEXT NOT NULL DEFAULT '',
                    PRIMARY KEY (server_key, song_id, playlist_id),
                    FOREIGN KEY (server_key, song_id)
                        REFERENCES downloads(server_key, song_id) ON DELETE CASCADE
                );
                """)
            try db.execute(sql: """
                CREATE INDEX download_playlists_playlist
                ON download_playlists (server_key, playlist_id);
                """)
        }
        migrator.registerMigration("v7_library_index") { db in
            try db.execute(sql: """
                CREATE TABLE library_songs (
                    server_key TEXT NOT NULL,
                    id         TEXT NOT NULL,
                    sort_key   TEXT NOT NULL,
                    letter     TEXT NOT NULL,
                    song_json  TEXT NOT NULL,
                    PRIMARY KEY (server_key, id)
                );
                """)
            try db.execute(sql: """
                CREATE INDEX library_songs_letter
                ON library_songs (server_key, letter, sort_key, id);
                """)
            try db.execute(sql: """
                CREATE TABLE library_albums (
                    server_key TEXT NOT NULL,
                    id         TEXT NOT NULL,
                    sort_key   TEXT NOT NULL,
                    letter     TEXT NOT NULL,
                    album_json TEXT NOT NULL,
                    PRIMARY KEY (server_key, id)
                );
                """)
            try db.execute(sql: """
                CREATE INDEX library_albums_letter
                ON library_albums (server_key, letter, sort_key, id);
                """)
            try db.execute(sql: """
                CREATE TABLE library_artists (
                    server_key  TEXT NOT NULL,
                    id          TEXT NOT NULL,
                    sort_key    TEXT NOT NULL,
                    letter      TEXT NOT NULL,
                    artist_json TEXT NOT NULL,
                    PRIMARY KEY (server_key, id)
                );
                """)
            try db.execute(sql: """
                CREATE INDEX library_artists_letter
                ON library_artists (server_key, letter, sort_key, id);
                """)
            try db.execute(sql: """
                CREATE TABLE library_sync (
                    server_key TEXT NOT NULL,
                    kind       TEXT NOT NULL,
                    is_complete INTEGER NOT NULL DEFAULT 0,
                    item_count INTEGER NOT NULL DEFAULT 0,
                    updated_at REAL NOT NULL DEFAULT 0,
                    PRIMARY KEY (server_key, kind)
                );
                """)
        }
        // Documents raising play_history prune from 500 → 2000 (enforced in recordPlay).
        migrator.registerMigration("v8_play_history_retention") { _ in }
        // Aura-style full-corpus stamp (`lastScan|count`) + rebuild timestamp.
        migrator.registerMigration("v9_library_corpus_meta") { db in
            try db.execute(sql: """
                CREATE TABLE library_corpus_meta (
                    server_key  TEXT PRIMARY KEY NOT NULL,
                    scan_stamp  TEXT NOT NULL,
                    rebuilt_at  REAL NOT NULL DEFAULT 0
                );
                """)
        }
        // Per-listener steering: early skips (fade) + Tune Your Taste picks (stay).
        migrator.registerMigration("v10_taste_signals") { db in
            try db.execute(sql: """
                CREATE TABLE taste_skips (
                    user_key     TEXT NOT NULL,
                    song_id      TEXT NOT NULL,
                    artist_id    TEXT,
                    artist_name  TEXT,
                    genre        TEXT,
                    skipped_at   REAL NOT NULL
                );
                CREATE INDEX taste_skips_user ON taste_skips (user_key, skipped_at);
                CREATE TABLE taste_tuning (
                    user_key    TEXT NOT NULL,
                    kind        TEXT NOT NULL,
                    key         TEXT NOT NULL,
                    name        TEXT,
                    value       INTEGER NOT NULL,
                    updated_at  REAL NOT NULL,
                    PRIMARY KEY (user_key, kind, key)
                );
                """)
        }
        return migrator
    }

    // MARK: - Lyrics cache

    func cachedLyrics(serverKey: String, songId: String) throws -> CachedLyrics? {
        try pool.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT * FROM lyrics WHERE server_key = ? AND song_id = ?
                """, arguments: [serverKey, songId]) else { return nil }
            return CachedLyrics(serverKey: row["server_key"], songId: row["song_id"],
                                title: row["title"], artist: row["artist"], album: row["album"],
                                synced: row["synced"], content: row["content"], source: row["source"])
        }
    }

    func storeLyrics(_ lyrics: CachedLyrics) throws {
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO lyrics (server_key, song_id, title, artist, album, synced, content, source, fetched_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (server_key, song_id) DO UPDATE SET
                    title = excluded.title, artist = excluded.artist, album = excluded.album,
                    synced = excluded.synced, content = excluded.content,
                    source = excluded.source, fetched_at = excluded.fetched_at
                """, arguments: [lyrics.serverKey, lyrics.songId, lyrics.title, lyrics.artist,
                                 lyrics.album, lyrics.synced, lyrics.content, lyrics.source,
                                 ISO8601DateFormatter().string(from: Date())])

            try db.execute(sql: "DELETE FROM lyrics_fts WHERE server_key = ? AND song_id = ?",
                           arguments: [lyrics.serverKey, lyrics.songId])
            guard lyrics.source != "none", !lyrics.content.isEmpty else { return }
            // Index plain text (timestamps stripped) for deep search.
            let plain = LRCParser.plainText(from: lyrics.content)
            try db.execute(sql: """
                INSERT INTO lyrics_fts (server_key, song_id, title, artist, album, content)
                VALUES (?, ?, ?, ?, ?, ?)
                """, arguments: [lyrics.serverKey, lyrics.songId, lyrics.title, lyrics.artist,
                                 lyrics.album, plain])
        }
    }

    /// Rows used to build the on-device fuzzy lyrics index.
    func lyricsCorpus(serverKey: String) throws -> [CachedLyrics] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT * FROM lyrics
                WHERE server_key = ? AND source != 'none' AND content != ''
                """, arguments: [serverKey])
            return rows.map {
                CachedLyrics(serverKey: $0["server_key"], songId: $0["song_id"],
                             title: $0["title"], artist: $0["artist"], album: $0["album"],
                             synced: $0["synced"], content: $0["content"], source: $0["source"])
            }
        }
    }

    /// Legacy FTS5 prefix search — kept for diagnostics / fallback. Prefer
    /// `LyricsFuzzyIndex` for typo-tolerant lyrics lookup.
    func searchLyrics(serverKey: String, query: String, limit: Int = 40) throws -> [LyricsSearchMatch] {
        let tokens = query
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .map { "\"\($0)\"*" }
        guard !tokens.isEmpty else { return [] }
        let match = tokens.joined(separator: " ")

        return try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT song_id, title, artist, album,
                       snippet(lyrics_fts, 5, '', '', ' … ', 14) AS snip
                FROM lyrics_fts
                WHERE lyrics_fts MATCH ? AND server_key = ?
                ORDER BY bm25(lyrics_fts, 0, 2.0, 1.0, 0, 4.0)
                LIMIT ?
                """, arguments: [match, serverKey, limit])
            return rows.map {
                LyricsSearchMatch(songId: $0["song_id"], title: $0["title"],
                                  artist: $0["artist"], album: $0["album"], snippet: $0["snip"])
            }
        }
    }

    func lyricsCount(serverKey: String) throws -> Int {
        try pool.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM lyrics WHERE server_key = ? AND source != 'none'
                """, arguments: [serverKey]) ?? 0
        }
    }

    /// Drops on-device lyrics rows + FTS for a server (lyrics live on the
    /// companion / Navidrome, not the phone).
    func clearLyrics(serverKey: String) throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM lyrics WHERE server_key = ?",
                           arguments: [serverKey])
            try db.execute(sql: "DELETE FROM lyrics_fts WHERE server_key = ?",
                           arguments: [serverKey])
            try db.execute(sql: "DELETE FROM lyrics_index_state WHERE server_key = ?",
                           arguments: [serverKey])
        }
    }

    // MARK: - Downloads

    func upsertDownload(_ record: DownloadRecord) throws {
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO downloads (server_key, song_id, song_json, album_id, album_name,
                                       artist, state, rel_path, file_size, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (server_key, song_id) DO UPDATE SET
                    song_json = excluded.song_json, album_id = excluded.album_id,
                    album_name = excluded.album_name, artist = excluded.artist,
                    state = excluded.state, rel_path = excluded.rel_path,
                    file_size = excluded.file_size
                """, arguments: [record.serverKey, record.songId, record.songJSON, record.albumId,
                                 record.albumName, record.artist, record.state, record.relPath,
                                 record.fileSize, ISO8601DateFormatter().string(from: Date())])
        }
    }

    func setDownloadState(serverKey: String, songId: String, state: String,
                          relPath: String? = nil, fileSize: Int64? = nil) throws {
        try pool.write { db in
            try db.execute(sql: """
                UPDATE downloads SET state = ?,
                    rel_path = COALESCE(?, rel_path),
                    file_size = COALESCE(?, file_size)
                WHERE server_key = ? AND song_id = ?
                """, arguments: [state, relPath, fileSize, serverKey, songId])
        }
    }

    func downloadRecords(serverKey: String) throws -> [DownloadRecord] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT * FROM downloads WHERE server_key = ? ORDER BY album_name, song_id
                """, arguments: [serverKey])
            return rows.map {
                DownloadRecord(serverKey: $0["server_key"], songId: $0["song_id"],
                               songJSON: $0["song_json"], albumId: $0["album_id"],
                               albumName: $0["album_name"], artist: $0["artist"],
                               state: $0["state"], relPath: $0["rel_path"], fileSize: $0["file_size"])
            }
        }
    }

    func deleteDownload(serverKey: String, songId: String) throws {
        try pool.write { db in
            // Explicit membership cleanup (FK cascade also applies when enabled).
            try db.execute(sql: """
                DELETE FROM download_playlists WHERE server_key = ? AND song_id = ?
                """, arguments: [serverKey, songId])
            try db.execute(sql: "DELETE FROM downloads WHERE server_key = ? AND song_id = ?",
                           arguments: [serverKey, songId])
        }
    }

    // MARK: - Download playlist membership

    func upsertDownloadPlaylistMembership(_ membership: DownloadPlaylistMembership) throws {
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO download_playlists (server_key, song_id, playlist_id, playlist_name)
                VALUES (?, ?, ?, ?)
                ON CONFLICT (server_key, song_id, playlist_id) DO UPDATE SET
                    playlist_name = excluded.playlist_name
                """, arguments: [membership.serverKey, membership.songId,
                                 membership.playlistId, membership.playlistName])
        }
    }

    /// Forget that songs were downloaded as part of `playlistId` (files untouched).
    func deleteDownloadPlaylistMemberships(serverKey: String, playlistId: String) throws {
        try pool.write { db in
            try db.execute(sql: """
                DELETE FROM download_playlists WHERE server_key = ? AND playlist_id = ?
                """, arguments: [serverKey, playlistId])
        }
    }

    func downloadPlaylistMemberships(serverKey: String) throws -> [DownloadPlaylistMembership] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT * FROM download_playlists WHERE server_key = ?
                ORDER BY playlist_name, song_id
                """, arguments: [serverKey])
            return rows.map {
                DownloadPlaylistMembership(
                    serverKey: $0["server_key"], songId: $0["song_id"],
                    playlistId: $0["playlist_id"], playlistName: $0["playlist_name"])
            }
        }
    }

    // MARK: - Rotation overrides

    func rotationOverride(userKey: String, songId: String) throws -> String? {
        try pool.read { db in
            try String.fetchOne(db, sql: """
                SELECT kind FROM rotation_overrides WHERE user_key = ? AND song_id = ?
                """, arguments: [userKey, songId])
        }
    }

    func setRotationOverride(userKey: String, songId: String, kind: String) throws {
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO rotation_overrides (user_key, song_id, kind) VALUES (?, ?, ?)
                ON CONFLICT (user_key, song_id) DO UPDATE SET kind = excluded.kind
                """, arguments: [userKey, songId, kind])
        }
    }

    func clearRotationOverride(userKey: String, songId: String) throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM rotation_overrides WHERE user_key = ? AND song_id = ?",
                           arguments: [userKey, songId])
        }
    }

    // MARK: - Taste signals (skips + Tune Your Taste)

    /// Keeps the newest 600 skips per listener; older ones have faded anyway.
    func recordTasteSkip(userKey: String, song: Song, genre: String?, at: TimeInterval) throws {
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO taste_skips (user_key, song_id, artist_id, artist_name, genre, skipped_at)
                VALUES (?, ?, ?, ?, ?, ?)
                """, arguments: [userKey, song.id, song.artistId, song.artist, genre, at])
            try db.execute(sql: """
                DELETE FROM taste_skips WHERE user_key = ? AND rowid NOT IN (
                    SELECT rowid FROM taste_skips WHERE user_key = ?
                    ORDER BY skipped_at DESC LIMIT 600)
                """, arguments: [userKey, userKey])
        }
    }

    func tasteSkips(userKey: String) throws -> [TasteSkipRow] {
        try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT song_id, artist_id, artist_name, genre, skipped_at
                FROM taste_skips WHERE user_key = ? ORDER BY skipped_at ASC
                """, arguments: [userKey])
            .map { row in
                TasteSkipRow(
                    songId: row["song_id"], artistId: row["artist_id"],
                    artistName: row["artist_name"], genre: row["genre"],
                    skippedAt: row["skipped_at"])
            }
        }
    }

    /// Skips from another device; ones already here (same song, same
    /// second) are left alone.
    func insertTasteSkips(userKey: String, rows: [TasteSkipRow]) throws {
        guard !rows.isEmpty else { return }
        try pool.write { db in
            for row in rows {
                try db.execute(sql: """
                    INSERT INTO taste_skips (user_key, song_id, artist_id, artist_name, genre, skipped_at)
                    SELECT ?, ?, ?, ?, ?, ?
                    WHERE NOT EXISTS (
                        SELECT 1 FROM taste_skips
                        WHERE user_key = ? AND song_id = ? AND CAST(skipped_at AS INTEGER) = ?)
                    """, arguments: [
                        userKey, row.songId, row.artistId, row.artistName, row.genre, row.skippedAt,
                        userKey, row.songId, Int(row.skippedAt),
                    ])
            }
        }
    }

    /// Drops skips made at or before `time` (a clear on another device).
    func deleteTasteSkips(userKey: String, through time: TimeInterval) throws {
        try pool.write { db in
            try db.execute(
                sql: "DELETE FROM taste_skips WHERE user_key = ? AND skipped_at <= ?",
                arguments: [userKey, time])
        }
    }

    func clearTasteSkips(userKey: String) throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM taste_skips WHERE user_key = ?", arguments: [userKey])
        }
    }

    func tasteTuning(userKey: String) throws -> [TasteTuningRow] {
        try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT kind, key, name, value, updated_at
                FROM taste_tuning WHERE user_key = ?
                """, arguments: [userKey])
            .compactMap { row in
                guard let kind = TasteTuningRow.Kind(rawValue: row["kind"]) else { return nil }
                return TasteTuningRow(
                    kind: kind, key: row["key"], name: row["name"],
                    value: row["value"], updatedAt: row["updated_at"])
            }
        }
    }

    /// Replaces this listener's picks. Unchanged rows keep their date, so a
    /// "more" doesn't get re-counted as fresh every time the screen is saved.
    func replaceTasteTuning(userKey: String, rows: [TasteTuningRow]) throws {
        try pool.write { db in
            let existing = try Row.fetchAll(db, sql: """
                SELECT kind, key, value, updated_at FROM taste_tuning WHERE user_key = ?
                """, arguments: [userKey])
            var kept: [String: (value: Int, at: Double)] = [:]
            for row in existing {
                let kind: String = row["kind"]
                let key: String = row["key"]
                kept[kind + "|" + key] = (row["value"], row["updated_at"])
            }
            try db.execute(sql: "DELETE FROM taste_tuning WHERE user_key = ?", arguments: [userKey])
            for row in rows where row.value != 0 {
                let previous = kept[row.kind.rawValue + "|" + row.key]
                let at = previous?.value == row.value ? previous!.at : row.updatedAt
                try db.execute(sql: """
                    INSERT INTO taste_tuning (user_key, kind, key, name, value, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """, arguments: [userKey, row.kind.rawValue, row.key, row.name, row.value, at])
            }
        }
    }

    // MARK: - Play history

    /// Records a play and retains at most the newest 2000 rows for the user.
    func recordPlay(userKey: String, song: Song, context: PlaybackContext? = nil) throws {
        let json = (try? JSONEncoder().encode(song))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let playedAt = Date().timeIntervalSince1970
        let kind: String?
        let contextId: String?
        let label: String?
        switch context?.kind {
        case .playlist(let id):
            kind = "playlist"
            contextId = id
            label = context?.label
        case .album(let id):
            kind = "album"
            contextId = id.isEmpty ? song.albumId : id
            label = context?.label ?? song.album
        case .artist(let id):
            kind = "artist"
            contextId = id.isEmpty ? (song.artistId ?? context?.label) : id
            label = context?.label
        case .genre:
            kind = "genre"
            contextId = context?.label
            label = context?.label
        case .search:
            kind = "search"
            contextId = nil
            label = context?.label
        case .mix:
            kind = "mix"
            // Stable key so "Chill" / "5 Stars" collapse across many tracks.
            contextId = context?.label
            label = context?.label
        case .outOfRotation:
            kind = "outOfRotation"
            contextId = "outOfRotation"
            label = context?.label ?? RotationManager.playlistName
        case .podcast(let showID):
            kind = "podcast"
            contextId = showID
            label = context?.label
        case .none:
            kind = nil
            contextId = nil
            label = nil
        }
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO play_history
                    (user_key, song_id, played_at, song_json, context_kind, context_id, context_label)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, arguments: [userKey, song.id, playedAt, json, kind, contextId, label])
            try db.execute(sql: """
                DELETE FROM play_history
                WHERE user_key = ?
                  AND rowid NOT IN (
                    SELECT rowid FROM play_history
                    WHERE user_key = ?
                    ORDER BY played_at DESC
                    LIMIT 2000
                  )
                """, arguments: [userKey, userKey])
        }
    }

    /// Aggregate listening stats from retained `play_history` for a user.
    func listeningStats(
        userKey: String,
        period: ListeningStatsPeriod = .allTime,
        topLimit: Int = 5
    ) throws -> ListeningStats {
        let cutoff = period.cutoff()?.timeIntervalSince1970
        let plays: [(playedAt: TimeInterval, song: Song)] = try pool.read { db in
            let rows: [Row]
            if let cutoff {
                rows = try Row.fetchAll(db, sql: """
                    SELECT played_at, song_json FROM play_history
                    WHERE user_key = ? AND played_at >= ?
                    ORDER BY played_at DESC
                    """, arguments: [userKey, cutoff])
            } else {
                rows = try Row.fetchAll(db, sql: """
                    SELECT played_at, song_json FROM play_history
                    WHERE user_key = ?
                    ORDER BY played_at DESC
                    """, arguments: [userKey])
            }
            return rows.compactMap { row -> (playedAt: TimeInterval, song: Song)? in
                let playedAt: Double = row["played_at"]
                let json: String = row["song_json"]
                guard let data = json.data(using: .utf8),
                      let song = try? JSONDecoder().decode(Song.self, from: data) else { return nil }
                return (playedAt, song)
            }
        }
        return ListeningStats.aggregate(plays: plays, topLimit: topLimit, period: period)
    }

    /// Most-recent-first plays, unique by `song_id` (keeps the newest row).
    func recentPlays(userKey: String, limit: Int = 50) throws -> [Song] {
        try recentPlayEntries(userKey: userKey, limit: limit).compactMap {
            if case .song(let song) = $0 { return song }
            return nil
        }
    }

    /// Home “Recently played” rail.
    ///
    /// - Playlists / albums / vibes / genres / artists collapse to one card.
    /// - Individual songs only when the play came from search (or no context).
    /// - Silent Autoplay extensions are omitted — the user didn’t pick them.
    func recentPlayEntries(userKey: String, limit: Int = 40) throws -> [RecentPlayEntry] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT song_id, song_json, context_kind, context_id, context_label
                FROM play_history
                WHERE user_key = ?
                ORDER BY played_at DESC
                LIMIT 500
                """, arguments: [userKey])

            var entries: [RecentPlayEntry] = []
            var seen = Set<String>()

            for row in rows {
                let json: String = row["song_json"]
                guard let data = json.data(using: .utf8),
                      let song = try? JSONDecoder().decode(Song.self, from: data) else { continue }

                let kind: String? = row["context_kind"]
                let contextId: String? = row["context_id"]
                let label: String? = row["context_label"]
                let name = (label?.isEmpty == false) ? label! : nil

                // Infinite Shuffle refill — not a user-chosen source.
                if kind == "mix", (name == "Autoplay" || name == "Recently played") {
                    continue
                }

                let entry: RecentPlayEntry?
                switch kind {
                case "playlist":
                    guard let playlistId = contextId, !playlistId.isEmpty else { entry = nil; break }
                    entry = .playlist(
                        id: playlistId,
                        name: name ?? "Playlist",
                        coverSong: song)

                case "album":
                    guard let albumId = contextId ?? song.albumId, !albumId.isEmpty else {
                        // No album id — fall back to the track.
                        entry = .song(song)
                        break
                    }
                    entry = .album(
                        id: albumId,
                        name: name ?? song.album ?? "Album",
                        coverSong: song)

                case "mix", "genre", "artist", "outOfRotation":
                    let key = (contextId?.isEmpty == false ? contextId! : nil)
                        ?? name
                        ?? kind
                        ?? "mix"
                    let subtitle: String = {
                        switch kind {
                        case "genre": return "Genre"
                        case "artist": return "Artist"
                        case "outOfRotation": return "Playlist"
                        default:
                            if (name ?? key).hasPrefix("Daily Mix") { return "Daily Mix" }
                            return "Mix"
                        }
                    }()
                    entry = .mix(
                        key: "\(kind ?? "mix"):\(key)",
                        name: name ?? key,
                        coverSong: song,
                        subtitle: subtitle)

                case "search", .none:
                    // Explicit track pick (search) or legacy rows without context.
                    entry = .song(song)

                default:
                    entry = .song(song)
                }

                guard let entry else { continue }
                guard seen.insert(entry.id).inserted else { continue }
                entries.append(entry)
                if entries.count >= limit { break }
            }
            return entries
        }
    }

    /// Drop Continue / history cards for a playlist the user deleted.
    func deletePlaylistHistory(userKey: String, playlistID: String) throws {
        guard !playlistID.isEmpty else { return }
        try pool.write { db in
            try db.execute(sql: """
                DELETE FROM play_history
                WHERE user_key = ?
                  AND context_kind = 'playlist'
                  AND context_id = ?
                """, arguments: [userKey, playlistID])
        }
    }

    /// Song IDs played within the given lookback window (default 72 hours).
    func recentPlayIDs(userKey: String, withinHours: Double = 72) throws -> Set<String> {
        Set(try recentPlayIDsOrdered(userKey: userKey, withinHours: withinHours))
    }

    /// Most recently played first — used so Daily Mix exclude lists prioritize
    /// fresh plays when capped by URL length.
    func recentPlayIDsOrdered(userKey: String,
                              withinHours: Double = 72,
                              limit: Int = 500) throws -> [String] {
        let cutoff = Date().timeIntervalSince1970 - withinHours * 3600
        return try pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT song_id FROM play_history
                WHERE user_key = ? AND played_at >= ?
                GROUP BY song_id
                ORDER BY MAX(played_at) DESC
                LIMIT ?
                """, arguments: [userKey, cutoff, limit])
        }
    }

    /// Plays per song, newest first. Repeats raise confidence; `lastPlayed` is
    /// when that confidence should sit on the decay curve.
    func playHistoryWeights(
        userKey: String,
        limit: Int = 800
    ) throws -> [(song: Song, plays: Int, lastPlayed: TimeInterval)] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT p.song_json AS song_json,
                       c.plays AS plays,
                       c.last_played AS last_played
                FROM play_history p
                JOIN (
                    SELECT song_id, COUNT(*) AS plays, MAX(played_at) AS last_played
                    FROM play_history
                    WHERE user_key = ?
                    GROUP BY song_id
                    ORDER BY last_played DESC
                    LIMIT ?
                ) c ON c.song_id = p.song_id AND c.last_played = p.played_at
                WHERE p.user_key = ?
                GROUP BY p.song_id
                ORDER BY c.last_played DESC
                """, arguments: [userKey, limit, userKey])
            return rows.compactMap { row -> (Song, Int, TimeInterval)? in
                let json: String = row["song_json"]
                let plays64: Int64 = row["plays"]
                let lastPlayed: TimeInterval = row["last_played"]
                guard let data = json.data(using: .utf8),
                      let song = try? JSONDecoder().decode(Song.self, from: data) else { return nil }
                return (song, Int(plays64), lastPlayed)
            }
        }
    }

    /// Unique songs from play history with their most recent `played_at` (seconds since 1970).
    /// Used by Smart Playlists to apply recency rules against local listening history.
    func playHistorySongs(userKey: String, limit: Int = 2000) throws -> [(song: Song, playedAt: TimeInterval)] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT song_id, song_json, MAX(played_at) AS last_played
                FROM play_history
                WHERE user_key = ?
                GROUP BY song_id
                ORDER BY last_played DESC
                LIMIT ?
                """, arguments: [userKey, limit])
            return rows.compactMap { row -> (Song, TimeInterval)? in
                let json: String = row["song_json"]
                let playedAt: TimeInterval = row["last_played"]
                guard let data = json.data(using: .utf8),
                      let song = try? JSONDecoder().decode(Song.self, from: data) else { return nil }
                return (song, playedAt)
            }
        }
    }

    /// Unique songs from play history, newest first, with how often each was
    /// started and how many of those starts the listener picked themselves
    /// (anything but a mix: an album, playlist, artist or search). Vibe Tuner
    /// seeds from these.
    func playHistoryTaste(userKey: String, limit: Int = 400) throws -> [PlayHistoryTasteRow] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT song_id, song_json, MAX(played_at) AS last_played, COUNT(*) AS plays,
                       SUM(CASE WHEN context_kind = 'mix' THEN 0 ELSE 1 END) AS chosen
                FROM play_history
                WHERE user_key = ?
                GROUP BY song_id
                ORDER BY last_played DESC
                LIMIT ?
                """, arguments: [userKey, limit])
            return rows.compactMap { row -> PlayHistoryTasteRow? in
                let json: String = row["song_json"]
                guard let data = json.data(using: .utf8),
                      let song = try? JSONDecoder().decode(Song.self, from: data) else { return nil }
                return PlayHistoryTasteRow(
                    song: song,
                    lastPlayed: row["last_played"],
                    plays: row["plays"],
                    chosen: row["chosen"])
            }
        }
    }

    /// Plays per artist and album in this listener's retained history, for
    /// Home's "Your favorite artists". Previews and podcast episodes don't count.
    func playHistoryArtistAlbums(userKey: String) throws -> [FavoriteArtists.Plays] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT json_extract(song_json, '$.artistId') AS artist_id,
                       json_extract(song_json, '$.artist') AS artist,
                       json_extract(song_json, '$.albumId') AS album_id,
                       MAX(json_extract(song_json, '$.album')) AS album,
                       MAX(json_extract(song_json, '$.genre')) AS genre,
                       MAX(json_extract(song_json, '$.coverArt')) AS cover,
                       COUNT(*) AS plays
                FROM play_history
                WHERE user_key = ?
                  AND COALESCE(context_kind, '') != 'podcast'
                  AND json_extract(song_json, '$.preview') IS NULL
                GROUP BY artist_id, artist, album_id
                """, arguments: [userKey])
            return rows.map { row in
                FavoriteArtists.Plays(
                    artistId: row["artist_id"],
                    artist: row["artist"],
                    albumId: row["album_id"],
                    album: row["album"],
                    genre: row["genre"],
                    cover: row["cover"],
                    count: row["plays"])
            }
        }
    }

    /// Unique songs started from mixes with one of these queue labels since
    /// `since` (seconds since 1970), newest first. Vibe Tuner's "played here
    /// before" pool.
    func mixPlayHistorySongs(
        userKey: String,
        labels: [String],
        since: TimeInterval,
        limit: Int = 300
    ) throws -> [Song] {
        guard !labels.isEmpty else { return [] }
        var values: [(any DatabaseValueConvertible)?] = [userKey]
        values += labels.map { $0 }
        values.append(since)
        values.append(limit)
        return try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT song_id, song_json, MAX(played_at) AS last_played
                FROM play_history
                WHERE user_key = ?
                  AND context_kind = 'mix'
                  AND context_label IN (\(databaseQuestionMarks(count: labels.count)))
                  AND played_at >= ?
                GROUP BY song_id
                ORDER BY last_played DESC
                LIMIT ?
                """, arguments: StatementArguments(values))
            return rows.compactMap { row -> Song? in
                let json: String = row["song_json"]
                guard let data = json.data(using: .utf8) else { return nil }
                return try? JSONDecoder().decode(Song.self, from: data)
            }
        }
    }

    // MARK: - Song ratings (local index for Rated collections)

    func upsertSongRating(userKey: String, song: Song, rating: Int) throws {
        let clamped = min(5, max(0, rating))
        if clamped == 0 {
            try clearSongRating(userKey: userKey, songId: song.id)
            return
        }
        let json = (try? JSONEncoder().encode(song))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let updatedAt = Date().timeIntervalSince1970
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO song_ratings (user_key, song_id, rating, song_json, updated_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT (user_key, song_id) DO UPDATE SET
                    rating = excluded.rating,
                    song_json = excluded.song_json,
                    updated_at = excluded.updated_at
                """, arguments: [userKey, song.id, clamped, json, updatedAt])
        }
    }

    /// Batch upsert in a single transaction — used by catalog / search ingest.
    func upsertSongRatings(userKey: String, songs: [(song: Song, rating: Int)]) throws {
        guard !songs.isEmpty else { return }
        let encoder = JSONEncoder()
        let updatedAt = Date().timeIntervalSince1970
        try pool.write { db in
            for entry in songs {
                let clamped = min(5, max(0, entry.rating))
                guard clamped > 0 else { continue }
                let json = (try? encoder.encode(entry.song))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                try db.execute(sql: """
                    INSERT INTO song_ratings (user_key, song_id, rating, song_json, updated_at)
                    VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT (user_key, song_id) DO UPDATE SET
                        rating = excluded.rating,
                        song_json = excluded.song_json,
                        updated_at = excluded.updated_at
                    """, arguments: [userKey, entry.song.id, clamped, json, updatedAt])
            }
        }
    }

    func clearSongRating(userKey: String, songId: String) throws {
        try pool.write { db in
            try db.execute(sql: """
                DELETE FROM song_ratings WHERE user_key = ? AND song_id = ?
                """, arguments: [userKey, songId])
        }
    }

    /// All locally indexed ratings for a user (song_id → rating).
    func allSongRatings(userKey: String) throws -> [String: Int] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT song_id, rating FROM song_ratings WHERE user_key = ?
                """, arguments: [userKey])
            var map: [String: Int] = [:]
            for row in rows {
                let id: String = row["song_id"]
                let rating: Int = row["rating"]
                map[id] = rating
            }
            return map
        }
    }

    /// Songs with rating ≥ minRating, highest first.
    func ratedSongs(userKey: String, minRating: Int, limit: Int = 500) throws -> [Song] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT song_json, rating FROM song_ratings
                WHERE user_key = ? AND rating >= ?
                ORDER BY rating DESC, updated_at DESC
                LIMIT ?
                """, arguments: [userKey, minRating, limit])
            return rows.compactMap { row -> Song? in
                let json: String = row["song_json"]
                guard let data = json.data(using: .utf8),
                      var song = try? JSONDecoder().decode(Song.self, from: data) else { return nil }
                let rating: Int = row["rating"]
                song.userRating = rating
                return song
            }
        }
    }

    /// Albums ranked by average of locally indexed track ratings.
    func topRatedAlbumsFromSongs(userKey: String, limit: Int = 80) throws -> [Album] {
        let songs = try ratedSongs(userKey: userKey, minRating: 1, limit: 2000)
        var buckets: [String: (name: String, artist: String?, cover: String?, sum: Int, count: Int)] = [:]
        for song in songs {
            guard let albumId = song.albumId, !albumId.isEmpty else { continue }
            let rating = song.userRating ?? 0
            guard rating > 0 else { continue }
            var bucket = buckets[albumId] ?? (
                name: song.album ?? "Album",
                artist: song.displayArtist,
                cover: song.coverArt,
                sum: 0,
                count: 0
            )
            if bucket.name.isEmpty { bucket.name = song.album ?? "Album" }
            if bucket.cover == nil { bucket.cover = song.coverArt }
            bucket.sum += rating
            bucket.count += 1
            buckets[albumId] = bucket
        }
        return buckets
            .map { id, b -> (Album, Double) in
                let avg = Double(b.sum) / Double(max(b.count, 1))
                var album = Album(
                    id: id,
                    name: b.name,
                    artist: b.artist,
                    artistId: nil,
                    coverArt: b.cover,
                    songCount: b.count,
                    duration: nil,
                    playCount: nil,
                    created: nil,
                    year: nil,
                    genre: nil,
                    userRating: Int(avg.rounded())
                )
                return (album, avg)
            }
            .sorted {
                if $0.1 != $1.1 { return $0.1 > $1.1 }
                return $0.0.name.localizedCaseInsensitiveCompare($1.0.name) == .orderedAscending
            }
            .prefix(limit)
            .map(\.0)
    }

    // MARK: - Lyrics indexer progress

    func lyricsIndexOffset(serverKey: String) throws -> Int {
        try pool.read { db in
            try Int.fetchOne(db, sql: """
                SELECT album_offset FROM lyrics_index_state WHERE server_key = ?
                """, arguments: [serverKey]) ?? 0
        }
    }

    func setLyricsIndexOffset(serverKey: String, offset: Int) throws {
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO lyrics_index_state (server_key, album_offset, updated_at) VALUES (?, ?, ?)
                ON CONFLICT (server_key) DO UPDATE SET
                    album_offset = excluded.album_offset, updated_at = excluded.updated_at
                """, arguments: [serverKey, offset, ISO8601DateFormatter().string(from: Date())])
        }
    }

    // MARK: - Artist images (Spotify)

    func artistImageURL(serverKey: String, artistId: String) throws -> String? {
        try pool.read { db in
            try String.fetchOne(db, sql: """
                SELECT image_url FROM artist_images WHERE server_key = ? AND artist_id = ?
                """, arguments: [serverKey, artistId])
        }
    }

    func storeArtistImage(serverKey: String, artistId: String, artistName: String, imageURL: String) throws {
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO artist_images (server_key, artist_id, artist_name, image_url, updated_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(server_key, artist_id) DO UPDATE SET
                    artist_name = excluded.artist_name,
                    image_url = excluded.image_url,
                    updated_at = excluded.updated_at
                """, arguments: [
                serverKey, artistId, artistName, imageURL,
                ISO8601DateFormatter().string(from: Date()),
            ])
        }
    }

    // MARK: - Host-alias identity migration

    func downloadCount(serverKey: String) throws -> Int {
        try pool.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM downloads WHERE server_key = ?
                """, arguments: [serverKey]) ?? 0
        }
    }

    func distinctDownloadServerKeys() throws -> [String] {
        try pool.read { db in
            try String.fetchAll(db, sql: "SELECT DISTINCT server_key FROM downloads")
        }
    }

    func distinctPlayHistoryUserKeys() throws -> [String] {
        try pool.read { db in
            try String.fetchAll(db, sql: "SELECT DISTINCT user_key FROM play_history")
        }
    }

    func distinctSongRatingUserKeys() throws -> [String] {
        try pool.read { db in
            try String.fetchAll(db, sql: "SELECT DISTINCT user_key FROM song_ratings")
        }
    }

    /// Move download / lyrics / library rows from one host alias to another.
    /// Skips song_ids that already exist under `to` (keeps the newer identity).
    func rekeyServerScopedData(from: String, to: String) throws {
        guard from != to else { return }
        try pool.write { db in
            try db.execute(sql: """
                UPDATE downloads SET server_key = ?
                WHERE server_key = ?
                  AND song_id NOT IN (SELECT song_id FROM downloads WHERE server_key = ?)
                """, arguments: [to, from, to])
            try db.execute(sql: """
                UPDATE download_playlists SET server_key = ?
                WHERE server_key = ?
                  AND NOT EXISTS (
                    SELECT 1 FROM download_playlists d
                    WHERE d.server_key = ? AND d.song_id = download_playlists.song_id
                      AND d.playlist_id = download_playlists.playlist_id)
                """, arguments: [to, from, to])
            try db.execute(sql: """
                UPDATE lyrics SET server_key = ?
                WHERE server_key = ?
                  AND song_id NOT IN (SELECT song_id FROM lyrics WHERE server_key = ?)
                """, arguments: [to, from, to])
            try db.execute(sql: """
                UPDATE artist_images SET server_key = ?
                WHERE server_key = ?
                  AND artist_id NOT IN (SELECT artist_id FROM artist_images WHERE server_key = ?)
                """, arguments: [to, from, to])
            try db.execute(sql: """
                UPDATE library_songs SET server_key = ?
                WHERE server_key = ?
                  AND id NOT IN (SELECT id FROM library_songs WHERE server_key = ?)
                """, arguments: [to, from, to])
            try db.execute(sql: """
                UPDATE library_albums SET server_key = ?
                WHERE server_key = ?
                  AND id NOT IN (SELECT id FROM library_albums WHERE server_key = ?)
                """, arguments: [to, from, to])
            try db.execute(sql: """
                UPDATE library_artists SET server_key = ?
                WHERE server_key = ?
                  AND id NOT IN (SELECT id FROM library_artists WHERE server_key = ?)
                """, arguments: [to, from, to])
            // Drop leftovers under the old alias so the next login doesn't double-count.
            // FTS rows are deleted (not updated) — indexer rebuilds under the new key.
            try db.execute(sql: "DELETE FROM download_playlists WHERE server_key = ?", arguments: [from])
            try db.execute(sql: "DELETE FROM downloads WHERE server_key = ?", arguments: [from])
            try db.execute(sql: "DELETE FROM lyrics_fts WHERE server_key = ?", arguments: [from])
            try db.execute(sql: "DELETE FROM lyrics WHERE server_key = ?", arguments: [from])
            try db.execute(sql: "DELETE FROM artist_images WHERE server_key = ?", arguments: [from])
            try db.execute(sql: "DELETE FROM lyrics_index_state WHERE server_key = ?", arguments: [from])
            try db.execute(sql: """
                UPDATE library_sync SET server_key = ?
                WHERE server_key = ?
                  AND kind NOT IN (SELECT kind FROM library_sync WHERE server_key = ?)
                """, arguments: [to, from, to])
            try db.execute(sql: """
                UPDATE library_corpus_meta SET server_key = ?
                WHERE server_key = ?
                  AND NOT EXISTS (
                    SELECT 1 FROM library_corpus_meta WHERE server_key = ?)
                """, arguments: [to, from, to])
            try db.execute(sql: "DELETE FROM library_songs WHERE server_key = ?", arguments: [from])
            try db.execute(sql: "DELETE FROM library_albums WHERE server_key = ?", arguments: [from])
            try db.execute(sql: "DELETE FROM library_artists WHERE server_key = ?", arguments: [from])
            try db.execute(sql: "DELETE FROM library_sync WHERE server_key = ?", arguments: [from])
            try db.execute(sql: "DELETE FROM library_corpus_meta WHERE server_key = ?", arguments: [from])
        }
    }

    /// Move play history / ratings / rotation onto the active userKey alias.
    func rekeyUserScopedData(from: String, to: String) throws {
        guard from != to else { return }
        try pool.write { db in
            try db.execute(sql: """
                UPDATE play_history SET user_key = ? WHERE user_key = ?
                """, arguments: [to, from])
            try db.execute(sql: """
                UPDATE song_ratings SET user_key = ?
                WHERE user_key = ?
                  AND song_id NOT IN (SELECT song_id FROM song_ratings WHERE user_key = ?)
                """, arguments: [to, from, to])
            try db.execute(sql: """
                UPDATE rotation_overrides SET user_key = ?
                WHERE user_key = ?
                  AND song_id NOT IN (SELECT song_id FROM rotation_overrides WHERE user_key = ?)
                """, arguments: [to, from, to])
            try db.execute(sql: "DELETE FROM song_ratings WHERE user_key = ?", arguments: [from])
            try db.execute(sql: "DELETE FROM rotation_overrides WHERE user_key = ?", arguments: [from])
        }
    }
}

struct PlayHistoryTasteRow: Sendable {
    var song: Song
    var lastPlayed: TimeInterval
    /// Times this song was started.
    var plays: Int
    /// Starts the listener picked (not from a mix).
    var chosen: Int
}

struct TasteSkipRow: Sendable {
    let songId: String
    let artistId: String?
    let artistName: String?
    let genre: String?
    let skippedAt: TimeInterval
}

struct TasteTuningRow: Sendable, Equatable {
    enum Kind: String, Sendable { case artist, genre }
    let kind: Kind
    /// Artist id, or normalized genre name.
    let key: String
    /// Display name, kept so the tune screen and the profile can show it offline.
    let name: String?
    /// +1 more, -1 less.
    let value: Int
    let updatedAt: TimeInterval
}
