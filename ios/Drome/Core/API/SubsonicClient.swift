import Foundation
import CryptoKit

/// Client for the Subsonic/OpenSubsonic REST API as implemented by Navidrome.
/// Uses token authentication: a fresh random salt per request and
/// `token = md5(password + salt)`, so the password itself is never sent.
final class SubsonicClient {
    static let apiVersion = "1.16.1"
    static let clientName = "Boop"

    let account: Account
    let session: URLSession
    /// Cover bytes only. Kept off `session` so a search or biography call
    /// cannot sit on the few connections a fast grid of covers needs.
    let imageSession: URLSession
    private let password: String
    /// Active base URL (home LAN vs away). Defaults to home when set, else server.
    /// Locked: artwork loads and streams read it off the main thread while a
    /// reachability probe can switch it.
    var baseURL: URL {
        baseLock.lock()
        defer { baseLock.unlock() }
        return _baseURL
    }
    private var _baseURL: URL
    private let baseLock = NSLock()
    /// Stable salt/token for media URLs (cover art, stream, download) so SwiftUI
    /// image views and AVPlayer items keep a constant URL across redraws.
    private let mediaSalt: String
    private let mediaToken: String
    private let nativeTokenLock = NSLock()
    private var cachedNativeToken: String?
    private var cachedNativeTokenAt: Date?
    private let scopeLock = NSLock()
    private var scopedMusicFolderIDs: [String] = []

    /// When the server keeps audiobooks or meditations in their own Navidrome
    /// libraries, music calls are pinned to the music libraries so those never
    /// show up in Home, shuffle, search or mixes. Empty means "every library"
    /// (the default). `NonMusicCatalog` filters whatever still slips through.
    var musicScopeFolderIDs: [String] {
        get {
            scopeLock.lock()
            defer { scopeLock.unlock() }
            return scopedMusicFolderIDs
        }
        set {
            scopeLock.lock()
            scopedMusicFolderIDs = newValue
            scopeLock.unlock()
        }
    }

    /// `musicFolderId` query items for music-only calls (empty when unscoped).
    func musicScopeItems() -> [URLQueryItem] {
        musicScopeFolderIDs.map { URLQueryItem(name: "musicFolderId", value: $0) }
    }

    private var listen: NonMusicCatalog { .shared }

    init(account: Account, password: String) {
        self.account = account
        self.password = password
        self._baseURL = account.homeURL ?? account.serverURL
        let salt = Self.randomSalt()
        self.mediaSalt = salt
        self.mediaToken = Insecure.MD5.hash(data: Data((password + salt).utf8))
            .map { String(format: "%02x", $0) }
            .joined()

        let host = (account.homeURL ?? account.serverURL).host
        let delegate = account.allowSelfSigned
            ? ServerTrustDelegate(trustedHost: host)
            : nil

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 180
        config.timeoutIntervalForResource = 300
        config.httpMaximumConnectionsPerHost = 6
        config.urlCache = URLCache(memoryCapacity: 16 * 1024 * 1024,
                                   diskCapacity: 32 * 1024 * 1024)
        self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

        let images = URLSessionConfiguration.default
        images.timeoutIntervalForRequest = 20
        images.timeoutIntervalForResource = 40
        // Navidrome is often HTTP/1.1, which otherwise allows only a handful
        // of cover requests at once. A fast network can fill a rail in one burst.
        // (ImageLoader caps how many it starts; Diagnostics can raise it to 24.)
        images.httpMaximumConnectionsPerHost = 24
        // No URLCache: cover URLs carry a per-launch auth salt, so its copies
        // were never read again after a relaunch. ImageLoader keeps its own
        // memory and disk caches keyed by cover id.
        images.urlCache = nil
        images.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Proxies in front of Navidrome (Cloudflare Access and the like) need
        // these on cover requests too, not only on API calls.
        let headers = account.customHeaders.filter { !$0.key.isEmpty }
        if !headers.isEmpty {
            images.httpAdditionalHeaders = headers
        }
        self.imageSession = URLSession(configuration: images, delegate: delegate, delegateQueue: nil)
    }

    /// Switch between home and away base URLs (Nautiline-style).
    func setBaseURL(_ url: URL) {
        baseLock.lock()
        _baseURL = url
        baseLock.unlock()
    }

    private func applyCustomHeaders(to request: inout URLRequest) {
        for (key, value) in account.customHeaders where !key.isEmpty {
            request.setValue(value, forHTTPHeaderField: key)
        }
    }

    // MARK: - Auth

    /// Fresh salt + md5 token per API call, per the Subsonic auth spec.
    func authQueryItems() -> [URLQueryItem] {
        authQueryItems(salt: Self.randomSalt())
    }

    /// Session-stable credentials for long-lived media URLs.
    private func mediaAuthQueryItems() -> [URLQueryItem] {
        [
            URLQueryItem(name: "u", value: account.username),
            URLQueryItem(name: "t", value: mediaToken),
            URLQueryItem(name: "s", value: mediaSalt),
            URLQueryItem(name: "v", value: Self.apiVersion),
            URLQueryItem(name: "c", value: Self.clientName),
            URLQueryItem(name: "f", value: "json"),
        ]
    }

    private func authQueryItems(salt: String) -> [URLQueryItem] {
        let token = Insecure.MD5.hash(data: Data((password + salt).utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return [
            URLQueryItem(name: "u", value: account.username),
            URLQueryItem(name: "t", value: token),
            URLQueryItem(name: "s", value: salt),
            URLQueryItem(name: "v", value: Self.apiVersion),
            URLQueryItem(name: "c", value: Self.clientName),
            URLQueryItem(name: "f", value: "json"),
        ]
    }

    static func randomSalt(length: Int = 16) -> String {
        let chars = "abcdefghijklmnopqrstuvwxyz0123456789"
        return String((0..<length).compactMap { _ in chars.randomElement() })
    }

    // MARK: - Request plumbing

    func endpointURL(_ endpoint: String, parameters: [URLQueryItem] = [],
                     stableMediaAuth: Bool = false, base: URL? = nil) -> URL? {
        guard var components = URLComponents(url: base ?? baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        var path = components.path
        if path.hasSuffix("/") { path.removeLast() }
        components.path = path + "/rest/" + endpoint
        let auth = stableMediaAuth ? mediaAuthQueryItems() : authQueryItems()
        components.queryItems = auth + parameters
        // URLComponents leaves "+" alone, but servers read it as a space —
        // "You + Sam" or a search for "C++" would arrive mangled.
        components.percentEncodedQuery = components.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    @discardableResult
    func request<P: Decodable>(_ payload: P.Type, endpoint: String,
                               parameters: [URLQueryItem] = [],
                               timeout: TimeInterval? = nil,
                               base: URL? = nil) async throws -> P {
        guard let url = endpointURL(endpoint, parameters: parameters, base: base) else {
            throw SubsonicError.invalidURL
        }
        var urlRequest = URLRequest(url: url)
        applyCustomHeaders(to: &urlRequest)
        // Per-request timeout overrides the session's long defaults (used for
        // streaming/downloads) when callers need a snappy failure — e.g. login.
        if let timeout {
            urlRequest.timeoutInterval = timeout
        }
        let (data, response) = try await session.data(for: urlRequest)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw SubsonicError.http(status: http.statusCode)
        }
        return try JSONDecoder().decode(SubsonicEnvelope<P>.self, from: data).payload
    }

    // MARK: - System

    /// Login / reachability check. Uses a short per-request timeout so a dead host
    /// fails quickly without changing the long-lived session timeouts used for
    /// streaming and large downloads.
    ///
    /// `base` probes another server URL without switching to it, so a probe
    /// never leaves requests pointed at a host that hasn't answered yet.
    func ping(timeout: TimeInterval = 15, at base: URL? = nil) async throws {
        _ = try await request(PingPayload.self, endpoint: "ping.view", timeout: timeout, base: base)
    }

    /// Kick off a Navidrome / Subsonic library rescan.
    func startScan(full: Bool = true) async throws {
        _ = try await request(EmptyPayload.self, endpoint: "startScan", parameters: [
            URLQueryItem(name: "fullScan", value: full ? "true" : "false"),
        ])
    }

    /// Poll scan progress. `scanning` is true while the server is still working.
    func scanStatus() async throws -> ScanStatus {
        try await request(ScanStatusPayload.self, endpoint: "getScanStatus").scanStatus
    }

    // MARK: - Library browsing

    func artists() async throws -> [ArtistIndex] {
        let index = try await request(ArtistsPayload.self, endpoint: "getArtists",
                                      parameters: musicScopeItems()).artists.index ?? []
        return index.compactMap { group in
            var group = group
            group.artist = listen.music(group.artists)
            return group.artists.isEmpty ? nil : group
        }
    }

    func artist(id: String, timeout: TimeInterval? = nil) async throws -> ArtistWithAlbums {
        var artist = try await request(ArtistPayload.self, endpoint: "getArtist",
                                       parameters: [URLQueryItem(name: "id", value: id)],
                                       timeout: timeout).artist
        if artist.album != nil {
            artist.album = listen.music(artist.albums)
        }
        return artist
    }

    /// Biography + similar artists (Navidrome agents / Last.fm). Soft-fails to empty.
    func artistInfo2(id: String, count: Int = 12, timeout: TimeInterval? = nil) async throws -> ArtistInfo2 {
        try await request(ArtistInfo2Payload.self, endpoint: "getArtistInfo2", parameters: [
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "count", value: String(count)),
            URLQueryItem(name: "includeNotPresent", value: "false"),
        ], timeout: timeout).artistInfo2.asInfo
    }

    func album(id: String, timeout: TimeInterval? = nil) async throws -> AlbumWithSongs {
        try await request(AlbumPayload.self, endpoint: "getAlbum",
                          parameters: [URLQueryItem(name: "id", value: id)],
                          timeout: timeout).album
    }

    func song(id: String) async throws -> Song {
        try await request(SongPayload.self, endpoint: "getSong",
                          parameters: [URLQueryItem(name: "id", value: id)]).song
    }

    /// Music albums unless `musicFolderID` names a library, or `includeListen`
    /// (meditation / audiobook discovery by genre) asks for everything.
    /// `unfilteredPage` keeps the music scope but skips `NonMusicCatalog`, for
    /// callers that page by offset and must count what the server returned;
    /// they filter each page themselves.
    func albumList(type: AlbumListType, size: Int = 40, offset: Int = 0,
                   genre: String? = nil,
                   musicFolderID: String? = nil,
                   includeListen: Bool = false,
                   unfilteredPage: Bool = false,
                   timeout: TimeInterval? = nil) async throws -> [Album] {
        var params = [
            URLQueryItem(name: "type", value: type.rawValue),
            URLQueryItem(name: "size", value: String(size)),
            URLQueryItem(name: "offset", value: String(offset)),
        ]
        if let genre {
            params.append(URLQueryItem(name: "genre", value: genre))
        }
        if let musicFolderID {
            params.append(URLQueryItem(name: "musicFolderId", value: musicFolderID))
        } else if !includeListen {
            params += musicScopeItems()
        }
        let albums = try await request(AlbumList2Payload.self, endpoint: "getAlbumList2",
                                       parameters: params, timeout: timeout).albumList2.album ?? []
        return musicFolderID == nil && !includeListen && !unfilteredPage ? listen.music(albums) : albums
    }

    func genres() async throws -> [Genre] {
        try await request(GenresPayload.self, endpoint: "getGenres").genres.genre ?? []
    }

    func songsByGenre(_ genre: String, count: Int = 100, offset: Int = 0) async throws -> [Song] {
        let songs = try await request(SongsByGenrePayload.self, endpoint: "getSongsByGenre", parameters: [
            URLQueryItem(name: "genre", value: genre),
            URLQueryItem(name: "count", value: String(count)),
            URLQueryItem(name: "offset", value: String(offset)),
        ] + musicScopeItems()).songsByGenre.songs
        return listen.music(songs)
    }

    func randomSongs(size: Int = 50, genre: String? = nil) async throws -> [Song] {
        var params = [URLQueryItem(name: "size", value: String(size))]
        if let genre {
            params.append(URLQueryItem(name: "genre", value: genre))
        }
        params += musicScopeItems()
        return listen.music(try await request(RandomSongsPayload.self, endpoint: "getRandomSongs",
                                              parameters: params).randomSongs.songs)
    }

    /// Songs similar to the given artist (id3), used for autoplay.
    func similarSongs(artistId: String, count: Int = 30, timeout: TimeInterval? = nil) async throws -> [Song] {
        listen.music(try await request(SimilarSongs2Payload.self, endpoint: "getSimilarSongs2", parameters: [
            URLQueryItem(name: "id", value: artistId),
            URLQueryItem(name: "count", value: String(count)),
        ] + musicScopeItems(), timeout: timeout).similarSongs2.songs)
    }

    func topSongs(artistName: String, count: Int = 20, timeout: TimeInterval? = nil) async throws -> [Song] {
        listen.music(try await request(TopSongsPayload.self, endpoint: "getTopSongs", parameters: [
            URLQueryItem(name: "artist", value: artistName),
            URLQueryItem(name: "count", value: String(count)),
        ] + musicScopeItems(), timeout: timeout).topSongs.songs)
    }

    // MARK: - Search

    /// `unfilteredPage`: see `albumList` (offset paging counts raw results).
    func search(_ query: String, artistCount: Int = 8, albumCount: Int = 12,
                songCount: Int = 30, songOffset: Int = 0,
                unfilteredPage: Bool = false,
                timeout: TimeInterval? = nil) async throws -> SearchResult3 {
        var params = [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "artistCount", value: String(artistCount)),
            URLQueryItem(name: "albumCount", value: String(albumCount)),
            URLQueryItem(name: "songCount", value: String(songCount)),
        ]
        if songOffset > 0 {
            params.append(URLQueryItem(name: "songOffset", value: String(songOffset)))
        }
        params += musicScopeItems()
        var result = try await request(Search3Payload.self, endpoint: "search3",
                                       parameters: params, timeout: timeout).searchResult3
        if unfilteredPage { return result }
        if result.song != nil { result.song = listen.music(result.songs) }
        if result.album != nil { result.album = listen.music(result.albums) }
        if result.artist != nil { result.artist = listen.music(result.artists) }
        return result
    }

    // MARK: - Playlists

    func playlists(timeout: TimeInterval? = nil) async throws -> [Playlist] {
        try await request(PlaylistsPayload.self, endpoint: "getPlaylists",
                          timeout: timeout).playlists.playlist ?? []
    }

    func playlist(id: String) async throws -> PlaylistWithSongs {
        try await request(PlaylistPayload.self, endpoint: "getPlaylist",
                          parameters: [URLQueryItem(name: "id", value: id)]).playlist
    }

    @discardableResult
    func createPlaylist(name: String, songIds: [String] = []) async throws -> PlaylistWithSongs {
        var params = [URLQueryItem(name: "name", value: name)]
        params += songIds.map { URLQueryItem(name: "songId", value: $0) }
        return try await request(PlaylistPayload.self, endpoint: "createPlaylist",
                                 parameters: params).playlist
    }

    /// Incremental playlist edit. `removeIndices` are positions in the
    /// playlist's current song list (Subsonic removes by index, not id).
    func updatePlaylist(id: String, name: String? = nil, comment: String? = nil,
                        isPublic: Bool? = nil, addSongIds: [String] = [],
                        removeIndices: [Int] = []) async throws {
        var params = [URLQueryItem(name: "playlistId", value: id)]
        if let name { params.append(URLQueryItem(name: "name", value: name)) }
        if let comment { params.append(URLQueryItem(name: "comment", value: comment)) }
        if let isPublic { params.append(URLQueryItem(name: "public", value: isPublic ? "true" : "false")) }
        params += addSongIds.map { URLQueryItem(name: "songIdToAdd", value: $0) }
        params += removeIndices.map { URLQueryItem(name: "songIndexToRemove", value: String($0)) }
        _ = try await request(EmptyPayload.self, endpoint: "updatePlaylist", parameters: params)
    }

    /// Replaces the full track list (used for reordering).
    func replacePlaylist(id: String, name: String, songIds: [String]) async throws {
        var params = [
            URLQueryItem(name: "playlistId", value: id),
            URLQueryItem(name: "name", value: name),
        ]
        params += songIds.map { URLQueryItem(name: "songId", value: $0) }
        _ = try await request(EmptyPayload.self, endpoint: "createPlaylist", parameters: params)
    }

    func deletePlaylist(id: String) async throws {
        _ = try await request(EmptyPayload.self, endpoint: "deletePlaylist",
                              parameters: [URLQueryItem(name: "id", value: id)])
    }

    // MARK: - Ratings, stars & scrobbling

    func starred() async throws -> Starred2Payload.Starred2 {
        var starred = try await request(Starred2Payload.self, endpoint: "getStarred2",
                                        parameters: musicScopeItems()).starred2
        if starred.song != nil { starred.song = listen.music(starred.songs) }
        if starred.album != nil { starred.album = listen.music(starred.albums) }
        if starred.artist != nil { starred.artist = listen.music(starred.artists) }
        return starred
    }

    /// rating: 1...5, or 0 to clear.
    func setRating(id: String, rating: Int) async throws {
        _ = try await request(EmptyPayload.self, endpoint: "setRating", parameters: [
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "rating", value: String(rating)),
        ])
    }

    func star(id: String) async throws {
        _ = try await request(EmptyPayload.self, endpoint: "star",
                              parameters: [URLQueryItem(name: "id", value: id)])
    }

    func unstar(id: String) async throws {
        _ = try await request(EmptyPayload.self, endpoint: "unstar",
                              parameters: [URLQueryItem(name: "id", value: id)])
    }

    func scrobble(id: String, submission: Bool) async throws {
        _ = try await request(EmptyPayload.self, endpoint: "scrobble", parameters: [
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "submission", value: submission ? "true" : "false"),
        ])
    }

    // MARK: - Lyrics

    func lyrics(songId: String) async throws -> [StructuredLyrics] {
        try await request(LyricsBySongPayload.self, endpoint: "getLyricsBySongId",
                          parameters: [URLQueryItem(name: "id", value: songId)])
            .lyricsList.structuredLyrics ?? []
    }

    // MARK: - Media URLs

    /// Streaming URL. Default `format=raw` is the original (lossless) file.
    /// `mp3` / `aac` request a server-side transcode at `maxBitRate` kbps.
    func streamURL(songId: String, compatibleWithAirPlay: Bool = false) -> URL? {
        if compatibleWithAirPlay {
            return streamURL(songId: songId, format: "mp3", maxBitRate: 320,
                             estimateContentLength: true)
        }
        // Content-Length keeps AVPlayer on the VOD path. Without it, raw
        // lossless is treated like live HTTP and underruns sound like static.
        return streamURL(songId: songId, format: "raw", maxBitRate: nil,
                         estimateContentLength: true)
    }

    func streamURL(songId: String, format: String, maxBitRate: Int?,
                   estimateContentLength: Bool = false) -> URL? {
        var parameters = [
            URLQueryItem(name: "id", value: songId),
            URLQueryItem(name: "format", value: format),
        ]
        if let maxBitRate {
            parameters.append(URLQueryItem(name: "maxBitRate", value: String(maxBitRate)))
        }
        if estimateContentLength {
            parameters.append(URLQueryItem(name: "estimateContentLength", value: "true"))
        }
        return endpointURL("stream", parameters: parameters, stableMediaAuth: true)
    }

    /// Original-file download URL (no transcoding ever happens on this one).
    func downloadURL(songId: String) -> URL? {
        endpointURL("download", parameters: [
            URLQueryItem(name: "id", value: songId),
        ], stableMediaAuth: true)
    }

    /// Cover art URL. On Funnel/remote hosts, `size` is clamped (with a quality
    /// floor) unless `preferFullSize` is set (e.g. offline download cache).
    func coverArtURL(id: String?, size: Int = 800, preferFullSize: Bool = false) -> URL? {
        #if DEBUG && os(iOS)
        if let url = ReadAlongUITestFixture.coverURL(id: id) { return url }
        #endif
        guard let id else { return nil }
        let resolved = preferFullSize
            ? max(size, PlaybackPreferences.minimumCoverSize)
            : PlaybackPreferences.clampedCoverSize(size, serverHost: account.serverURL.host)
        return endpointURL("getCoverArt", parameters: [
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "size", value: String(resolved)),
        ], stableMediaAuth: true)
    }

    // MARK: - Navidrome native (playlist cover + song catalog)

    /// Page through the native song index sorted by title — much faster and more
    /// coherent than reconstructing the catalog album-by-album.
    /// `unfiltered`: see `albumList`'s `unfilteredPage`.
    func nativeSongs(start: Int, end: Int, unfiltered: Bool = false) async throws -> [Song] {
        let token = try await nativeAuthToken()
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw SubsonicError.invalidURL
        }
        var path = components.path
        if path.hasSuffix("/") { path.removeLast() }
        components.path = path + "/api/song"
        components.queryItems = [
            URLQueryItem(name: "_start", value: String(max(0, start))),
            URLQueryItem(name: "_end", value: String(max(start, end))),
            URLQueryItem(name: "_sort", value: "title"),
            URLQueryItem(name: "_order", value: "ASC"),
        ]
        let scope = musicScopeFolderIDs
        if scope.count == 1 {
            // Navidrome 0.58+ native filter — keeps audiobook / meditation
            // files out of the offline song mirror. (Several music libraries:
            // fetch all and let NonMusicCatalog drop the Listen albums.)
            components.queryItems?.append(URLQueryItem(name: "library_id", value: scope[0]))
        }
        guard let url = components.url else { throw SubsonicError.invalidURL }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "x-nd-authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        applyCustomHeaders(to: &request)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw SubsonicError.http(status: status)
        }
        let files = try JSONDecoder().decode([NativeMediaFile].self, from: data)
        let songs = files.map { $0.asSong() }
        return unfiltered ? songs : listen.music(songs)
    }

    /// Upload a custom playlist cover via Navidrome's native API
    /// (`POST /api/playlist/{id}/image`). Requires JWT from `/auth/login`.
    func uploadPlaylistCover(id: String, imageData: Data, filename: String) async throws {
        let token = try await nativeAuthToken()
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw SubsonicError.invalidURL
        }
        var path = components.path
        if path.hasSuffix("/") { path.removeLast() }
        components.path = path + "/api/playlist/\(id)/image"
        guard let url = components.url else { throw SubsonicError.invalidURL }

        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "x-nd-authorization")
        applyCustomHeaders(to: &request)

        var body = Data()
        let name = filename.isEmpty ? "cover.jpg" : filename
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"image\"; filename=\"\(name)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: application/octet-stream\r\n\r\n".data(using: .utf8)!)
        body.append(imageData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        request.httpBody = body

        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw SubsonicError.http(status: status)
        }
    }

    /// Remove a custom playlist cover (`DELETE /api/playlist/{id}/image`).
    func deletePlaylistCover(id: String) async throws {
        let token = try await nativeAuthToken()
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw SubsonicError.invalidURL
        }
        var path = components.path
        if path.hasSuffix("/") { path.removeLast() }
        components.path = path + "/api/playlist/\(id)/image"
        guard let url = components.url else { throw SubsonicError.invalidURL }

        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "x-nd-authorization")
        applyCustomHeaders(to: &request)

        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw SubsonicError.http(status: status)
        }
    }

    private func nativeAuthToken() async throws -> String {
        nativeTokenLock.lock()
        if let cachedNativeToken,
           let cachedNativeTokenAt,
           Date().timeIntervalSince(cachedNativeTokenAt) < 45 * 60 {
            nativeTokenLock.unlock()
            return cachedNativeToken
        }
        nativeTokenLock.unlock()

        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw SubsonicError.invalidURL
        }
        var path = components.path
        if path.hasSuffix("/") { path.removeLast() }
        components.path = path + "/auth/login"
        guard let url = components.url else { throw SubsonicError.invalidURL }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyCustomHeaders(to: &request)
        let payload = ["username": account.username, "password": password]
        request.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw SubsonicError.http(status: status)
        }
        struct LoginResponse: Decodable { var token: String? }
        let decoded = try JSONDecoder().decode(LoginResponse.self, from: data)
        guard let token = decoded.token, !token.isEmpty else {
            throw SubsonicError.http(status: 401)
        }
        nativeTokenLock.lock()
        cachedNativeToken = token
        cachedNativeTokenAt = Date()
        nativeTokenLock.unlock()
        return token
    }
}

/// Navidrome `/api/song` row — mapped into our Subsonic `Song` model.
private struct NativeMediaFile: Decodable {
    let id: String
    var title: String?
    var album: String?
    var albumId: String?
    var artist: String?
    var artistId: String?
    var trackNumber: Int?
    var discNumber: Int?
    var year: Int?
    var genre: String?
    var hasCoverArt: Bool?
    var size: Int64?
    var suffix: String?
    var duration: Double?
    var bitRate: Int?
    var sampleRate: Int?
    var bitDepth: Int?
    var path: String?
    var playCount: Int?
    var rating: Int?
    var starred: Bool?
    var createdAt: String?

    func asSong() -> Song {
        let cover: String?
        if hasCoverArt == true {
            cover = id
        } else {
            cover = albumId
        }
        return Song(
            id: id,
            title: title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Unknown Title",
            album: album,
            albumId: albumId,
            artist: artist,
            artistId: artistId,
            artists: nil,
            track: trackNumber,
            discNumber: discNumber,
            year: year,
            genre: genre,
            coverArt: cover,
            size: size,
            suffix: suffix,
            duration: duration.map { Int($0.rounded()) },
            bitRate: bitRate,
            samplingRate: sampleRate,
            bitDepth: bitDepth,
            contentType: nil,
            path: path,
            playCount: playCount,
            userRating: (rating ?? 0) > 0 ? rating : nil,
            starred: starred == true ? "true" : nil,
            created: createdAt
        )
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
