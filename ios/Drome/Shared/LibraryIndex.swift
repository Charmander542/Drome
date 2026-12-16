import Foundation
import GRDB

/// One A–Z bucket shown in the library lists. The view never holds the full
/// catalog — only the letter(s) currently on screen, loaded from SQLite.
struct LibraryLetterSection<Item: Identifiable>: Identifiable {
    var id: String { letter }
    var letter: String
    var items: [Item]
}

enum LibraryIndexKind: String {
    case songs, albums, artists
}

/// Fast local library index (play:sub-style).
///
/// Network pages are upserted into SQLite; SwiftUI only queries one letter at
/// a time. That keeps memory and ForEach identity flat as the collection grows.
struct LibraryIndex: Sendable {
    let database: AppDatabase

    private static func encode<T: Encodable>(_ value: T) -> String {
        (try? JSONEncoder().encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ raw: String) -> T? {
        raw.data(using: .utf8).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    func replaceSongs(_ songs: [Song], serverKey: String, isComplete: Bool) throws {
        try database.upsertLibraryJSON(
            kind: .songs, serverKey: serverKey, replace: true, isComplete: isComplete,
            rows: Self.songRows(songs))
    }

    func appendSongs(_ songs: [Song], serverKey: String, isComplete: Bool) throws {
        try database.upsertLibraryJSON(
            kind: .songs, serverKey: serverKey, replace: false, isComplete: isComplete,
            rows: Self.songRows(songs))
    }

    func songs(serverKey: String, letter: String) throws -> [Song] {
        try database.libraryJSON(kind: .songs, serverKey: serverKey, letter: letter)
            .compactMap { Self.decode(Song.self, $0) }
    }

    func songs(serverKey: String, startingAt id: String, limit: Int) throws -> [Song] {
        try database.libraryJSON(kind: .songs, serverKey: serverKey, startingAt: id, limit: limit)
            .compactMap { Self.decode(Song.self, $0) }
    }

    func song(serverKey: String, id: String) throws -> Song? {
        try database.libraryJSON(kind: .songs, serverKey: serverKey, id: id)
            .flatMap { Self.decode(Song.self, $0) }
    }

    /// How many songs the index holds (the Arcade's Daily picks positions).
    func gameSongCount(serverKey: String) throws -> Int {
        try database.pool.read { db in
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM library_songs WHERE server_key = ?",
                arguments: [serverKey]) ?? 0
        }
    }

    /// Songs at stable positions (ordered by id): the same positions give the
    /// same songs on every phone with a complete index, so everyone on a
    /// server plays the same Daily. Call off the main thread.
    func gameSongs(serverKey: String, positions: [Int]) throws -> [Song] {
        try database.pool.read { db in
            var songs: [Song] = []
            for position in positions {
                guard let json = try String.fetchOne(
                    db,
                    sql: "SELECT song_json FROM library_songs WHERE server_key = ? ORDER BY id LIMIT 1 OFFSET ?",
                    arguments: [serverKey, position]),
                    let song = Self.decode(Song.self, json)
                else { continue }
                songs.append(song)
            }
            return songs
        }
    }

    /// Every indexed track that belongs to this artist (primary or credit).
    ///
    /// SQLite first keeps the rows whose stored JSON mentions the artist's id
    /// or name, so an artist page decodes a few dozen songs rather than the
    /// whole library. `ArtistCatalog.belongs` then has the final say.
    func songs(matchingArtistId artistId: String, name: String, serverKey: String) throws -> [Song] {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return [] }
        let id = artistId.trimmingCharacters(in: .whitespacesAndNewlines)
        let jsons = try database.librarySongJSON(
            serverKey: serverKey,
            mentioning: id.isEmpty ? nil : Self.jsonFragment(id),
            names: Self.nameNeedles(name))
        let decoder = JSONDecoder()
        return jsons.compactMap { raw in
            raw.data(using: .utf8).flatMap { try? decoder.decode(Song.self, from: $0) }
        }.filter {
            ArtistCatalog.belongs($0, artistId: id, artistName: name)
        }
    }

    /// Every indexed track on these albums, whoever it credits.
    func songs(inAlbums albumIDs: [String], serverKey: String) throws -> [Song] {
        let wanted = Set(albumIDs.filter { !$0.isEmpty })
        guard !wanted.isEmpty else { return [] }
        let jsons = try database.librarySongJSON(serverKey: serverKey, albumIDs: Array(wanted))
        let decoder = JSONDecoder()
        return jsons.compactMap { raw in
            raw.data(using: .utf8).flatMap { try? decoder.decode(Song.self, from: $0) }
        }.filter { $0.albumId.map(wanted.contains) ?? false }
    }

    /// `text` as the encoder wrote it inside the stored JSON (quotes,
    /// backslashes and "/" escaped), without the surrounding quotes.
    static func jsonFragment(_ text: String) -> String {
        let quoted = encode(text)
        guard quoted.count >= 2, quoted.hasPrefix("\""), quoted.hasSuffix("\"") else { return text }
        return String(quoted.dropFirst().dropLast())
    }

    /// The artist's name as it may sit in a row's JSON, for SQLite's `lower()`
    /// (which folds only A–Z): the name, plus its all-lower and all-upper
    /// spellings so "BJÖRK" still finds "Björk".
    static func nameNeedles(_ name: String) -> [String] {
        var seen = Set<String>()
        return [name, name.lowercased(), name.uppercased()]
            .map { asciiLowercased(jsonFragment($0)) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// Lowercases A–Z only, the way SQLite's `lower()` does.
    static func asciiLowercased(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            (65...90).contains(scalar.value) ? Unicode.Scalar(scalar.value + 32)! : scalar
        }))
    }

    // MARK: - Albums

    func replaceAlbums(_ albums: [Album], serverKey: String, isComplete: Bool) throws {
        try database.upsertLibraryJSON(
            kind: .albums, serverKey: serverKey, replace: true, isComplete: isComplete,
            rows: Self.albumRows(albums))
    }

    func appendAlbums(_ albums: [Album], serverKey: String, isComplete: Bool) throws {
        try database.upsertLibraryJSON(
            kind: .albums, serverKey: serverKey, replace: false, isComplete: isComplete,
            rows: Self.albumRows(albums))
    }

    func albums(serverKey: String, letter: String) throws -> [Album] {
        try database.libraryJSON(kind: .albums, serverKey: serverKey, letter: letter)
            .compactMap { Self.decode(Album.self, $0) }
    }

    // MARK: - Artists

    func replaceArtists(_ artists: [Artist], serverKey: String) throws {
        try database.upsertLibraryJSON(
            kind: .artists, serverKey: serverKey, replace: true, isComplete: true,
            rows: Self.artistRows(artists))
    }

    func artists(serverKey: String, letter: String) throws -> [Artist] {
        try database.libraryJSON(kind: .artists, serverKey: serverKey, letter: letter)
            .compactMap { Self.decode(Artist.self, $0) }
    }

    func artist(serverKey: String, id: String) throws -> Artist? {
        try database.libraryJSON(kind: .artists, serverKey: serverKey, id: id)
            .flatMap { Self.decode(Artist.self, $0) }
    }

    /// Scans the local song/album index to see who actually owns music vs only appearing as a credit.
    func buildArtistOwnershipStats(serverKey: String) throws -> [String: ArtistOwnership] {
        var stats: [String: ArtistOwnership] = [:]

        let songJSONs = try database.allLibraryJSON(kind: .songs, serverKey: serverKey)
        for json in songJSONs {
            guard let song = Self.decode(Song.self, json) else { continue }
            if let id = song.artistId?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
                stats[id, default: ArtistOwnership()].primarySongCount += 1
            }
            for credit in ArtistCredits.credits(for: song) {
                guard let id = credit.artistId?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !id.isEmpty else { continue }
                if id == song.artistId { continue }
                stats[id, default: ArtistOwnership()].creditSongCount += 1
            }
        }

        let albumJSONs = try database.allLibraryJSON(kind: .albums, serverKey: serverKey)
        for json in albumJSONs {
            guard let album = Self.decode(Album.self, json) else { continue }
            if let id = album.artistId?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
                stats[id, default: ArtistOwnership()].albumArtistAlbumCount += 1
            }
        }

        return stats
    }

    func visibleArtistLetters(
        serverKey: String,
        ownership: [String: ArtistOwnership],
        songsIndexed: Bool
    ) throws -> [String] {
        let letters = try letters(kind: .artists, serverKey: serverKey)
        guard LibraryArtistFilter.hideCreditOnlyArtists else { return letters }
        return letters.filter { letter in
            let artists = (try? self.artists(serverKey: serverKey, letter: letter)) ?? []
            return artists.contains {
                LibraryArtistFilter.isVisible($0, ownership: ownership[$0.id], songsIndexed: songsIndexed)
            }
        }
    }

    // MARK: - Shared queries

    func letters(kind: LibraryIndexKind, serverKey: String) throws -> [String] {
        let raw = try database.libraryLetters(kind: kind, serverKey: serverKey)
        return raw.sorted(by: LibrarySortLetter.sectionLetterSort)
    }

    func count(kind: LibraryIndexKind, serverKey: String) throws -> Int {
        try database.libraryCount(kind: kind, serverKey: serverKey)
    }

    func isComplete(kind: LibraryIndexKind, serverKey: String) throws -> Bool {
        try database.librarySyncComplete(kind: kind, serverKey: serverKey)
    }

    /// Instant in-app search over the local SQLite index (titles / names).
    func search(
        serverKey: String,
        query: String,
        artistLimit: Int = 12,
        albumLimit: Int = 16,
        songLimit: Int = 32
    ) throws -> SearchResult3 {
        let artists = try database.searchLibraryJSON(
            kind: .artists, serverKey: serverKey, query: query, limit: artistLimit)
            .compactMap { Self.decode(Artist.self, $0) }
        let albums = try database.searchLibraryJSON(
            kind: .albums, serverKey: serverKey, query: query, limit: albumLimit)
            .compactMap { Self.decode(Album.self, $0) }
        let songs = try database.searchLibraryJSON(
            kind: .songs, serverKey: serverKey, query: query, limit: songLimit)
            .compactMap { Self.decode(Song.self, $0) }
        return SearchResult3(artist: artists, album: albums, song: songs)
    }

    func clear(kind: LibraryIndexKind, serverKey: String) throws {
        try database.clearLibrary(kind: kind, serverKey: serverKey)
    }

    /// Drop meditation packs / books (and their tracks) from the phone's
    /// library copy without waiting for the next full rebuild.
    @discardableResult
    func purgeAlbums(_ albumIDs: Set<String>, serverKey: String) throws -> Int {
        try database.purgeLibraryAlbums(albumIDs, serverKey: serverKey)
    }

    func clearAll(serverKey: String) throws {
        try database.clearLibrary(kind: .songs, serverKey: serverKey)
        try database.clearLibrary(kind: .albums, serverKey: serverKey)
        try database.clearLibrary(kind: .artists, serverKey: serverKey)
        try database.clearLibraryCorpusMeta(serverKey: serverKey)
    }

    // MARK: - Corpus stamp (Aura lastScan|count)

    func corpusMeta(serverKey: String) throws -> AppDatabase.LibraryCorpusMeta? {
        try database.libraryCorpusMeta(serverKey: serverKey)
    }

    func setCorpusStamp(_ stamp: String, serverKey: String) throws {
        try database.setLibraryCorpusMeta(scanStamp: stamp, serverKey: serverKey)
    }

    func clearCorpusStamp(serverKey: String) throws {
        try database.clearLibraryCorpusMeta(serverKey: serverKey)
    }

    /// Songs + albums + artists all marked complete (Search / Library can trust local index).
    func isCorpusReady(serverKey: String) throws -> Bool {
        try isComplete(kind: .songs, serverKey: serverKey)
            && isComplete(kind: .albums, serverKey: serverKey)
            && isComplete(kind: .artists, serverKey: serverKey)
    }

    /// One-time import from the old JSON catalog so a filled cache isn't discarded.
    func importLegacyJSONIfNeeded(serverKey: String) {
        do {
            if try count(kind: .songs, serverKey: serverKey) == 0,
               let cached = LibraryListCatalog.songs(serverKey: serverKey),
               !cached.isEmpty {
                try replaceSongs(
                    cached, serverKey: serverKey,
                    isComplete: LibraryListCatalog.songsComplete(serverKey: serverKey))
            }
            if try count(kind: .albums, serverKey: serverKey) == 0,
               let cached = LibraryListCatalog.albums(serverKey: serverKey),
               !cached.isEmpty {
                try replaceAlbums(
                    cached, serverKey: serverKey,
                    isComplete: LibraryListCatalog.albumsComplete(serverKey: serverKey))
            }
            if try count(kind: .artists, serverKey: serverKey) == 0,
               let cached = LibraryListCatalog.artistSections(serverKey: serverKey),
               !cached.isEmpty {
                try replaceArtists(cached.flatMap(\.artists), serverKey: serverKey)
            }
            LibraryListCatalog.invalidateLists(serverKey: serverKey)
        } catch {
            // Best-effort — network fill still populates SQLite.
        }
    }

    // MARK: - Rows

    private static func songRows(_ songs: [Song]) -> [LibraryIndexRow] {
        songs.map { song in
            let sort = LibrarySortLetter.sortableName(song.title).lowercased()
            return LibraryIndexRow(
                id: song.id,
                sortKey: sort,
                letter: LibrarySortLetter.sectionLetter(for: song.title),
                json: encode(song))
        }
    }

    private static func albumRows(_ albums: [Album]) -> [LibraryIndexRow] {
        albums.map { album in
            let sort = LibrarySortLetter.sortableName(album.name).lowercased()
            return LibraryIndexRow(
                id: album.id,
                sortKey: sort,
                letter: LibrarySortLetter.sectionLetter(for: album.name),
                json: encode(album))
        }
    }

    private static func artistRows(_ artists: [Artist]) -> [LibraryIndexRow] {
        var seen = Set<String>()
        return artists.compactMap { artist in
            guard seen.insert(artist.id).inserted else { return nil }
            let sort = LibrarySortLetter.sortableName(artist.name).lowercased()
            return LibraryIndexRow(
                id: artist.id,
                sortKey: sort,
                letter: LibrarySortLetter.sectionLetter(for: artist.name),
                json: encode(artist))
        }
    }
}

struct LibraryIndexRow {
    var id: String
    var sortKey: String
    var letter: String
    var json: String
}

/// Songs per (genre tag, album) in the on-phone index — feeds the genre catalog.
struct LibraryGenreTally: Sendable {
    let genre: String
    let albumId: String
    let songs: Int
    let plays: Int
}

// MARK: - Genres (on-phone, no server calls)

extension LibraryIndex {
    func genreTallies(serverKey: String) throws -> [LibraryGenreTally] {
        try database.pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT json_extract(song_json, '$.genre') AS g,
                       COALESCE(json_extract(song_json, '$.albumId'), '') AS a,
                       COUNT(*) AS n,
                       SUM(COALESCE(json_extract(song_json, '$.playCount'), 0)) AS p
                FROM library_songs
                WHERE server_key = ?
                GROUP BY g, a
                """, arguments: [serverKey])
            .compactMap { row -> LibraryGenreTally? in
                guard let genre: String = row["g"],
                      !genre.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
                return LibraryGenreTally(
                    genre: genre, albumId: row["a"] ?? "",
                    songs: row["n"] ?? 0, plays: row["p"] ?? 0)
            }
        }
    }

    /// Songs whose title, album and genre pass `test`, read straight off the
    /// index (Made for you's holiday and weather cards). Looks at every song,
    /// so call it off the main thread; only the matches are decoded.
    func songs(
        serverKey: String,
        where test: (_ title: String, _ album: String, _ genre: String) -> Bool
    ) throws -> [Song] {
        try database.pool.read { db in
            let rows = try Row.fetchCursor(db, sql: """
                SELECT json_extract(song_json, '$.title') AS t,
                       json_extract(song_json, '$.album') AS a,
                       json_extract(song_json, '$.genre') AS g,
                       song_json
                FROM library_songs
                WHERE server_key = ?
                """, arguments: [serverKey])
            var found: [Song] = []
            while let row = try rows.next() {
                let title: String = row["t"] ?? ""
                let album: String = row["a"] ?? ""
                let genre: String = row["g"] ?? ""
                guard test(title, album, genre) else { continue }
                let json: String = row["song_json"]
                if let song = Self.decode(Song.self, json) { found.append(song) }
            }
            return found
        }
    }

    /// Album id → cover art id.
    func albumCoverIds(serverKey: String) throws -> [String: String] {
        try database.pool.read { db in
            var map: [String: String] = [:]
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, json_extract(album_json, '$.coverArt') AS c
                FROM library_albums WHERE server_key = ?
                """, arguments: [serverKey])
            for row in rows {
                let id: String = row["id"]
                if let cover: String = row["c"], !cover.isEmpty { map[id] = cover }
            }
            return map
        }
    }

    /// Every indexed song tagged with one of `tags`, plus their albums.
    func contents(genreTags tags: [String], serverKey: String) throws -> (albums: [Album], songs: [Song]) {
        guard !tags.isEmpty else { return ([], []) }
        let marks = Array(repeating: "?", count: tags.count).joined(separator: ", ")
        let (songJSON, albumJSON) = try database.pool.read { db -> ([String], [String]) in
            let songs = try String.fetchAll(db, sql: """
                SELECT song_json FROM library_songs
                WHERE server_key = ? AND json_extract(song_json, '$.genre') IN (\(marks))
                """, arguments: StatementArguments([serverKey] + tags))
            let albums = try String.fetchAll(db, sql: """
                SELECT album_json FROM library_albums
                WHERE server_key = ? AND id IN (
                    SELECT DISTINCT json_extract(song_json, '$.albumId') FROM library_songs
                    WHERE server_key = ? AND json_extract(song_json, '$.genre') IN (\(marks)))
                """, arguments: StatementArguments([serverKey, serverKey] + tags))
            return (songs, albums)
        }
        return (albumJSON.compactMap { Self.decode(Album.self, $0) },
                songJSON.compactMap { Self.decode(Song.self, $0) })
    }
}

/// One artist offered on the Tune Your Taste screen.
struct TasteArtistCandidate: Identifiable, Sendable, Hashable {
    let id: String
    let name: String
    /// Normalized genre most of their songs carry.
    let genre: String?
    let songCount: Int
    let coverArt: String?
}

// MARK: - Tune Your Taste (on-phone)

extension LibraryIndex {
    /// Artists with the most songs in the library, each with their main genre.
    /// Built from the mirrored song index; falls back to the artist list.
    func tasteArtistCandidates(serverKey: String, limit: Int = 160) throws -> [TasteArtistCandidate] {
        let (songRows, covers, artistRows) = try database.pool.read { db -> ([Row], [String: String], [Row]) in
            let songs = try Row.fetchAll(db, sql: """
                SELECT json_extract(song_json, '$.artistId') AS a,
                       json_extract(song_json, '$.artist') AS n,
                       json_extract(song_json, '$.genre') AS g,
                       COUNT(*) AS c
                FROM library_songs
                WHERE server_key = ? AND json_extract(song_json, '$.artistId') IS NOT NULL
                GROUP BY a, g
                """, arguments: [serverKey])
            var covers: [String: String] = [:]
            let artists = try Row.fetchAll(db, sql: """
                SELECT id, json_extract(artist_json, '$.name') AS n,
                       json_extract(artist_json, '$.coverArt') AS c,
                       COALESCE(json_extract(artist_json, '$.albumCount'), 0) AS k
                FROM library_artists WHERE server_key = ?
                """, arguments: [serverKey])
            for row in artists {
                let id: String = row["id"]
                if let cover: String = row["c"], !cover.isEmpty { covers[id] = cover }
            }
            return (songs, covers, artists)
        }

        let normalizer = GenreNormalizer.shared
        struct Tally { var name: String; var songs = 0; var genres: [String: Int] = [:] }
        var byArtist: [String: Tally] = [:]
        for row in songRows {
            guard let id: String = row["a"], !id.isEmpty else { continue }
            let name: String = row["n"] ?? ""
            let count: Int = row["c"] ?? 0
            var tally = byArtist[id] ?? Tally(name: name)
            if tally.name.isEmpty { tally.name = name }
            tally.songs += count
            if let raw: String = row["g"], let genre = normalizer.normalize(raw) {
                tally.genres[genre, default: 0] += count
            }
            byArtist[id] = tally
        }

        if byArtist.isEmpty {
            // Songs not mirrored yet — the artist list alone, biggest first.
            return artistRows.compactMap { row -> TasteArtistCandidate? in
                let id: String = row["id"]
                guard let name: String = row["n"], !name.isEmpty else { return nil }
                let albums: Int = row["k"] ?? 0
                return TasteArtistCandidate(
                    id: id, name: name, genre: nil, songCount: albums, coverArt: covers[id])
            }
            .sorted { $0.songCount != $1.songCount ? $0.songCount > $1.songCount : $0.name < $1.name }
            .prefix(limit)
            .map { $0 }
        }

        return byArtist
            .filter { !$0.value.name.isEmpty && $0.value.songs >= 2 }
            .map { id, tally in
                TasteArtistCandidate(
                    id: id, name: tally.name,
                    genre: tally.genres.max { $0.value < $1.value }?.key,
                    songCount: tally.songs, coverArt: covers[id])
            }
            .sorted { $0.songCount != $1.songCount ? $0.songCount > $1.songCount : $0.name < $1.name }
            .prefix(limit)
            .map { $0 }
    }
}

extension AppDatabase {
    fileprivate func allLibraryJSON(kind: LibraryIndexKind, serverKey: String) throws -> [String] {
        let names = table(for: kind)
        return try pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT \(names.json) FROM \(names.table) WHERE server_key = ?
                """, arguments: [serverKey])
        }
    }

    /// Song rows on these albums. `json_extract` costs one parse per row
    /// however many albums are asked for, unlike a substring test per id.
    fileprivate func librarySongJSON(serverKey: String, albumIDs: [String]) throws -> [String] {
        try pool.read { db in
            var out: [String] = []
            // Chunks stay well under SQLite's bound-variable cap.
            for start in stride(from: 0, to: albumIDs.count, by: 400) {
                let chunk = Array(albumIDs[start..<min(start + 400, albumIDs.count)])
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                out += try String.fetchAll(db, sql: """
                    SELECT song_json FROM library_songs
                    WHERE server_key = ? AND json_extract(song_json, '$.albumId') IN (\(marks))
                    """, arguments: StatementArguments([serverKey] + chunk))
            }
            return out
        }
    }

    /// Song rows whose JSON holds `id` exactly, or any of `names` once A–Z are
    /// lowercased. A cheap first cut: callers decode and check what comes back.
    fileprivate func librarySongJSON(
        serverKey: String,
        mentioning id: String?,
        names: [String]
    ) throws -> [String] {
        var tests: [String] = []
        var arguments: [DatabaseValueConvertible] = [serverKey]
        if let id, !id.isEmpty {
            tests.append("instr(song_json, ?) > 0")
            arguments.append(id)
        }
        for name in names {
            tests.append("instr(lower(song_json), ?) > 0")
            arguments.append(name)
        }
        guard !tests.isEmpty else { return [] }
        return try pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT song_json FROM library_songs
                WHERE server_key = ? AND (\(tests.joined(separator: " OR ")))
                """, arguments: StatementArguments(arguments))
        }
    }

    fileprivate func table(for kind: LibraryIndexKind) -> (table: String, json: String) {
        switch kind {
        case .songs: return ("library_songs", "song_json")
        case .albums: return ("library_albums", "album_json")
        case .artists: return ("library_artists", "artist_json")
        }
    }

    func upsertLibraryJSON(
        kind: LibraryIndexKind,
        serverKey: String,
        replace: Bool,
        isComplete: Bool,
        rows: [LibraryIndexRow]
    ) throws {
        let names = table(for: kind)
        try pool.write { db in
            if replace {
                try db.execute(
                    sql: "DELETE FROM \(names.table) WHERE server_key = ?",
                    arguments: [serverKey])
            }
            let sql = """
                INSERT INTO \(names.table) (server_key, id, sort_key, letter, \(names.json))
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(server_key, id) DO UPDATE SET
                    sort_key = excluded.sort_key,
                    letter = excluded.letter,
                    \(names.json) = excluded.\(names.json)
                """
            for row in rows {
                try db.execute(sql: sql, arguments: [
                    serverKey, row.id, row.sortKey, row.letter, row.json
                ])
            }
            let count = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM \(names.table) WHERE server_key = ?",
                arguments: [serverKey]) ?? 0
            // Adding rows never makes a finished copy unfinished. The light
            // warm-up appends a page marked incomplete, and that used to clear
            // the flag on a full copy, sending artist pages, Search and genres
            // to the server until the next full rebuild. Replacing still sets it.
            let completeness = replace
                ? "excluded.is_complete"
                : "MAX(library_sync.is_complete, excluded.is_complete)"
            try db.execute(sql: """
                INSERT INTO library_sync (server_key, kind, is_complete, item_count, updated_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(server_key, kind) DO UPDATE SET
                    is_complete = \(completeness),
                    item_count = excluded.item_count,
                    updated_at = excluded.updated_at
                """, arguments: [
                    serverKey, kind.rawValue, isComplete ? 1 : 0, count,
                    Date().timeIntervalSince1970
                ])
        }
    }

    func libraryJSON(kind: LibraryIndexKind, serverKey: String, letter: String) throws -> [String] {
        let names = table(for: kind)
        return try pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT \(names.json) FROM \(names.table)
                WHERE server_key = ? AND letter = ?
                ORDER BY sort_key, id
                """, arguments: [serverKey, letter])
        }
    }

    func libraryJSON(kind: LibraryIndexKind, serverKey: String, id: String) throws -> String? {
        let names = table(for: kind)
        return try pool.read { db in
            try String.fetchOne(db, sql: """
                SELECT \(names.json) FROM \(names.table)
                WHERE server_key = ? AND id = ?
                """, arguments: [serverKey, id])
        }
    }

    func libraryJSON(
        kind: LibraryIndexKind,
        serverKey: String,
        startingAt id: String,
        limit: Int
    ) throws -> [String] {
        let names = table(for: kind)
        return try pool.read { db in
            guard let sort = try String.fetchOne(db, sql: """
                SELECT sort_key FROM \(names.table) WHERE server_key = ? AND id = ?
                """, arguments: [serverKey, id]) else { return [] }
            return try String.fetchAll(db, sql: """
                SELECT \(names.json) FROM \(names.table)
                WHERE server_key = ?
                  AND (sort_key > ? OR (sort_key = ? AND id >= ?))
                ORDER BY sort_key, id
                LIMIT ?
                """, arguments: [serverKey, sort, sort, id, limit])
        }
    }

    func libraryLetters(kind: LibraryIndexKind, serverKey: String) throws -> [String] {
        let names = table(for: kind)
        return try pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT DISTINCT letter FROM \(names.table) WHERE server_key = ?
                """, arguments: [serverKey])
        }
    }

    func libraryCount(kind: LibraryIndexKind, serverKey: String) throws -> Int {
        let names = table(for: kind)
        return try pool.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM \(names.table) WHERE server_key = ?",
                arguments: [serverKey]) ?? 0
        }
    }

    func searchLibraryJSON(
        kind: LibraryIndexKind,
        serverKey: String,
        query: String,
        limit: Int
    ) throws -> [String] {
        func cleaned(_ raw: String) -> String {
            raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .filter { $0 != "%" && $0 != "_" && $0 != "\\" }
        }
        let needle = cleaned(query)
        guard !needle.isEmpty else { return [] }
        let sortable = cleaned(LibrarySortLetter.sortableName(query))
        func like(_ value: String) -> String {
            value.count < 3 ? "\(value)%" : "%\(value)%"
        }
        let names = table(for: kind)
        return try pool.read { db in
            try String.fetchAll(db, sql: """
                SELECT \(names.json) FROM \(names.table)
                WHERE server_key = ?
                  AND (sort_key LIKE ? OR sort_key LIKE ?)
                ORDER BY CASE WHEN sort_key LIKE ? THEN 0 ELSE 1 END, sort_key, id
                LIMIT ?
                """, arguments: [
                    serverKey,
                    like(needle),
                    like(sortable.isEmpty ? needle : sortable),
                    "\(needle)%",
                    limit
                ])
        }
    }

    func librarySyncComplete(kind: LibraryIndexKind, serverKey: String) throws -> Bool {
        try pool.read { db in
            let flag = try Int.fetchOne(db, sql: """
                SELECT is_complete FROM library_sync WHERE server_key = ? AND kind = ?
                """, arguments: [serverKey, kind.rawValue]) ?? 0
            return flag != 0
        }
    }

    /// Rows removed (albums + songs). Chunks stay under SQLite's variable cap.
    func purgeLibraryAlbums(_ albumIDs: Set<String>, serverKey: String) throws -> Int {
        guard !albumIDs.isEmpty else { return 0 }
        let ids = Array(albumIDs)
        return try pool.write { db in
            var removed = 0
            for start in stride(from: 0, to: ids.count, by: 400) {
                let chunk = Array(ids[start..<min(start + 400, ids.count)])
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                var args: [DatabaseValueConvertible] = [serverKey]
                args += chunk
                try db.execute(
                    sql: "DELETE FROM library_albums WHERE server_key = ? AND id IN (\(marks))",
                    arguments: StatementArguments(args))
                removed += db.changesCount
                try db.execute(sql: """
                    DELETE FROM library_songs
                    WHERE server_key = ? AND json_extract(song_json, '$.albumId') IN (\(marks))
                    """, arguments: StatementArguments(args))
                removed += db.changesCount
            }
            guard removed > 0 else { return 0 }
            for kind in [LibraryIndexKind.albums, .songs] {
                let names = table(for: kind)
                let count = try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM \(names.table) WHERE server_key = ?",
                    arguments: [serverKey]) ?? 0
                try db.execute(sql: """
                    UPDATE library_sync SET item_count = ? WHERE server_key = ? AND kind = ?
                    """, arguments: [count, serverKey, kind.rawValue])
            }
            return removed
        }
    }

    func clearLibrary(kind: LibraryIndexKind, serverKey: String) throws {
        let names = table(for: kind)
        try pool.write { db in
            try db.execute(
                sql: "DELETE FROM \(names.table) WHERE server_key = ?",
                arguments: [serverKey])
            try db.execute(sql: """
                DELETE FROM library_sync WHERE server_key = ? AND kind = ?
                """, arguments: [serverKey, kind.rawValue])
        }
    }

    // MARK: - Library corpus stamp (Aura-style)

    struct LibraryCorpusMeta: Sendable {
        var scanStamp: String
        var rebuiltAt: TimeInterval
    }

    func libraryCorpusMeta(serverKey: String) throws -> LibraryCorpusMeta? {
        try pool.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT scan_stamp, rebuilt_at FROM library_corpus_meta WHERE server_key = ?
                """, arguments: [serverKey]) else { return nil }
            return LibraryCorpusMeta(
                scanStamp: row["scan_stamp"],
                rebuiltAt: row["rebuilt_at"])
        }
    }

    func setLibraryCorpusMeta(
        scanStamp: String,
        serverKey: String,
        rebuiltAt: TimeInterval = Date().timeIntervalSince1970
    ) throws {
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO library_corpus_meta (server_key, scan_stamp, rebuilt_at)
                VALUES (?, ?, ?)
                ON CONFLICT(server_key) DO UPDATE SET
                    scan_stamp = excluded.scan_stamp,
                    rebuilt_at = excluded.rebuilt_at
                """, arguments: [serverKey, scanStamp, rebuiltAt])
        }
    }

    func clearLibraryCorpusMeta(serverKey: String) throws {
        try pool.write { db in
            try db.execute(
                sql: "DELETE FROM library_corpus_meta WHERE server_key = ?",
                arguments: [serverKey])
        }
    }
}
