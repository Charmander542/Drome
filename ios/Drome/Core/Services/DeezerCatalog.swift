import Foundation

/// Keyless Deezer public API — 30s previews for songs not in the library yet
/// (Aura `RadarCatalog` pattern).
enum DeezerCatalog {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 12
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    private static let previewLength = 30

    /// Whether a Deezer preview URL has expired (signed `exp=` ~15 minutes).
    static func previewExpired(_ address: String, now: Date = Date(), margin: TimeInterval = 45) -> Bool {
        guard let range = address.range(of: #"exp=\d+"#, options: .regularExpression),
              let stamp = TimeInterval(address[range].dropFirst(4)) else { return false }
        return now.timeIntervalSince1970 + margin >= stamp
    }

    /// Re-resolve a Deezer preview when the signed CDN URL is missing or past `exp=`.
    /// Keeps the original song id / Spotify path so queue + wishlist stay stable.
    static func refreshPreviewIfNeeded(_ song: Song) async -> Song {
        guard song.isPreview else { return song }
        if let preview = song.preview?.trimmingCharacters(in: .whitespacesAndNewlines),
           !preview.isEmpty,
           !previewExpired(preview) {
            return song
        }

        let spotifyId: String? = {
            if song.id.hasPrefix("preview:") {
                let rest = String(song.id.dropFirst("preview:".count))
                return rest.isEmpty ? nil : rest
            }
            return nil
        }()

        guard let fresh = await previewSong(
            title: song.title,
            artist: song.displayArtist,
            album: song.album,
            coverURL: song.coverArt,
            spotifyURL: song.path,
            spotifyId: spotifyId
        ), let newPreview = fresh.preview?.trimmingCharacters(in: .whitespacesAndNewlines),
           !newPreview.isEmpty
        else { return song }

        if newPreview == song.preview { return song }

        return Song(
            id: song.id,
            title: song.title,
            album: song.album ?? fresh.album,
            albumId: song.albumId,
            artist: song.artist ?? fresh.artist,
            artistId: song.artistId,
            artists: song.artists,
            track: song.track,
            discNumber: song.discNumber,
            year: song.year,
            genre: song.genre,
            coverArt: song.coverArt ?? fresh.coverArt,
            size: song.size,
            suffix: song.suffix ?? fresh.suffix,
            duration: song.duration ?? fresh.duration,
            bitRate: song.bitRate,
            samplingRate: song.samplingRate,
            bitDepth: song.bitDepth,
            contentType: song.contentType ?? fresh.contentType,
            path: song.path ?? fresh.path,
            playCount: song.playCount,
            userRating: song.userRating,
            starred: song.starred,
            created: song.created,
            replayGain: song.replayGain,
            preview: newPreview)
    }

    /// Refresh every expired preview in a queue (New Picks / Discover).
    static func refreshPreviews(in songs: [Song]) async -> [Song] {
        guard songs.contains(where: {
            guard $0.isPreview, let preview = $0.preview else { return $0.isPreview }
            return previewExpired(preview)
        }) else { return songs }

        var out = songs
        await withTaskGroup(of: (Int, Song).self) { group in
            for (i, song) in songs.enumerated() where song.isPreview {
                group.addTask {
                    (i, await refreshPreviewIfNeeded(song))
                }
            }
            for await (i, song) in group {
                out[i] = song
            }
        }
        return out
    }

    struct TrackHit: Decodable {
        var id: Int
        var title: String
        var preview: String?
        var artist: Artist?
        var album: Album?

        struct Artist: Decodable { var name: String }
        struct Album: Decodable {
            var title: String?
            var cover_medium: String?
            var cover_big: String?
        }
    }

    private struct SearchPayload: Decodable {
        var data: [TrackHit]?
    }

    /// Best Deezer track match for title + artist; nil when no preview URL.
    static func previewSong(
        title: String,
        artist: String,
        album: String? = nil,
        coverURL: String? = nil,
        spotifyURL: String? = nil,
        spotifyId: String? = nil
    ) async -> Song? {
        let q = [title, artist].filter { !$0.isEmpty }.joined(separator: " ")
        guard !q.isEmpty else { return nil }
        var components = URLComponents(string: "https://api.deezer.com/search/track")
        components?.queryItems = [
            URLQueryItem(name: "q", value: q),
            URLQueryItem(name: "limit", value: "8"),
        ]
        guard let url = components?.url,
              let hit = await bestHit(url: url, title: title, artist: artist),
              let preview = hit.preview, !preview.isEmpty,
              URL(string: preview) != nil
        else { return nil }

        let cover = coverURL
            ?? hit.album?.cover_big
            ?? hit.album?.cover_medium
        let sid = (spotifyId?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
        let id = sid.map { "preview:\($0)" } ?? "deezer-\(hit.id)"
        let link = spotifyURL
            ?? sid.map { "https://open.spotify.com/track/\($0)" }

        return Song(
            id: id,
            title: hit.title.isEmpty ? title : hit.title,
            album: album ?? hit.album?.title,
            albumId: nil,
            artist: hit.artist?.name ?? artist,
            artistId: nil,
            artists: nil,
            track: nil,
            discNumber: nil,
            year: nil,
            genre: nil,
            coverArt: cover,
            size: nil,
            suffix: "mp3",
            duration: previewLength,
            bitRate: nil,
            samplingRate: nil,
            bitDepth: nil,
            contentType: "audio/mpeg",
            path: link,
            playCount: nil,
            userRating: nil,
            starred: nil,
            created: nil,
            replayGain: nil,
            preview: preview)
    }

    private static func bestHit(url: URL, title: String, artist: String) async -> TrackHit? {
        guard let (data, response) = try? await session.data(from: url),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let payload = try? JSONDecoder().decode(SearchPayload.self, from: data),
              let hits = payload.data, !hits.isEmpty
        else { return nil }

        let wantTitle = fold(title)
        let wantArtist = fold(artist)
        let ranked = hits.sorted { a, b in
            score(a, wantTitle: wantTitle, wantArtist: wantArtist)
                > score(b, wantTitle: wantTitle, wantArtist: wantArtist)
        }
        guard let best = ranked.first,
              score(best, wantTitle: wantTitle, wantArtist: wantArtist) > 0
        else { return nil }
        return best
    }

    private static func score(_ hit: TrackHit, wantTitle: String, wantArtist: String) -> Int {
        let t = fold(hit.title)
        let a = fold(hit.artist?.name ?? "")
        var s = 0
        if t == wantTitle { s += 4 }
        else if t.contains(wantTitle) || wantTitle.contains(t) { s += 2 }
        if !wantArtist.isEmpty {
            if a == wantArtist { s += 4 }
            else if a.contains(wantArtist) || wantArtist.contains(a) { s += 2 }
        }
        if hit.preview == nil || hit.preview?.isEmpty == true { s = 0 }
        return s
    }

    private static func fold(_ raw: String) -> String {
        raw.lowercased()
            .folding(options: .diacriticInsensitive, locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
