import CryptoKit
import Foundation

/// In-memory detail payloads so popping back into an album/playlist/artist
/// paints instantly while a background refresh updates the content.
enum LibraryDetailCache {
    private static let lock = NSLock()
    private static var albums: [String: AlbumWithSongs] = [:]
    private static var playlists: [String: PlaylistWithSongs] = [:]
    private static var artistPages: [String: ArtistPageSnapshot] = [:]
    /// Artist ids, least recently stored first; pages carry whole song lists.
    private static var artistOrder: [String] = []
    private static let artistPagesKept = 60

    static func album(_ id: String) -> AlbumWithSongs? {
        lock.lock(); defer { lock.unlock() }
        return albums[id]
    }

    static func store(album: AlbumWithSongs) {
        lock.lock(); defer { lock.unlock() }
        albums[album.id] = album
    }

    static func playlist(_ id: String) -> PlaylistWithSongs? {
        lock.lock(); defer { lock.unlock() }
        return playlists[id]
    }

    static func store(playlist: PlaylistWithSongs) {
        lock.lock(); defer { lock.unlock() }
        playlists[playlist.id] = playlist
    }

    static func artist(_ id: String) -> (artist: ArtistWithAlbums, topSongs: [Song], owned: [Song])? {
        lock.lock(); defer { lock.unlock() }
        guard let page = artistPages[id] else { return nil }
        return (page.artist, page.topSongs ?? [], page.owned ?? [])
    }

    /// Keeps whatever else the page held (its bio, related artists, hero).
    static func store(artist: ArtistWithAlbums, topSongs: [Song], owned: [Song]) {
        lock.lock(); defer { lock.unlock() }
        var page = artistPages[artist.id] ?? ArtistPageSnapshot(artist: artist)
        page.artist = artist
        page.topSongs = topSongs
        page.owned = owned
        keep(page)
    }

    static func artistPage(_ id: String) -> ArtistPageSnapshot? {
        lock.lock(); defer { lock.unlock() }
        return artistPages[id]
    }

    static func store(artistPage: ArtistPageSnapshot) {
        lock.lock(); defer { lock.unlock() }
        keep(artistPage)
    }

    /// An artist fetched elsewhere (Home's favorites) starts their page with
    /// its albums. Never replaces a fuller entry.
    static func seed(artist: ArtistWithAlbums) {
        lock.lock(); defer { lock.unlock() }
        if artistPages[artist.id] == nil {
            keep(ArtistPageSnapshot(artist: artist))
        }
    }

    /// Call with `lock` held.
    private static func keep(_ page: ArtistPageSnapshot) {
        let id = page.artist.id
        artistPages[id] = page
        artistOrder.removeAll { $0 == id }
        artistOrder.append(id)
        while artistOrder.count > artistPagesKept {
            artistPages[artistOrder.removeFirst()] = nil
        }
    }
}

/// What an artist page shows, kept so the next visit paints before the
/// server answers.
struct ArtistPageSnapshot: Codable {
    var artist: ArtistWithAlbums
    /// `nil` where the page hasn't heard yet (an entry seeded from Home).
    var topSongs: [Song]?
    var owned: [Song]?
    var related: [Artist]?
    var biography: String?
    var hero: URL?

    init(artist: ArtistWithAlbums) {
        self.artist = artist
    }
}

/// Artist pages saved on the phone, so one opened before a relaunch paints at
/// once. Leaves out "All Songs" (the phone's library copy rebuilds that in
/// milliseconds) and the hero's address (a server cover URL carries the
/// login token; the page works it out again from the artist), and keeps
/// only the most recently opened pages.
enum ArtistPageDisk {
    private static let writes = DispatchQueue(label: "drome.artistPages", qos: .utility)
    private static let keep = 300

    private static var folder: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ArtistPages", isDirectory: true)
    }

    private static func file(_ id: String, serverKey: String) -> URL? {
        let digest = SHA256.hash(data: Data("\(serverKey)|\(id)".utf8))
        let name = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return folder?.appendingPathComponent(name + ".json")
    }

    static func load(_ id: String, serverKey: String) async -> ArtistPageSnapshot? {
        guard let url = file(id, serverKey: serverKey) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url),
                  let page = try? JSONDecoder().decode(ArtistPageSnapshot.self, from: data),
                  page.artist.id == id
            else { return nil }
            return page
        }.value
    }

    static func save(_ page: ArtistPageSnapshot, serverKey: String) {
        guard let url = file(page.artist.id, serverKey: serverKey), let folder else { return }
        var page = page
        page.owned = nil
        page.hero = nil
        writes.async {
            guard let data = try? JSONEncoder().encode(page) else { return }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
            prune(folder)
        }
    }

    /// Drops the least recently saved pages once there are well over `keep`.
    private static func prune(_ folder: URL) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey]),
            files.count > keep + 50
        else { return }
        let dated = files.map { url -> (URL, Date) in
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            return (url, date)
        }
        for (url, _) in dated.sorted(by: { $0.1 < $1.1 }).prefix(files.count - keep) {
            try? fm.removeItem(at: url)
        }
    }
}
