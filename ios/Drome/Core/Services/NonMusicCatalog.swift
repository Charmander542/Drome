import Foundation

/// Albums that belong on the Listen tab (meditation packs, audiobooks) rather
/// than in music. Music calls in `SubsonicClient` drop anything listed here,
/// so meditations and books never reach Home, mixes, shuffle, radio, New to
/// Library or Search, even when the server can't scope them out by library
/// (a genre-tagged pack in the music library, several music libraries, or an
/// endpoint like getTopSongs that ignores `musicFolderId`).
///
/// Filled from each Listen library's cached list at session start (before
/// Home's first requests), then replaced on every refresh.
final class NonMusicCatalog: @unchecked Sendable {
    static let shared = NonMusicCatalog()

    enum Kind: String, CaseIterable {
        case meditation
        case audiobooks
    }

    struct Entry: Hashable {
        var albumID: String
        var artist: String?
    }

    private let lock = NSLock()
    private var entriesByKind: [Kind: [Entry]] = [:]
    private var albumIDs = Set<String>()
    /// Lowercased album artist → how many Listen albums carry that name.
    private var artistAlbumCounts: [String: Int] = [:]
    private var stamp = ""

    init() {}

    func replace(_ kind: Kind, with entries: [Entry]) {
        lock.lock()
        let before = stamp
        entriesByKind[kind] = entries
        var ids = Set<String>()
        var counts: [String: Int] = [:]
        for entry in entriesByKind.values.joined() where ids.insert(entry.albumID).inserted {
            if let key = Self.artistKey(entry.artist) {
                counts[key, default: 0] += 1
            }
        }
        albumIDs = ids
        artistAlbumCounts = counts
        stamp = Self.fingerprint(ids)
        let changed = stamp != before
        lock.unlock()
        if changed {
            NotificationCenter.default.post(name: .dromeListenCatalogChanged, object: nil)
        }
    }

    var allAlbumIDs: Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return albumIDs
    }

    /// Changes whenever the set of hidden albums does (feeds the library
    /// mirror's stamp so a cached corpus with meditations gets rebuilt).
    var fingerprint: String {
        lock.lock()
        defer { lock.unlock() }
        return stamp
    }

    var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return albumIDs.isEmpty
    }

    // MARK: Checks

    func contains(albumID: String?) -> Bool {
        guard let albumID, !albumID.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        return albumIDs.contains(albumID)
    }

    func contains(_ song: Song) -> Bool {
        contains(albumID: song.albumId)
    }

    func contains(_ album: Album) -> Bool {
        contains(albumID: album.id)
    }

    /// An artist whose every album is a meditation pack or a book. Artists
    /// with music too (and "Various Artists") stay.
    func isListenOnly(_ artist: Artist) -> Bool {
        isListenOnly(artistName: artist.name, albumCount: artist.albumCount)
    }

    func isListenOnly(artistName: String?, albumCount: Int?) -> Bool {
        guard let key = Self.artistKey(artistName) else { return false }
        lock.lock()
        let listen = artistAlbumCounts[key] ?? 0
        lock.unlock()
        guard listen > 0 else { return false }
        guard let albumCount, albumCount > 0 else { return true }
        return listen >= albumCount
    }

    /// Name-only check (play history, taste memory): true when the name is
    /// only known from Listen albums.
    func isListenArtistName(_ name: String?) -> Bool {
        isListenOnly(artistName: name, albumCount: nil)
    }

    // MARK: Filters

    func music(_ songs: [Song]) -> [Song] {
        guard !isEmpty else { return songs }
        return songs.filter { !contains($0) }
    }

    func music(_ albums: [Album]) -> [Album] {
        guard !isEmpty else { return albums }
        return albums.filter { !contains($0) }
    }

    func music(_ artists: [Artist]) -> [Artist] {
        guard !isEmpty else { return artists }
        return artists.filter { !isListenOnly($0) }
    }

    func music(_ mixes: [DailyMix]) -> [DailyMix] {
        guard !isEmpty else { return mixes }
        return mixes.map { mix in
            var mix = mix
            mix.songs = music(mix.songs)
            return mix
        }
    }

    /// Stricter than `music(_:)`, for shelves that must never show a
    /// meditation or a book, even before the Listen libraries have loaded or
    /// when a pack sits in the music library with no Listen genre: also
    /// drops albums whose genre or title reads like one, and albums by
    /// someone only known from Listen albums.
    func clearlyMusic(_ albums: [Album]) -> [Album] {
        albums.filter { album in
            !contains(album)
                && !isListenArtistName(album.artist)
                && !Self.looksLikeListen(genre: album.genre, title: album.name)
        }
    }

    // MARK: Words

    /// Genres the Listen tab files under meditation (see `MeditationLibrary`).
    static let meditationGenreWords = [
        "meditat", "mindful", "sleep", "relax", "breath", "yoga nidra", "hypno", "guided",
    ]

    /// Titles only a meditation or a book would carry. Narrow on purpose:
    /// "Sleep Well Beast" and "Relaxer" are music.
    static let listenTitleWords = [
        "meditat", "mindfulness", "yoga nidra", "guided sleep", "guided relax",
        "body scan", "breathwork", "sleep stor", "audiobook", "unabridged",
    ]

    static func isMeditationGenre(_ genre: String) -> Bool {
        let lower = genre.lowercased()
        return meditationGenreWords.contains { lower.contains($0) }
    }

    /// Genres the Listen tab files under books (see `AudiobookLibrary`).
    static func isBookGenre(_ genre: String) -> Bool {
        let lower = genre.lowercased()
        return lower.contains("audiobook") || lower.contains("audio book")
            || lower == "spoken word" || lower == "spoken"
    }

    /// A genre or title that says meditation or audiobook.
    static func looksLikeListen(genre: String?, title: String?) -> Bool {
        if let genre, !genre.isEmpty, isMeditationGenre(genre) || isBookGenre(genre) {
            return true
        }
        guard let title = title?.lowercased(), !title.isEmpty else { return false }
        return listenTitleWords.contains { title.contains($0) }
    }

    // MARK: Helpers

    private static func artistKey(_ name: String?) -> String? {
        let key = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty, key != "various artists", key != "[unknown artist]",
              key != "unknown artist" else { return nil }
        return key
    }

    /// FNV-1a over the sorted IDs: stable across launches (unlike `hashValue`).
    private static func fingerprint(_ ids: Set<String>) -> String {
        guard !ids.isEmpty else { return "" }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for id in ids.sorted() {
            for byte in id.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
            hash ^= 0x2c
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return "\(ids.count)-\(String(hash, radix: 36))"
    }
}
