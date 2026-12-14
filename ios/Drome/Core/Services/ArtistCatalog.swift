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

    /// Full owned catalog: local songs index when complete, otherwise every
    /// track on the artist’s albums plus paginated search for features / strays.
    static func collectOwned(
        artist: ArtistWithAlbums,
        client: SubsonicClient,
        library: LibraryIndex,
        serverKey: String,
        songsIndexComplete: Bool
    ) async -> [Song] {
        if songsIndexComplete {
            let indexed = await Task.detached(priority: .userInitiated) {
                (try? library.songs(
                    matchingArtistId: artist.id,
                    name: artist.name,
                    serverKey: serverKey)) ?? []
            }.value
            if !indexed.isEmpty {
                return sortedForAllSongs(indexed)
            }
        }

        var byID: [String: Song] = [:]

        let albumSongs = await songsFromAlbums(artist.albums, client: client)
        for song in albumSongs {
            byID[song.id] = song
        }

        let searchSongs = await searchOwnedSongs(
            artistId: artist.id,
            artistName: artist.name,
            client: client)
        for song in searchSongs {
            byID[song.id] = song
        }

        return sortedForAllSongs(Array(byID.values))
    }

    /// All tracks on albums attributed to this artist (`getArtist` → `getAlbum`).
    static func songsFromAlbums(_ albums: [Album], client: SubsonicClient) async -> [Song] {
        guard !albums.isEmpty else { return [] }
        return await withTaskGroup(of: [Song].self, returning: [Song].self) { group in
            for album in albums {
                group.addTask {
                    (try? await client.album(id: album.id))?.songs ?? []
                }
            }
            var out: [Song] = []
            for await songs in group {
                out.append(contentsOf: songs)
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
            guard let page = try? await client.search(
                artistName,
                artistCount: 0,
                albumCount: 0,
                songCount: searchPageSize,
                songOffset: offset,
                unfilteredPage: true)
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
