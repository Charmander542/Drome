import Foundation

/// Playlist cover policy.
///
/// Prefer Navidrome’s `getCoverArt` for the playlist itself — that serves both
/// custom uploads and the server mosaic. Local collage ids are only a fallback
/// when the playlist has no cover id yet (rare).
enum PlaylistCoverStore {
    private static func customKey(userKey: String) -> String {
        "drome.playlistCustomCover.\(userKey)"
    }

    private static func collageKey(userKey: String, playlistID: String) -> String {
        "drome.playlistCollage.\(userKey).\(playlistID)"
    }

    /// Cover art id for `getCoverArt`.
    ///
    /// Always the playlist id so Library, Home, Recent, and Detail share one
    /// image identity. Navidrome serves custom uploads and mosaics from this
    /// id; using `coverArt` when it pointed at a track/album made the open
    /// view disagree with the list.
    static func serverCoverID(coverArt: String?, playlistID: String) -> String {
        _ = coverArt
        return playlistID
    }

    static func hasCustom(_ playlistID: String, userKey: String) -> Bool {
        customIDs(userKey: userKey).contains(playlistID)
    }

    static func markCustom(_ playlistID: String, userKey: String) {
        var ids = customIDs(userKey: userKey)
        ids.insert(playlistID)
        UserDefaults.standard.set(Array(ids).sorted(), forKey: customKey(userKey: userKey))
    }

    static func clearCustom(_ playlistID: String, userKey: String) {
        var ids = customIDs(userKey: userKey)
        ids.remove(playlistID)
        UserDefaults.standard.set(Array(ids).sorted(), forKey: customKey(userKey: userKey))
    }

    /// First unique album/cover ids in playlist track order — same every time.
    static func coverIDs(from songs: [Song], limit: Int = 4) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for song in songs {
            let id = song.coverArt ?? song.albumId
            guard let id, !id.isEmpty, seen.insert(id).inserted else { continue }
            out.append(id)
            if out.count >= limit { break }
        }
        return out
    }

    static func rememberedCoverIDs(playlistID: String, userKey: String) -> [String] {
        UserDefaults.standard.stringArray(
            forKey: collageKey(userKey: userKey, playlistID: playlistID)) ?? []
    }

    /// Persist collage ids as a soft fallback for list rows.
    static func rememberCoverIDs(_ coverIDs: [String], playlistID: String, userKey: String) {
        guard !coverIDs.isEmpty else { return }
        UserDefaults.standard.set(
            coverIDs, forKey: collageKey(userKey: userKey, playlistID: playlistID))
    }

    private static func customIDs(userKey: String) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: customKey(userKey: userKey)) ?? [])
    }
}

/// Back-compat alias used by earlier call sites.
typealias PlaylistCustomCoverStore = PlaylistCoverStore

/// Per-user playlist order + hidden set in the Library tab.
///
/// Hidden is local to this account — it never deletes a Navidrome playlist, so
/// shared / public lists stay intact for everyone else on the server.
enum PlaylistOrderStore {
    private static func orderKey(userKey: String) -> String {
        "drome.playlistOrder.\(userKey)"
    }

    private static func legacyOrderKey(serverKey: String) -> String {
        "drome.playlistOrder.\(serverKey)"
    }

    private static func hiddenKey(userKey: String) -> String {
        "drome.playlistHidden.\(userKey)"
    }

    private static func hiddenNamesKey(userKey: String) -> String {
        "drome.playlistHiddenNames.\(userKey)"
    }

    // MARK: - Order

    static func ordered(_ playlists: [Playlist], userKey: String, serverKey: String) -> [Playlist] {
        let saved = UserDefaults.standard.stringArray(forKey: orderKey(userKey: userKey))
            ?? UserDefaults.standard.stringArray(forKey: legacyOrderKey(serverKey: serverKey))
        guard let saved, !saved.isEmpty else { return playlists }
        let byID = Dictionary(uniqueKeysWithValues: playlists.map { ($0.id, $0) })
        var result: [Playlist] = []
        var seen = Set<String>()
        for id in saved where seen.insert(id).inserted {
            if let playlist = byID[id] { result.append(playlist) }
        }
        for playlist in playlists where !seen.contains(playlist.id) {
            result.append(playlist)
        }
        return result
    }

    static func save(_ playlistIDs: [String], userKey: String) {
        UserDefaults.standard.set(playlistIDs, forKey: orderKey(userKey: userKey))
    }

    // MARK: - Hidden

    static func hiddenIDs(userKey: String) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: hiddenKey(userKey: userKey)) ?? [])
    }

    static func isHidden(_ playlistID: String, userKey: String) -> Bool {
        hiddenIDs(userKey: userKey).contains(playlistID)
    }

    static func hide(_ playlistID: String, userKey: String) {
        var ids = hiddenIDs(userKey: userKey)
        guard ids.insert(playlistID).inserted else { return }
        UserDefaults.standard.set(Array(ids).sorted(), forKey: hiddenKey(userKey: userKey))
    }

    static func unhide(_ playlistID: String, userKey: String) {
        var ids = hiddenIDs(userKey: userKey)
        guard ids.remove(playlistID) != nil else { return }
        UserDefaults.standard.set(Array(ids).sorted(), forKey: hiddenKey(userKey: userKey))
    }

    // MARK: - Hidden names
    //
    // Navidrome can recreate a deleted playlist from Playlists/*.m3u(8) with a
    // new id. Remembering the name keeps it out of Home / Library for this
    // account even after that resurrection.

    static func hiddenNames(userKey: String) -> Set<String> {
        Set((UserDefaults.standard.stringArray(forKey: hiddenNamesKey(userKey: userKey)) ?? [])
            .map { normalizeName($0) }
            .filter { !$0.isEmpty })
    }

    static func isHiddenName(_ name: String, userKey: String) -> Bool {
        let key = normalizeName(name)
        guard !key.isEmpty else { return false }
        return hiddenNames(userKey: userKey).contains(key)
    }

    static func hideName(_ name: String, userKey: String) {
        let key = normalizeName(name)
        guard !key.isEmpty else { return }
        var names = hiddenNames(userKey: userKey)
        guard names.insert(key).inserted else { return }
        UserDefaults.standard.set(Array(names).sorted(), forKey: hiddenNamesKey(userKey: userKey))
    }

    static func unhideName(_ name: String, userKey: String) {
        let key = normalizeName(name)
        guard !key.isEmpty else { return }
        var names = hiddenNames(userKey: userKey)
        guard names.remove(key) != nil else { return }
        UserDefaults.standard.set(Array(names).sorted(), forKey: hiddenNamesKey(userKey: userKey))
    }

    static func isHidden(_ playlist: Playlist, userKey: String) -> Bool {
        isHidden(playlist.id, userKey: userKey) || isHiddenName(playlist.name, userKey: userKey)
    }

    private static func normalizeName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    // MARK: - Bulk Out of Rotation (playlist-level)

    /// Playlists the user has run “Mark All Out of Rotation” on. A song that
    /// lives in several playlists is only added to the OOR system playlist once
    /// every non-hidden playlist it belongs to is in this set.
    private static func bulkOORIDsKey(userKey: String) -> String {
        "drome.playlistBulkOOR.\(userKey)"
    }

    static func bulkOORMarkedIDs(userKey: String) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: bulkOORIDsKey(userKey: userKey)) ?? [])
    }

    static func markBulkOOR(_ playlistID: String, userKey: String) {
        var ids = bulkOORMarkedIDs(userKey: userKey)
        guard ids.insert(playlistID).inserted else { return }
        UserDefaults.standard.set(Array(ids).sorted(), forKey: bulkOORIDsKey(userKey: userKey))
    }

    static func clearBulkOOR(_ playlistID: String, userKey: String) {
        UserDefaults.standard.removeObject(forKey: bulkOORSongsKey(playlistID, userKey: userKey))
        var ids = bulkOORMarkedIDs(userKey: userKey)
        guard ids.remove(playlistID) != nil else { return }
        UserDefaults.standard.set(Array(ids).sorted(), forKey: bulkOORIDsKey(userKey: userKey))
    }

    /// The playlist was marked out of rotation as a whole, even when shared
    /// songs kept some of its tracks in rotation.
    static func isBulkOOR(_ playlistID: String, userKey: String) -> Bool {
        bulkOORMarkedIDs(userKey: userKey).contains(playlistID)
    }

    private static func bulkOORSongsKey(_ playlistID: String, userKey: String) -> String {
        "drome.playlistBulkOORSongs.\(userKey).\(playlistID)"
    }

    /// Songs this playlist's bulk mark actually moved out of rotation; nil
    /// for marks made before these were recorded.
    static func bulkOORSongIDs(_ playlistID: String, userKey: String) -> Set<String>? {
        UserDefaults.standard.stringArray(forKey: bulkOORSongsKey(playlistID, userKey: userKey)).map(Set.init)
    }

    static func addBulkOORSongIDs(_ songIDs: Set<String>, playlistID: String, userKey: String) {
        let merged = (bulkOORSongIDs(playlistID, userKey: userKey) ?? []).union(songIDs)
        UserDefaults.standard.set(Array(merged).sorted(), forKey: bulkOORSongsKey(playlistID, userKey: userKey))
    }

    /// Every song some bulk mark moved out of rotation.
    static func allBulkOORSongIDs(userKey: String) -> Set<String> {
        bulkOORMarkedIDs(userKey: userKey).reduce(into: Set<String>()) { result, playlistID in
            result.formUnion(bulkOORSongIDs(playlistID, userKey: userKey) ?? [])
        }
    }

    /// Songs back in rotation: drop them from every playlist's record.
    static func forgetBulkOORSongIDs(_ songIDs: Set<String>, userKey: String) {
        guard !songIDs.isEmpty else { return }
        for playlistID in bulkOORMarkedIDs(userKey: userKey) {
            guard let recorded = bulkOORSongIDs(playlistID, userKey: userKey) else { continue }
            let kept = recorded.subtracting(songIDs)
            guard kept.count != recorded.count else { continue }
            UserDefaults.standard.set(Array(kept).sorted(), forKey: bulkOORSongsKey(playlistID, userKey: userKey))
        }
    }

    // MARK: - Album Out of Rotation

    private static func albumOORSongsKey(_ albumID: String, userKey: String) -> String {
        "drome.albumOORSongs.\(userKey).\(albumID)"
    }

    /// Songs "Mark Album Out of Rotation" moved out (not ones already out),
    /// so putting the album back returns exactly these.
    static func albumOORSongIDs(_ albumID: String, userKey: String) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: albumOORSongsKey(albumID, userKey: userKey)) ?? [])
    }

    static func setAlbumOORSongIDs(_ songIDs: Set<String>, albumID: String, userKey: String) {
        let key = albumOORSongsKey(albumID, userKey: userKey)
        if songIDs.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(Array(songIDs).sorted(), forKey: key)
        }
    }

    /// Visible playlists in the user's preferred order.
    static func visibleOrdered(
        _ playlists: [Playlist],
        userKey: String,
        serverKey: String
    ) -> [Playlist] {
        let visible = playlists.filter { !isHidden($0, userKey: userKey) }
        return ordered(visible, userKey: userKey, serverKey: serverKey)
    }

    /// True when removing this playlist from *your* library must not hit the
    /// server — public lists and lists owned by someone else stay for the house.
    static func shouldHideInsteadOfDelete(_ playlist: Playlist, username: String) -> Bool {
        if playlist.isPublic == true { return true }
        guard let owner = playlist.owner?.trimmingCharacters(in: .whitespacesAndNewlines),
              !owner.isEmpty else { return false }
        return owner.caseInsensitiveCompare(username) != .orderedSame
    }
}
