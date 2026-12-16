import Foundation

/// Builds the full library song list for an artist page (“All Songs”).
///
/// Previously the UI unioned `getTopSongs` with a single `search3` page
/// (`songCount: 40`), which truncates large catalogs (Eminem, etc.).
enum ArtistCatalog {
    /// Max `search3` pages when the local songs index isn’t complete yet.
    private static let searchPageSize = 100
    private static let searchMaxPages = 20

    /// Whether a library track belongs on this artist’s All Songs list.
    static func belongs(_ song: Song, artistId: String, artistName: String) -> Bool {
        let id = artistId.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = artistName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return false }

        if !id.isEmpty, let aid = song.artistId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !aid.isEmpty, aid == id {
            return true
        }

        for credit in ArtistCredits.credits(for: song) {
            if !id.isEmpty,
               let cid = credit.artistId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !cid.isEmpty, cid == id {
                return true
            }
            if credit.name.localizedCaseInsensitiveCompare(name) == .orderedSame {
                return true
            }
        }

        let display = song.displayArtist
        if display.localizedCaseInsensitiveCompare(name) == .orderedSame {
            return true
        }
        // "Eminem feat. Rihanna" / "Dr. Dre, Eminem"
        if name.count >= 3, display.localizedCaseInsensitiveContains(name) {
            return true
        }
        if let artist = song.artist,
           name.count >= 3,
           artist.localizedCaseInsensitiveContains(name) {
            return true
        }
        return false
    }

    static func sortedForAllSongs(_ songs: [Song]) -> [Song] {
        songs.sorted { lhs, rhs in
            let title = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
            if title != .orderedSame { return title == .orderedAscending }
            let albumL = lhs.album ?? ""
            let albumR = rhs.album ?? ""
            return albumL.localizedCaseInsensitiveCompare(albumR) == .orderedAscending
        }
    }

    /// Album lookups in flight at once, so a long discography leaves the
    /// page's own requests (Top Songs, the bio) a connection.
    private static let albumFetchWidth = 4
    /// Seconds a single lookup may stall before it's given up.
    private static let lookupTimeout: TimeInterval = 8

    /// The artist's songs in the phone's copy of the library, and whether that
    /// copy is finished. Quick, as it never touches the network; while the
    /// copy is unfinished it can miss songs, which `missingOwned` then finds.
    static func localOwned(
        artistId: String,
        name: String,
        library: LibraryIndex,
        serverKey: String
    ) async -> (songs: [Song], indexComplete: Bool) {
        await Task.detached(priority: .userInitiated) {
            let complete = (try? library.isComplete(kind: .songs, serverKey: serverKey)) ?? false
            let songs = (try? library.songs(
                matchingArtistId: artistId, name: name, serverKey: serverKey)) ?? []
            return (sortedForAllSongs(songs), complete)
        }.value
    }

    /// Songs the name lookup missed: the tracks of any album with none of its
    /// songs found yet. Those come from the phone when its copy has the album
    /// (a label or compilation whose tracks credit other artists), else from
    /// the server (a fresh download the copy hasn't picked up). While the copy
    /// is unfinished: every album from the server, plus a search for features.
    static func missingOwned(
        artist: ArtistWithAlbums,
        onPhone: [Song],
        indexComplete: Bool,
        client: SubsonicClient,
        library: LibraryIndex,
        serverKey: String
    ) async -> [Song] {
        guard indexComplete else {
            async let fromAlbums = songsFromAlbums(artist.albums, client: client)
            let fromSearch = await searchOwnedSongs(
                artistId: artist.id, artistName: artist.name, client: client)
            return await fromAlbums + fromSearch
        }
        let have = Set(onPhone.compactMap(\.albumId))
        var albums = artist.albums.filter { !have.contains($0.id) }
        guard !albums.isEmpty else { return [] }
        let ids = albums.map(\.id)
        let local = await Task.detached(priority: .userInitiated) {
            (try? library.songs(inAlbums: ids, serverKey: serverKey)) ?? []
        }.value
        let covered = Set(local.compactMap(\.albumId))
        albums.removeAll { covered.contains($0.id) }
        return local + (await songsFromAlbums(albums, client: client))
    }

    /// All tracks on these albums (`getAlbum`), a few at a time. Each album is
    /// kept in the detail cache, so opening it next paints at once.
    static func songsFromAlbums(_ albums: [Album], client: SubsonicClient) async -> [Song] {
        guard !albums.isEmpty else { return [] }
        return await withTaskGroup(of: [Song].self, returning: [Song].self) { group in
            var next = 0
            func startNext() {
                guard next < albums.count else { return }
                let id = albums[next].id
                next += 1
                group.addTask {
                    guard let album = try? await client.album(id: id, timeout: lookupTimeout)
                    else { return [] }
                    LibraryDetailCache.store(album: album)
                    return album.songs
                }
            }
            for _ in 0..<albumFetchWidth { startNext() }
            var out: [Song] = []
            while let songs = await group.next() {
                out.append(contentsOf: songs)
                startNext()
            }
            return out
        }
    }

    /// Paginated `search3` for tracks that credit this artist (features, singles
    /// not attached to a primary album, etc.).
    static func searchOwnedSongs(
        artistId: String,
        artistName: String,
        client: SubsonicClient
    ) async -> [Song] {
        var byID: [String: Song] = [:]
        var offset = 0
        for _ in 0..<searchMaxPages {
            guard !Task.isCancelled,
                  let page = try? await client.search(
                    artistName,
                    artistCount: 0,
                    albumCount: 0,
                    songCount: searchPageSize,
                    songOffset: offset,
                    unfilteredPage: true,
                    timeout: lookupTimeout)
            else { break }
            let songs = page.songs
            if songs.isEmpty { break }
            for song in songs where belongs(song, artistId: artistId, artistName: artistName)
                && !NonMusicCatalog.shared.contains(song) {
                byID[song.id] = song
            }
            if songs.count < searchPageSize { break }
            offset += searchPageSize
        }
        return Array(byID.values)
    }
}
