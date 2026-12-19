import Foundation

/// Moves on-device library state onto the active host alias after a same-user
/// re-login (LAN ↔ Tailscale ↔ Cloudflare). Files stay on disk; only keys move.
enum LibraryIdentityMigration {
    /// UserDefaults keys scoped by `userKey` that must follow host aliases.
    private static let userDefaultsPrefixes = [
        "drome.playlistOrder.",
        "drome.playlistHidden.",
        "drome.playlistBulkOOR.",
        "drome.playlistCustomCover.",
        "drome.albumOORSongs.",
    ]

    @MainActor
    static func adoptAliases(for account: Account, database: AppDatabase) {
        let targetServer = account.serverKey
        let targetUser = account.userKey
        let username = account.username

        let serverAliases = discoverServerKeys(database: database, excluding: targetServer)
        if let best = LibraryIdentity.preferredAlias(
            current: targetServer,
            candidates: serverAliases.map { ($0.key, $0.downloadCount) })
        {
            DromeDiagnostics.logNetwork(
                "identity migrate serverKey \(best) → \(targetServer)")
            try? database.rekeyServerScopedData(from: best, to: targetServer)
            adoptDownloadDirectory(from: best, to: targetServer)
        }

        // Also scrape leftover download folders not yet in SQLite.
        let targetFolder = sanitized(targetServer)
        for folder in downloadFolderNames() where folder != targetFolder {
            // Folder names are sanitized serverKeys (IPs / MagicDNS hosts).
            let records = (try? database.downloadCount(serverKey: folder)) ?? 0
            let files = fileCount(in: DownloadManager.directory(for: folder))
            guard records > 0 || files > 0 else { continue }
            let targetCount = (try? database.downloadCount(serverKey: targetServer)) ?? 0
            let targetFiles = fileCount(in: DownloadManager.directory(for: targetServer))
            guard targetCount == 0 && targetFiles == 0 else { continue }
            DromeDiagnostics.logNetwork(
                "identity migrate download folder \(folder) → \(targetServer)")
            try? database.rekeyServerScopedData(from: folder, to: targetServer)
            adoptDownloadDirectory(from: folder, to: targetServer)
        }

        let userAliases = discoverUserKeys(
            database: database, username: username, excluding: targetUser)
        for alias in userAliases {
            DromeDiagnostics.logNetwork(
                "identity migrate userKey \(alias) → \(targetUser)")
            try? database.rekeyUserScopedData(from: alias, to: targetUser)
            migrateUserDefaults(from: alias, to: targetUser)
        }

        // UserDefaults-only aliases (hidden playlists) with no DB rows yet.
        for alias in userDefaultsUserKeys(matchingUsername: username)
            where alias != targetUser
        {
            migrateUserDefaults(from: alias, to: targetUser)
        }
    }

    // MARK: - Discovery

    private static func discoverServerKeys(
        database: AppDatabase,
        excluding current: String
    ) -> [(key: String, downloadCount: Int)] {
        let keys = (try? database.distinctDownloadServerKeys()) ?? []
        return keys.compactMap { key in
            guard key != current else { return nil }
            let count = (try? database.downloadCount(serverKey: key)) ?? 0
            let files = fileCount(in: DownloadManager.directory(for: key))
            return (key, max(count, files))
        }
    }

    private static func discoverUserKeys(
        database: AppDatabase,
        username: String,
        excluding current: String
    ) -> [String] {
        var found = Set<String>()
        for key in (try? database.distinctPlayHistoryUserKeys()) ?? [] {
            guard key != current,
                  let name = LibraryIdentity.username(fromUserKey: key),
                  LibraryIdentity.usernamesMatch(name, username) else { continue }
            found.insert(key)
        }
        for key in (try? database.distinctSongRatingUserKeys()) ?? [] {
            guard key != current,
                  let name = LibraryIdentity.username(fromUserKey: key),
                  LibraryIdentity.usernamesMatch(name, username) else { continue }
            found.insert(key)
        }
        return Array(found)
    }

    private static func userDefaultsUserKeys(matchingUsername username: String) -> [String] {
        var keys = Set<String>()
        let defaults = UserDefaults.standard.dictionaryRepresentation()
        for prefix in userDefaultsPrefixes {
            for key in defaults.keys where key.hasPrefix(prefix) {
                let userKey = String(key.dropFirst(prefix.count))
                // collage keys are `userKey.playlistID` — skip those with extra dots after host/user
                guard let name = LibraryIdentity.username(fromUserKey: userKey),
                      LibraryIdentity.usernamesMatch(name, username) else { continue }
                // Only accept `host/user` (one slash).
                if userKey.filter({ $0 == "/" }).count == 1 {
                    keys.insert(userKey)
                }
            }
        }
        return Array(keys)
    }

    // MARK: - UserDefaults

    private static func migrateUserDefaults(from oldUserKey: String, to newUserKey: String) {
        guard oldUserKey != newUserKey else { return }
        let defaults = UserDefaults.standard
        for prefix in userDefaultsPrefixes {
            let oldKey = prefix + oldUserKey
            let newKey = prefix + newUserKey
            guard let value = defaults.object(forKey: oldKey) else { continue }
            if defaults.object(forKey: newKey) == nil {
                defaults.set(value, forKey: newKey)
            } else if let oldArr = value as? [String],
                      var newArr = defaults.stringArray(forKey: newKey) {
                // Merge hidden / order / OOR id lists.
                let merged = Array(Set(newArr + oldArr)).sorted()
                defaults.set(merged, forKey: newKey)
                _ = merged
                newArr = merged
            }
            defaults.removeObject(forKey: oldKey)
        }
        // Collage cover memories: `drome.playlistCollage.<userKey>.<playlistID>`
        let collagePrefix = "drome.playlistCollage.\(oldUserKey)."
        let collageKeys = defaults.dictionaryRepresentation().keys.filter {
            $0.hasPrefix(collagePrefix)
        }
        for oldKey in collageKeys {
            let suffix = String(oldKey.dropFirst(collagePrefix.count))
            let newKey = "drome.playlistCollage.\(newUserKey).\(suffix)"
            if defaults.object(forKey: newKey) == nil,
               let value = defaults.object(forKey: oldKey) {
                defaults.set(value, forKey: newKey)
            }
            defaults.removeObject(forKey: oldKey)
        }
    }

    // MARK: - Download folders

    private static func adoptDownloadDirectory(from oldKey: String, to newKey: String) {
        guard oldKey != newKey else { return }
        let fm = FileManager.default
        let source = DownloadManager.directory(for: oldKey)
        let dest = DownloadManager.directory(for: newKey)
        guard fm.fileExists(atPath: source.path) else { return }

        let sourceFiles = fileCount(in: source)
        guard sourceFiles > 0 else { return }

        let destFiles = fileCount(in: dest)
        if destFiles == 0 {
            // Replace empty destination with the populated alias folder.
            try? fm.removeItem(at: dest)
            do {
                try fm.moveItem(at: source, to: dest)
                DromeDiagnostics.logNetwork(
                    "identity moved downloads \(oldKey) → \(newKey) (\(sourceFiles) files)")
            } catch {
                // Fallback: copy then remove.
                try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
                copyContents(of: source, to: dest)
                try? fm.removeItem(at: source)
            }
            return
        }

        // Both have files — copy missing into dest, leave source (safe).
        copyContents(of: source, to: dest)
    }

    private static func copyContents(of source: URL, to dest: URL) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: source,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]) else { return }
        for case let fileURL as URL in enumerator {
            let rel = fileURL.path.replacingOccurrences(of: source.path + "/", with: "")
            guard !rel.isEmpty, rel != source.path else { continue }
            let target = dest.appendingPathComponent(rel)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: fileURL.path, isDirectory: &isDir), isDir.boolValue {
                try? fm.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            if !fm.fileExists(atPath: target.path) {
                try? fm.createDirectory(
                    at: target.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try? fm.copyItem(at: fileURL, to: target)
            }
        }
    }

    private static func downloadsRoot() -> URL {
        #if os(tvOS)
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        #else
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #endif
        return root.appendingPathComponent("Drome/Downloads", isDirectory: true)
    }

    private static func downloadFolderNames() -> [String] {
        let root = downloadsRoot()
        return ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { !$0.hasPrefix(".") }
    }

    private static func sanitized(_ serverKey: String) -> String {
        serverKey.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
    }

    private static func fileCount(in directory: URL) -> Int {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]) else { return 0 }
        var count = 0
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            if values?.isRegularFile == true { count += 1 }
        }
        return count
    }
}
