import Foundation

/// Finds the Navidrome albums that recent wishlist downloads landed in, for
/// Home's "New in your library". Matches are remembered per server, so each
/// arrival costs one search, once; ones Navidrome hasn't scanned yet are tried
/// again on the next Home refresh.
@MainActor
enum WishlistArrivals {
    private struct Resolved: Codable {
        var album: Album
        var arrivedAt: Date
    }

    /// Arrivals looked at per refresh, and searches allowed per refresh.
    private static let window = 40
    private static let searchesPerRefresh = 10
    /// Companions without `/wishlist/arrivals`: don't ask again this launch.
    private static var unsupported: Set<String> = []

    static func albums(wishlist: DromeWishlistClient, library: SubsonicClient,
                       serverKey: String) async -> [(item: Album, at: Date)] {
        let companion = wishlist.baseURL.absoluteString
        guard !unsupported.contains(companion) else { return [] }
        let arrivals: [WishlistArrival]
        do {
            arrivals = try await wishlist.arrivals(limit: window)
        } catch {
            if case DromeWishlistClient.WishlistError.server(let message) = error, message.contains("404") {
                unsupported.insert(companion)
            }
            DromeDiagnostics.logNetwork("wishlist arrivals: \(error.localizedDescription)")
            return []
        }

        var resolved = load(serverKey: serverKey)
        var searches = 0
        for arrival in arrivals where resolved[String(arrival.id)] == nil {
            guard searches < searchesPerRefresh, !Task.isCancelled else { break }
            searches += 1
            if let album = await findAlbum(for: arrival, library: library) {
                resolved[String(arrival.id)] = Resolved(
                    album: album, arrivedAt: NewInLibrary.date(arrival.arrivedAt) ?? Date())
            }
        }
        // Keep only what the companion still lists.
        let live = Set(arrivals.map { String($0.id) })
        resolved = resolved.filter { live.contains($0.key) }
        save(resolved, serverKey: serverKey)
        if searches > 0 {
            DromeDiagnostics.logNetwork(
                "wishlist arrivals: \(arrivals.count) listed, \(resolved.count) matched, \(searches) searched")
        }
        return arrivals.compactMap { arrival in
            resolved[String(arrival.id)].map { (item: $0.album, at: $0.arrivedAt) }
        }
    }

    private static func findAlbum(for arrival: WishlistArrival, library: SubsonicClient) async -> Album? {
        let artists = [arrival.albumArtist, arrival.artist].compactMap { $0 }.filter { !$0.isEmpty }
        // The album by name first, then the song itself (singles, odd album names).
        if !arrival.album.isEmpty,
           let found = try? await library.search(arrival.album, artistCount: 0, albumCount: 12, songCount: 0),
           let album = (found.album ?? []).first(where: {
               NewInLibrary.albumMatches(name: $0.name, artist: $0.artist,
                                         arrivalAlbum: arrival.album, arrivalArtists: artists)
           }) {
            return album
        }
        let query = "\(arrival.title) \(arrival.artist)".trimmingCharacters(in: .whitespaces)
        guard let found = try? await library.search(query, artistCount: 0, albumCount: 0, songCount: 15) else {
            return nil
        }
        let title = NewInLibrary.normalized(arrival.title)
        guard let song = (found.song ?? []).first(where: { song in
            NewInLibrary.normalized(song.title) == title
                && artists.contains { NewInLibrary.normalized(song.artist ?? "").contains(NewInLibrary.normalized($0)) }
        }), let albumID = song.albumId else { return nil }
        return Album(id: albumID, name: song.album ?? arrival.album, artist: song.artist,
                     artistId: song.artistId, coverArt: song.coverArt ?? albumID,
                     songCount: nil, duration: nil, playCount: nil, created: nil,
                     year: song.year, genre: song.genre, userRating: nil)
    }

    private static func key(_ serverKey: String) -> String { "wishlist.arrivals.v1.\(serverKey)" }

    private static func load(serverKey: String) -> [String: Resolved] {
        guard let data = UserDefaults.standard.data(forKey: key(serverKey)),
              let map = try? JSONDecoder().decode([String: Resolved].self, from: data) else { return [:] }
        return map
    }

    private static func save(_ map: [String: Resolved], serverKey: String) {
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: key(serverKey))
        }
    }
}
