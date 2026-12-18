import Foundation

struct CompanionTrackLyrics: Equatable {
    var found: Bool
    var content: String?
    var synced: Bool
    var wordSynced: Bool
    var source: String
}

struct WishlistEntry: Codable, Identifiable, Hashable {
    let id: Int64
    var owner: String
    var kind: String
    var spotifyId: String
    var spotifyUrl: String
    var title: String
    var artist: String
    var album: String
    var coverUrl: String
    var acquired: Bool
    var status: String?
    var statusMessage: String?
    var createdAt: String?
    var sourcePlaylistId: String?
    var sourcePlaylistName: String?
    var sharedWith: [String]?
    var sharedBy: String?
}

/// A wishlist song the companion finished downloading into the library.
struct WishlistArrival: Codable, Identifiable, Hashable {
    let id: Int64
    var title: String
    var artist: String
    var album: String
    var albumArtist: String?
    var coverUrl: String?
    var spotifyUrl: String?
    var arrivedAt: String
}

/// A track the companion found outside the Navidrome library.
struct OutsidePick: Codable, Identifiable, Hashable {
    var title: String
    var artist: String
    var album: String?
    var coverUrl: String?
    var spotifyUrl: String
    var spotifyId: String
    var reason: String?

    var id: String { spotifyId.isEmpty ? spotifyUrl : spotifyId }
}

struct SpotifySearchHit: Codable, Identifiable, Hashable {
    var kind: String
    var spotifyId: String
    var spotifyUrl: String
    var title: String
    var artist: String
    var album: String
    var coverUrl: String
    var trackCount: Int?

    var id: String { "\(kind):\(spotifyId)" }
}

/// One track of a Spotify album from `GET /spotify/album/{id}/tracks`.
struct SpotifyAlbumTrack: Codable, Identifiable, Hashable {
    var spotifyId: String
    var spotifyUrl: String
    var title: String
    var artist: String
    var trackNumber: Int?
    var discNumber: Int?
    var durationMs: Int?
    var isrc: String?

    var id: String { spotifyId }
}

struct SpotifyAlbumTracks: Codable, Hashable {
    var albumId: String
    var name: String
    var albumArtist: String
    var coverUrl: String
    var tracks: [SpotifyAlbumTrack]
}

struct WishlistPlaylistImport: Codable {
    var kind: String?
    var playlistId: String?
    var playlistName: String?
    /// Present on `albumImport` responses (alongside `sourcePlaylistName`).
    var albumId: String?
    var albumName: String?
    var added: Int
    var skippedOwned: Int
    var entries: [WishlistEntry]
    var sourcePlaylistId: String?
    var sourcePlaylistName: String?
    var failed: [String]?
    var navidromePlaylistId: String?
    var navidromePlaylistCreated: Bool?
    var navidromeSongsAdded: Int?
    var playlistFile: String?

    /// Display name for banners — playlist or album import.
    var displayName: String? {
        let candidates = [playlistName, albumName, sourcePlaylistName]
        return candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }
}

enum WishlistAddResult {
    case entry(WishlistEntry)
    case playlist(WishlistPlaylistImport)
}

/// Live companion download queue snapshot from `GET /wishlist/downloads`.
struct WishlistDownloadStatus: Codable, Hashable {
    var enabled: Bool = true
    var updatedAt: String?
    var cooldownRemaining: String?
    var cooldownSeconds: Int?
    var active: ActiveWishlistDownload?
    var queue: WishlistDownloadQueueStats = .init()
    var playlists: [WishlistPlaylistProgress] = []
    var items: [WishlistEntry] = []
    var recentLog: [String] = []

    var hasActivity: Bool {
        active != nil
            || queue.total > 0
            || !playlists.isEmpty
            || (cooldownSeconds ?? 0) > 0
    }

    var remainingCount: Int {
        max(queue.total, playlists.reduce(0) { $0 + $1.total })
    }
}

struct WishlistDownloadQueueStats: Codable, Hashable {
    var queued: Int = 0
    var downloading: Int = 0
    var failed: Int = 0
    var retrying: Int = 0
    var total: Int = 0
}

struct ActiveWishlistDownload: Codable, Hashable, Identifiable {
    var entryId: Int64
    var owner: String?
    var kind: String
    var title: String
    var artist: String
    var album: String?
    var spotifyUrl: String?
    var sourcePlaylistId: String?
    var sourcePlaylistName: String?
    var attempt: Int
    var maxAttempts: Int
    var startedAt: String?
    var phase: String
    var detail: String?
    var tracksDone: Int?
    var tracksTotal: Int?
    var elapsedSec: Int

    var id: Int64 { entryId }

    var progressFraction: Double? {
        guard let total = tracksTotal, total > 0 else { return nil }
        let done = Double(tracksDone ?? 0)
        return min(max(done / Double(total), 0), 1)
    }

    var statusLine: String {
        var parts: [String] = []
        if let detail, !detail.isEmpty {
            parts.append(detail)
        } else if !phase.isEmpty {
            parts.append(phase)
        }
        if let total = tracksTotal, total > 0 {
            parts.append("\(tracksDone ?? 0)/\(total)")
        }
        return parts.isEmpty ? "Downloading…" : parts.joined(separator: " · ")
    }
}

struct WishlistPlaylistProgress: Codable, Hashable, Identifiable {
    var playlistId: String
    var playlistName: String
    var queued: Int
    var downloading: Int
    var failed: Int
    var total: Int
    var currentTitle: String?
    var currentArtist: String?
    var percent: Int

    var id: String { playlistId }

    var displayName: String {
        playlistName.isEmpty ? "Playlist" : playlistName
    }

    var progressFraction: Double {
        min(max(Double(percent) / 100, 0), 1)
    }

    var subtitle: String {
        if let title = currentTitle, !title.isEmpty {
            if let artist = currentArtist, !artist.isEmpty {
                return "\(title) — \(artist)"
            }
            return title
        }
        var parts: [String] = []
        if downloading > 0 { parts.append("\(downloading) downloading") }
        if queued > 0 { parts.append("\(queued) queued") }
        if failed > 0 { parts.append("\(failed) failed") }
        return parts.isEmpty ? "\(total) left" : parts.joined(separator: " · ")
    }
}

/// Client for the Drome companion server. Authentication reuses the same
/// Subsonic token credentials; the companion verifies them against Navidrome.
/// Someone else on this Navidrome server who uses Drome (companion `/people`).
struct CompanionPerson: Codable, Identifiable, Hashable {
    var username: String
    var displayName: String
    var id: String { username }
}

/// A song another person sent to this user's inbox.
struct Handoff: Codable, Identifiable, Hashable {
    var id: Int64
    var from: String
    var fromName: String
    var note: String
    var song: Song
    var createdAt: String
    var seen: Bool

    var createdDate: Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: createdAt)
    }
}

struct HandoffInboxPage: Codable, Hashable {
    var handoffs: [Handoff]
    var unseen: Int
}

/// One play shared with housemates.
struct SharedPlay: Codable, Hashable {
    var song: Song
    var playedAt: String
}

/// Someone else who shares what they play (companion `/housemates`).
struct Housemate: Codable, Identifiable, Hashable {
    var username: String
    var displayName: String
    var plays: [SharedPlay]
    var id: String { username }
}

/// A daily blend of this person's and one housemate's shared plays.
/// Both people get the same tape for the same day.
struct Mixtape: Codable, Identifiable, Hashable {
    var username: String
    var displayName: String
    var day: String
    var inCommon: Int
    var songs: [Song]
    var id: String { username }
}

extension Mixtape {
    static func today(_ now: Date = Date()) -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: now)
    }
}

struct HousematesPage: Codable, Hashable {
    var sharing: Bool
    var housemates: [Housemate]
    /// Optional so an older companion (no mixtapes yet) still decodes.
    var mixtapes: [Mixtape]?
}

struct HousemateSettings: Codable, Hashable {
    var sharing: Bool
    var hidden: Int
}

struct DromeWishlistClient {
    enum WishlistError: LocalizedError {
        case notConfigured
        case server(String)

        var errorDescription: String? {
            switch self {
            case .notConfigured:
                return "No companion server configured. Set its URL in Settings."
            case .server(let message):
                return message
            }
        }
    }

    private struct ServerError: Decodable {
        var error: String?
    }

    struct EmptyWishlistResponse: Decodable {}

    let baseURL: URL
    let session: URLSession
    /// Provides fresh Subsonic auth query items (u/t/s and friends).
    let authItems: () -> [URLQueryItem]

    private func url(_ path: String, extraQuery: [URLQueryItem] = []) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw WishlistError.notConfigured
        }
        var base = components.path
        if base.hasSuffix("/") { base.removeLast() }
        components.path = base + path
        var items = authItems().filter { ["u", "t", "s"].contains($0.name) }
        items.append(contentsOf: extraQuery)
        components.queryItems = items
        guard let url = components.url else { throw WishlistError.notConfigured }
        return url
    }

    private func sendRaw(path: String, method: String,
                         extraQuery: [URLQueryItem] = [],
                         body: (some Encodable)? = Optional<Int>.none,
                         timeout: TimeInterval? = nil) async throws -> (Data, Int) {
        var request = URLRequest(url: try url(path, extraQuery: extraQuery))
        request.httpMethod = method
        // Companion GETs (mixes, search, list) should fail fast; leave session
        // defaults for long POSTs/downloads that share this URLSession.
        if let timeout {
            request.timeoutInterval = timeout
        } else if method.uppercased() == "GET" {
            request.timeoutInterval = ServerURLNormalization.companionGETTimeout
        }
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let message = (try? JSONDecoder().decode(ServerError.self, from: data))?.error
            if let message, !message.isEmpty {
                throw WishlistError.server(message)
            }
            if status == 401 || status == 403 {
                throw WishlistError.server("Auth failed (HTTP \(status)).")
            }
            throw WishlistError.server("Companion server error (HTTP \(status)).")
        }
        return (data, status)
    }

    private func send<T: Decodable>(_ type: T.Type, path: String, method: String,
                                    extraQuery: [URLQueryItem] = [],
                                    body: (some Encodable)? = Optional<Int>.none,
                                    timeout: TimeInterval? = nil) async throws -> T {
        let (data, _) = try await sendRaw(
            path: path, method: method, extraQuery: extraQuery, body: body, timeout: timeout)
        if T.self == EmptyWishlistResponse.self {
            return EmptyWishlistResponse() as! T
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func list() async throws -> [WishlistEntry] {
        struct ListResponse: Decodable { var entries: [WishlistEntry] }
        return try await send(ListResponse.self, path: "/wishlist", method: "GET").entries
    }

    /// Live SpotiFLAC / wishlist download progress for the signed-in user.
    func downloadStatus() async throws -> WishlistDownloadStatus {
        try await send(WishlistDownloadStatus.self, path: "/wishlist/downloads", method: "GET")
    }

    /// Wishlist songs that finished downloading, newest first. Older
    /// companion servers don't have this (HTTP 404 → error).
    func arrivals(limit: Int = 40) async throws -> [WishlistArrival] {
        struct Response: Decodable { var arrivals: [WishlistArrival] }
        return try await send(Response.self, path: "/wishlist/arrivals", method: "GET",
                              extraQuery: [URLQueryItem(name: "limit", value: String(limit))]).arrivals
    }

    func search(query: String, types: String = "track,album,playlist", limit: Int = 10) async throws -> [SpotifySearchHit] {
        struct SearchResponse: Decodable { var results: [SpotifySearchHit] }
        return try await send(
            SearchResponse.self,
            path: "/spotify/search",
            method: "GET",
            extraQuery: [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "type", value: types),
                URLQueryItem(name: "limit", value: String(min(max(limit, 1), 10))),
            ]
        ).results
    }

    /// Raw `.lrc` sidecar from the music library (preserves word timestamps).
    func trackLyrics(title: String, artist: String) async throws -> CompanionTrackLyrics {
        struct Response: Decodable {
            var found: Bool
            var content: String?
            var synced: Bool?
            var wordSynced: Bool?
            var source: String?
        }
        let response = try await send(
            Response.self,
            path: "/lyrics/track",
            method: "GET",
            extraQuery: [
                URLQueryItem(name: "title", value: title),
                URLQueryItem(name: "artist", value: artist),
            ]
        )
        return CompanionTrackLyrics(
            found: response.found,
            content: response.content,
            synced: response.synced ?? false,
            wordSynced: response.wordSynced ?? false,
            source: response.source ?? "sidecar")
    }

    /// Library-relative paths (no extension) of songs whose lyrics have swear
    /// words, for Clean mode. Older companions return 404 → error.
    func explicitSongPaths() async throws -> [String] {
        struct Response: Decodable { var paths: [String] }
        return try await send(Response.self, path: "/lyrics/explicit", method: "GET").paths
    }

    /// Fuzzy lyrics search against the companion's library-wide index (.lrc sidecars).
    /// Failures should be treated as empty — local cache remains the offline path.
    func searchLyrics(query: String, limit: Int = 40) async throws -> [LyricsSearchMatch] {
        struct RemoteHit: Decodable {
            var songId: String?
            var title: String
            var artist: String
            var album: String
            var snippet: String
            var matchedLine: String?
            var score: Double?
            var matchRanges: [[Int]]?
        }
        struct Response: Decodable { var results: [RemoteHit] }
        let response = try await send(
            Response.self,
            path: "/lyrics/search",
            method: "GET",
            extraQuery: [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "limit", value: String(min(max(limit, 1), 80))),
            ]
        )
        return response.results.map { hit in
            let ranges: [(location: Int, length: Int)] = (hit.matchRanges ?? []).compactMap { pair in
                guard pair.count >= 2, pair[0] >= 0, pair[1] > 0 else { return nil }
                return (pair[0], pair[1])
            }
            let line = hit.matchedLine ?? hit.snippet
            return LyricsSearchMatch(
                songId: hit.songId ?? "",
                title: hit.title,
                artist: hit.artist,
                album: hit.album,
                snippet: hit.snippet,
                matchedLine: line,
                matchUTF16Ranges: ranges,
                score: hit.score ?? 0,
                accessibilityLabel: "Lyric match: \(line)",
                source: "server"
            )
        }
    }

    /// Songs Spotify has for artists this listener plays that are not in
    /// Navidrome. `artists` comes from local play history — stars are optional.
    /// `spotifyUrl` is what `add(spotifyLink:)` downloads.
    func outsidePicks(artists: [String]) async throws -> [OutsidePick] {
        struct Response: Decodable {
            var picks: [OutsidePick]
            var note: String?
        }
        let seeds = artists
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(6)
        let response = try await send(
            Response.self,
            path: "/recommendations/outside",
            method: "GET",
            extraQuery: seeds.map { URLQueryItem(name: "artists", value: $0) },
            timeout: 30)
        return response.picks
    }

    /// Companion Discover inbox — review picks without auto-download.
    func discoverPicks() async throws -> [OutsidePick] {
        struct Response: Decodable {
            var picks: [OutsidePick]
            var note: String?
        }
        let response = try await send(
            Response.self,
            path: "/recommendations/discover",
            method: "GET",
            timeout: 30)
        return response.picks
    }

    // MARK: - Hand-offs

    /// Everyone else on this server who has used Drome with the companion.
    func people() async throws -> [CompanionPerson] {
        struct Response: Decodable { var people: [CompanionPerson] }
        return try await send(Response.self, path: "/people", method: "GET").people
    }

    /// Send `song` (with an optional note) to `username`'s Home inbox.
    func sendHandoff(song: Song, to username: String, note: String) async throws {
        struct Body: Encodable { var to: String; var note: String; var song: Song }
        // Rating, like and play count are the sender's — not the recipient's.
        var shared = song
        shared.userRating = nil
        shared.starred = nil
        shared.playCount = nil
        _ = try await sendRaw(
            path: "/handoffs", method: "POST",
            body: Body(to: username, note: note, song: shared))
    }

    func handoffInbox() async throws -> HandoffInboxPage {
        try await send(HandoffInboxPage.self, path: "/handoffs/inbox", method: "GET")
    }

    func markHandoffsSeen(ids: [Int64]) async throws {
        struct Body: Encodable { var ids: [Int64] }
        _ = try await sendRaw(path: "/handoffs/seen", method: "POST", body: Body(ids: ids))
    }

    func dismissHandoff(id: Int64) async throws {
        _ = try await sendRaw(path: "/handoffs/\(id)", method: "DELETE")
    }

    // MARK: - Housemates

    /// `day` is today's local date, so the daily mixtape turns over at local midnight.
    func housemates(day: String = Mixtape.today()) async throws -> HousematesPage {
        try await send(
            HousematesPage.self, path: "/housemates", method: "GET",
            extraQuery: [URLQueryItem(name: "day", value: day)])
    }

    func housemateSettings() async throws -> HousemateSettings {
        try await send(HousemateSettings.self, path: "/housemates/settings", method: "GET")
    }

    func setHousemateSharing(_ on: Bool) async throws -> HousemateSettings {
        struct Body: Encodable { var sharing: Bool }
        return try await send(
            HousemateSettings.self, path: "/housemates/settings", method: "PUT",
            body: Body(sharing: on))
    }

    /// Upload plays; the companion ignores them unless sharing is on.
    func uploadPlays(_ plays: [SharedPlay]) async throws {
        struct Body: Encodable { var plays: [SharedPlay] }
        _ = try await sendRaw(path: "/plays", method: "POST", body: Body(plays: plays))
    }

    func mySharedPlays() async throws -> [SharedPlay] {
        struct Response: Decodable { var plays: [SharedPlay] }
        return try await send(Response.self, path: "/plays/mine", method: "GET").plays
    }

    func hideSharedSong(id: String) async throws {
        struct Body: Encodable { var songId: String }
        _ = try await sendRaw(path: "/plays/hidden", method: "POST", body: Body(songId: id))
    }

    func unhideAllSharedSongs() async throws {
        _ = try await sendRaw(path: "/plays/hidden", method: "DELETE")
    }

    // MARK: - Karaoke (sing-along instrumentals)

    /// Whether the companion can make instrumentals (Demucs installed).
    func singAlongAvailable() async throws -> Bool {
        struct Response: Decodable { var available: Bool }
        // The first call runs the server's dependency check (imports torch).
        return try await send(Response.self, path: "/singalong", method: "GET", timeout: 75).available
    }

    func singAlongStatus(songId: String) async throws -> SingAlongStatus {
        try await send(SingAlongStatus.self, path: "/singalong/\(Self.pathSafe(songId))", method: "GET")
    }

    /// `now`: the playing song (front of the queue). Otherwise a prefetch.
    func requestSingAlong(songId: String, now: Bool) async throws -> SingAlongStatus {
        try await send(
            SingAlongStatus.self, path: "/singalong/\(Self.pathSafe(songId))", method: "POST",
            extraQuery: [URLQueryItem(name: "when", value: now ? "now" : "later")])
    }

    /// Streamable karaoke mix with vocals at `vocals`% (0 = instrumental; one
    /// of the ready status's levels). Auth rides in the query like Subsonic streams.
    func singAlongAudioURL(songId: String, vocals: Int) -> URL? {
        try? url(
            "/singalong/\(Self.pathSafe(songId))/audio.m4a",
            extraQuery: [URLQueryItem(name: "vocals", value: String(vocals))])
    }

    /// When someone is singing in the song ([[startMs, endMs], …] on the
    /// audio's timeline), from the companion's separated vocals.
    func singAlongActivity(songId: String) async throws -> [VocalSegment] {
        struct Response: Decodable { var segments: [[Int]] }
        let response = try await send(
            Response.self,
            path: "/singalong/\(Self.pathSafe(songId))/activity.json",
            method: "GET")
        return response.segments.compactMap { pair in
            guard pair.count == 2, pair[1] > pair[0] else { return nil }
            return VocalSegment(startMs: pair[0], endMs: pair[1])
        }
    }

    /// The karaoke game's melody file (raw JSON, for `KaraokeMelody.decode`
    /// and the phone's cache). Companions from before the game: 404.
    func singAlongMelodyData(songId: String) async throws -> Data {
        try await sendRaw(path: "/singalong/\(Self.pathSafe(songId))/melody.json", method: "GET").0
    }

    /// The separated lead vocal (mono), for the guide voice and the voice match.
    func singAlongVoiceURL(songId: String) -> URL? {
        try? url("/singalong/\(Self.pathSafe(songId))/voice.m4a")
    }

    /// Songs with a karaoke track made, for the game's song list. Companions
    /// from before the game: 404.
    func singAlongReady() async throws -> [KaraokeReadySong] {
        struct Response: Decodable { var songs: [KaraokeReadySong] }
        return try await send(Response.self, path: "/singalong/ready", method: "GET").songs
    }

    /// Whether this companion knows the Karaoke game; nil when it couldn't
    /// be reached. (An older one answers /singalong/ready as a song called
    /// "ready", or not at all.)
    func supportsKaraoke() async -> Bool? {
        struct Probe: Decodable { var songs: [KaraokeReadySong]? }
        do {
            let (data, _) = try await sendRaw(path: "/singalong/ready", method: "GET")
            return (try? JSONDecoder().decode(Probe.self, from: data))?.songs != nil
        } catch is WishlistError {
            return false
        } catch {
            return nil
        }
    }

    /// Downloads a karaoke file to `destination`, replacing what's there.
    /// `progress` gets the fraction of bytes received (when the server
    /// sends a length), on any thread.
    func downloadSingAlongFile(from remote: URL, to destination: URL,
                               progress: (@Sendable (Double) -> Void)? = nil) async throws {
        var request = URLRequest(url: remote)
        request.timeoutInterval = 120
        let delegate = progress.map(DownloadProgressDelegate.init)
        let (tmp, response) = try await session.download(for: request, delegate: delegate)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw WishlistError.server("Couldn't download the karaoke track (HTTP \(status)).")
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tmp, to: destination)
    }

    private static func pathSafe(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
    }

    /// Track-focused search used by missing-track recommend UIs.
    func searchSpotify(query: String, limit: Int = 10) async throws -> [SpotifySearchHit] {
        try await search(query: query, types: "track", limit: limit)
    }

    /// Every track on one Spotify album (read only — adds nothing).
    func albumTracks(spotifyAlbumId: String) async throws -> SpotifyAlbumTracks {
        // Album + track pages + ISRC lookup on the server: give it longer than a search.
        try await send(
            SpotifyAlbumTracks.self,
            path: "/spotify/album/\(Self.pathSafe(spotifyAlbumId))/tracks",
            method: "GET",
            timeout: 30)
    }

    func artistImageURL(name: String) async throws -> String {
        struct Response: Decodable { var imageUrl: String }
        return try await send(Response.self, path: "/spotify/artist-image", method: "GET",
                              extraQuery: [URLQueryItem(name: "name", value: name)]).imageUrl
    }

    func add(spotifyLink: String) async throws -> WishlistAddResult {
        struct Body: Encodable { var url: String }
        let (data, _) = try await sendRaw(path: "/wishlist", method: "POST", body: Body(url: spotifyLink))
        return try decodeAddResult(from: data)
    }

    /// Paste one or many Spotify links (tracks, albums, playlists).
    func add(spotifyLinks: [String]) async throws -> WishlistAddResult {
        let cleaned = spotifyLinks
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else {
            throw WishlistError.server("No Spotify links to import.")
        }
        if cleaned.count == 1 {
            return try await add(spotifyLink: cleaned[0])
        }
        struct Body: Encodable { var urls: [String] }
        let (data, _) = try await sendRaw(path: "/wishlist", method: "POST", body: Body(urls: cleaned))
        return try decodeAddResult(from: data)
    }

    private func decodeAddResult(from data: Data) throws -> WishlistAddResult {
        // Server returns bulk payloads for playlists (`playlistImport`) and albums
        // (`albumImport`). Both share the WishlistPlaylistImport shape. Accepting
        // only `playlistImport` made album Adds look broken after a successful POST.
        if let importResult = try? JSONDecoder().decode(WishlistPlaylistImport.self, from: data),
           Self.isBulkImportKind(importResult.kind) {
            return .playlist(importResult)
        }
        do {
            let entry = try JSONDecoder().decode(WishlistEntry.self, from: data)
            return .entry(entry)
        } catch {
            // Last resort: import-shaped JSON without a recognized kind still
            // means the server queued entries — don’t surface a decode failure.
            if let importResult = try? JSONDecoder().decode(WishlistPlaylistImport.self, from: data),
               importResult.added > 0 || !importResult.entries.isEmpty || importResult.skippedOwned > 0 {
                return .playlist(importResult)
            }
            throw error
        }
    }

    private static func isBulkImportKind(_ kind: String?) -> Bool {
        guard let kind = kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !kind.isEmpty else { return false }
        return kind == "playlistimport"
            || kind == "albumimport"
            || kind.hasSuffix("import")
    }

    func delete(id: Int64) async throws {
        _ = try await send(EmptyWishlistResponse.self, path: "/wishlist/\(id)", method: "DELETE")
    }

    func deleteSourcePlaylist(id: String) async throws {
        _ = try await send(EmptyWishlistResponse.self, path: "/wishlist/source/\(id)", method: "DELETE")
    }

    /// Deletes Playlists/<name>.m3u(8) on the music library host so Navidrome
    /// cannot recreate a playlist the user just removed in Drome.
    func purgeLibraryPlaylistFile(name: String) async throws {
        _ = try await send(
            EmptyWishlistResponse.self,
            path: "/playlists/library-file",
            method: "DELETE",
            extraQuery: [
                URLQueryItem(name: "name", value: name),
                URLQueryItem(name: "force", value: "1"),
            ])
    }

    func setAcquired(id: Int64, acquired: Bool) async throws {
        struct Body: Encodable { var acquired: Bool }
        _ = try await send(EmptyWishlistResponse.self, path: "/wishlist/\(id)", method: "PATCH",
                           body: Body(acquired: acquired))
    }

    /// Re-queue a failed (or skipped) download with a fresh attempt budget.
    func retry(id: Int64) async throws -> WishlistEntry {
        try await send(WishlistEntry.self, path: "/wishlist/\(id)/retry", method: "POST")
    }

    func share(id: Int64, with user: String, remove: Bool = false) async throws {
        struct Body: Encodable { var user: String; var remove: Bool }
        _ = try await send(EmptyWishlistResponse.self, path: "/wishlist/\(id)/share", method: "POST",
                           body: Body(user: user, remove: remove))
    }

    func shareList(with user: String, remove: Bool = false) async throws {
        struct Body: Encodable { var user: String; var remove: Bool }
        _ = try await send(EmptyWishlistResponse.self, path: "/wishlist/share", method: "POST",
                           body: Body(user: user, remove: remove))
    }

    struct TrackShareResponse: Decodable {
        var url: String
        var token: String?
        var coverUrl: String?
    }

    func createTrackShare(songId: String, title: String, artist: String, album: String,
                          accent: String, coverJPEG: Data?) async throws -> URL {
        struct Body: Encodable {
            var songId: String
            var title: String
            var artist: String
            var album: String
            var accent: String
            var coverJpegBase64: String?
        }
        let body = Body(
            songId: songId, title: title, artist: artist, album: album, accent: accent,
            coverJpegBase64: coverJPEG?.base64EncodedString())
        let created = try await send(TrackShareResponse.self, path: "/share/track", method: "POST", body: body)
        guard var url = URL(string: created.url) else {
            throw WishlistError.server("Companion server returned an invalid share URL.")
        }
        if URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.contains(where: { $0.name == "song" }) != true,
           var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            var items = comps.queryItems ?? []
            items.append(URLQueryItem(name: "song", value: songId))
            comps.queryItems = items
            url = comps.url ?? url
        }
        return url
    }

    struct LinkShareResponse: Decodable {
        var url: String
        var token: String?
        var coverUrl: String?
    }

    /// A share page for anything that isn't a single song (albums, artists,
    /// playlists, stations, podcasts, Arcade challenges). `deep` is the
    /// drome:// link the page hands to the app.
    func createLinkShare(kind: String, ref: String, title: String, subtitle: String, detail: String,
                         accent: String, deep: URL, coverJPEG: Data?) async throws -> URL {
        struct Body: Encodable {
            var kind: String
            var ref: String
            var title: String
            var subtitle: String
            var detail: String
            var accent: String
            var deep: String
            var coverJpegBase64: String?
        }
        let body = Body(
            kind: kind, ref: ref, title: title, subtitle: subtitle, detail: detail, accent: accent,
            deep: deep.absoluteString, coverJpegBase64: coverJPEG?.base64EncodedString())
        let created = try await send(LinkShareResponse.self, path: "/share/link", method: "POST", body: body)
        guard let url = URL(string: created.url) else {
            throw WishlistError.server("Companion server returned an invalid share URL.")
        }
        return url
    }

}

// MARK: - Books (search, releases, qBittorrent downloads, EPUB shelf)

extension DromeWishlistClient {
    func booksStatus() async throws -> BooksStatus {
        try await send(BooksStatus.self, path: "/books/status", method: "GET", timeout: 12)
    }

    func searchBooks(query: String, kind: BookKind) async throws -> (results: [BookMeta], issues: [BookSearchIssue]) {
        struct Response: Decodable {
            var results: [BookMeta]
            var errors: [BookSearchIssue]?
        }
        let response = try await send(
            Response.self, path: "/books/search", method: "GET",
            extraQuery: [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "kind", value: kind.rawValue),
            ],
            timeout: 25)
        return (response.results, response.errors ?? [])
    }

    func bookReleases(for book: BookMeta, kind: BookKind) async throws -> (releases: [BookRelease], issues: [BookSearchIssue]) {
        struct Body: Encodable {
            var book: BookMeta
            var kind: String
        }
        struct Response: Decodable {
            var releases: [BookRelease]
            var errors: [BookSearchIssue]?
        }
        // Indexers and qBittorrent plugins can take a while; the server caps it at 40s.
        let response = try await send(
            Response.self, path: "/books/releases", method: "POST",
            body: Body(book: book, kind: kind.rawValue), timeout: 50)
        return (response.releases, response.errors ?? [])
    }

    func downloadBook(_ book: BookMeta, kind: BookKind, releaseId: String) async throws -> BookDownload {
        struct Body: Encodable {
            var book: BookMeta
            var kind: String
            var releaseId: String
        }
        return try await send(
            BookDownload.self, path: "/books/downloads", method: "POST",
            body: Body(book: book, kind: kind.rawValue, releaseId: releaseId))
    }

    func bookDownloads() async throws -> [BookDownload] {
        struct Response: Decodable { var downloads: [BookDownload] }
        return try await send(Response.self, path: "/books/downloads", method: "GET").downloads
    }

    func cancelBookDownload(id: Int64) async throws {
        _ = try await sendRaw(path: "/books/downloads/\(id)", method: "DELETE")
    }

    func retryBookDownload(id: Int64) async throws -> BookDownload {
        try await send(BookDownload.self, path: "/books/downloads/\(id)/retry", method: "POST")
    }

    func bookShelf() async throws -> [ShelfBook] {
        struct Response: Decodable { var books: [ShelfBook] }
        return try await send(Response.self, path: "/books/shelf", method: "GET").books
    }

    /// The EPUB sidecar for an audiobook, matched by title/author like lyrics.
    func shelfMatch(title: String, author: String) async throws -> ShelfBook? {
        try await shelfLookup(title: title, author: author).book
    }

    /// What the companion has for an audiobook: its EPUB, or else the ebook
    /// download for it that's still on the way (or failed). Companions from
    /// before downloads were reported here just leave `pending` out.
    struct ShelfLookup {
        var book: ShelfBook?
        var pending: BookDownload?
    }

    func shelfLookup(title: String, author: String) async throws -> ShelfLookup {
        struct Response: Decodable {
            var found: Bool
            var book: ShelfBook?
            var pending: BookDownload?

            enum CodingKeys: String, CodingKey { case found, book, pending }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                found = try c.decode(Bool.self, forKey: .found)
                book = try c.decodeIfPresent(ShelfBook.self, forKey: .book)
                // Progress is a nicety: a shape this app doesn't know mustn't
                // hide the answer.
                pending = try? c.decodeIfPresent(BookDownload.self, forKey: .pending)
            }
        }
        let response = try await send(
            Response.self, path: "/books/shelf/match", method: "GET",
            extraQuery: [
                URLQueryItem(name: "title", value: title),
                URLQueryItem(name: "author", value: author),
            ])
        return ShelfLookup(book: response.found ? response.book : nil, pending: response.pending)
    }

    /// Authenticated file URL (auth rides in the query like Subsonic streams).
    func shelfFileURL(id: String) -> URL? {
        try? url("/books/shelf/\(Self.pathSafe(id))/file")
    }

    func shelfCoverURL(id: String) -> URL? {
        try? url("/books/shelf/\(Self.pathSafe(id))/cover")
    }

    /// Downloads the ebook into a temp file named after the book, ready to
    /// hand to Apple Books / Files via the share sheet.
    func downloadShelfFile(_ book: ShelfBook) async throws -> URL {
        guard let remote = shelfFileURL(id: book.id) else { throw WishlistError.notConfigured }
        var request = URLRequest(url: remote)
        request.timeoutInterval = 120
        let (tmp, response) = try await session.download(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw WishlistError.server("Couldn't download the book (HTTP \(status)).")
        }
        let safe = book.title
            .components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>"))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DromeBooks", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent((safe.isEmpty ? "Book" : safe) + "." + book.format)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        return dest
    }
}

// MARK: - Concerts (Ticketmaster through the companion's key)

extension DromeWishlistClient {
    /// A companion from before concerts (HTTP 404).
    struct ConcertsUnsupported: Error {}

    /// Upcoming shows for these artists through the companion's Ticketmaster
    /// key (`DROME_TICKETMASTER_API_KEY`), as raw JSON for the iOS app's
    /// `CompanionConcerts.parse`. A server without a key answers
    /// `{"enabled": false}`.
    func concerts(artists: [String], latitude: Double?, longitude: Double?,
                  radiusMiles: Int = 150) async throws -> Data {
        // One `artist` per name: a comma list would split "Tyler, The Creator".
        var items = artists.map { URLQueryItem(name: "artist", value: $0) }
        if let latitude, let longitude {
            items.append(URLQueryItem(name: "lat", value: String(format: "%.2f", latitude)))
            items.append(URLQueryItem(name: "lon", value: String(format: "%.2f", longitude)))
            items.append(URLQueryItem(name: "radius", value: String(radiusMiles)))
        }
        guard var components = URLComponents(
            url: try url("/concerts", extraQuery: items), resolvingAgainstBaseURL: false)
        else { throw WishlistError.notConfigured }
        // URLComponents leaves "+" and ";" as typed, but the Go server reads
        // "+" as a space ("Florence + the Machine") and drops pairs with ";".
        components.percentEncodedQuery = components.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
            .replacingOccurrences(of: ";", with: "%3B")
        guard let address = components.url else { throw WishlistError.notConfigured }
        var request = URLRequest(url: address)
        // The server asks Ticketmaster about each artist it hasn't cached, five
        // a second, so a first look at 30 artists takes several seconds; a
        // server that's out of reach shouldn't hold the page longer than this.
        request.timeoutInterval = 25
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { throw ConcertsUnsupported() }
        guard (200..<300).contains(status) else {
            let message = (try? JSONDecoder().decode(ServerError.self, from: data))?.error
            if let message, !message.isEmpty { throw WishlistError.server(message) }
            if status == 401 || status == 403 {
                throw WishlistError.server("Auth failed (HTTP \(status)).")
            }
            throw WishlistError.server("Companion server error (HTTP \(status)).")
        }
        return data
    }
}

/// Reports a download's byte progress (async `download(for:)` has no
/// progress of its own). Trust challenges still go to the session delegate.
private final class DownloadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(_ onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted, options: [.new]) { [onProgress] progress, _ in
            onProgress(progress.fractionCompleted)
        }
    }
}
