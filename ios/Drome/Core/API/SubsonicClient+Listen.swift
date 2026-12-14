import Foundation

/// Audiobook + internet radio endpoints (all standard Subsonic, served by
/// Navidrome — no Drome server changes needed).
extension SubsonicClient {
    // MARK: Libraries

    /// True when the server didn't answer (offline, wrong address, timeout,
    /// HTTP error) — as opposed to answering with something we can't use.
    /// Listen discovery must not read that as "no meditation / book library".
    static func isUnreachable(_ error: Error) -> Bool {
        if error is URLError || error is CancellationError { return true }
        if case SubsonicError.http = error { return true }
        if case SubsonicError.notLoggedIn = error { return true }
        return (error as NSError).domain == NSURLErrorDomain
    }

    func musicFolders() async throws -> [MusicFolder] {
        try await request(MusicFoldersPayload.self, endpoint: "getMusicFolders")
            .musicFolders.musicFolder?.values ?? []
    }

    /// Albums inside one library, A→Z, paged by the caller.
    func albums(inFolder folderID: String, size: Int = 200, offset: Int = 0) async throws -> [Album] {
        try await albumList(
            type: .alphabeticalByName,
            size: size,
            offset: offset,
            musicFolderID: folderID)
    }

    // MARK: Bookmarks

    func bookmarks() async throws -> [ServerBookmark] {
        try await request(BookmarksPayload.self, endpoint: "getBookmarks")
            .bookmarks?.bookmark?.values ?? []
    }

    /// Saves (or replaces) this user's resume point for one file.
    func createBookmark(songID: String, positionMs: Int64, comment: String? = nil) async throws {
        var params = [
            URLQueryItem(name: "id", value: songID),
            URLQueryItem(name: "position", value: String(max(0, positionMs))),
        ]
        if let comment, !comment.isEmpty {
            params.append(URLQueryItem(name: "comment", value: comment))
        }
        _ = try await request(EmptyPayload.self, endpoint: "createBookmark", parameters: params)
    }

    func deleteBookmark(songID: String) async throws {
        _ = try await request(EmptyPayload.self, endpoint: "deleteBookmark", parameters: [
            URLQueryItem(name: "id", value: songID),
        ])
    }

    // MARK: Internet radio

    func internetRadioStations() async throws -> [InternetRadioStation] {
        try await request(InternetRadioStationsPayload.self, endpoint: "getInternetRadioStations")
            .internetRadioStations?.internetRadioStation?.values ?? []
    }

    /// Navidrome only lets admins add stations.
    func createInternetRadioStation(name: String, streamURL: String, homePageURL: String?) async throws {
        var params = [
            URLQueryItem(name: "name", value: name),
            URLQueryItem(name: "streamUrl", value: streamURL),
        ]
        if let homePageURL, !homePageURL.isEmpty {
            params.append(URLQueryItem(name: "homepageUrl", value: homePageURL))
        }
        _ = try await request(EmptyPayload.self, endpoint: "createInternetRadioStation", parameters: params)
    }

    func deleteInternetRadioStation(id: String) async throws {
        _ = try await request(EmptyPayload.self, endpoint: "deleteInternetRadioStation", parameters: [
            URLQueryItem(name: "id", value: id),
        ])
    }
}
