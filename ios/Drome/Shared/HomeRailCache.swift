import Foundation

/// Disk-backed Home rails — Aura `HomeDataCache` shape (GPL-3.0, see NOTICE):
/// paint the last snapshot before any network, then refresh quietly.
/// Playlists reuse `LibraryListCatalog`.
enum HomeRailCache {
    /// Aura-style in-session skip: don't re-hit the library within this window
    /// unless the user pull-to-refreshes.
    static let refreshTTL: TimeInterval = 60
    private struct MixFile: Codable {
        var date: String?
        var mixes: [DailyMix]
        var savedAt: Date
    }

    private struct NewestFile: Codable {
        var albums: [Album]
        var savedAt: Date
    }

    private static let lock = NSLock()
    private static var mixesMem: [String: MixFile] = [:]
    private static var newestMem: [String: NewestFile] = [:]

    // MARK: - Daily mixes (keyed by userKey)

    static func mixes(userKey: String) -> (date: String?, mixes: [DailyMix], savedAt: Date)? {
        lock.lock()
        if let mem = mixesMem[userKey] {
            lock.unlock()
            return (mem.date, NonMusicCatalog.shared.music(mem.mixes), mem.savedAt)
        }
        lock.unlock()
        guard let file = read(MixFile.self, name: "mixes-\(safe(userKey)).json") else { return nil }
        lock.lock()
        mixesMem[userKey] = file
        lock.unlock()
        // Shelves saved before meditations were kept out of music.
        return (file.date, NonMusicCatalog.shared.music(file.mixes), file.savedAt)
    }

    static func storeMixes(_ mixes: [DailyMix], date: String?, userKey: String) {
        let file = MixFile(date: date, mixes: mixes, savedAt: Date())
        lock.lock()
        mixesMem[userKey] = file
        lock.unlock()
        write(file, name: "mixes-\(safe(userKey)).json")
    }

    // MARK: - Newest albums (keyed by serverKey)

    static func newest(serverKey: String) -> (albums: [Album], savedAt: Date)? {
        lock.lock()
        if let mem = newestMem[serverKey] {
            lock.unlock()
            return (NonMusicCatalog.shared.music(mem.albums), mem.savedAt)
        }
        lock.unlock()
        guard let file = read(NewestFile.self, name: "newest-\(safe(serverKey)).json") else {
            return nil
        }
        lock.lock()
        newestMem[serverKey] = file
        lock.unlock()
        return (NonMusicCatalog.shared.music(file.albums), file.savedAt)
    }

    static func storeNewest(_ albums: [Album], serverKey: String) {
        let file = NewestFile(albums: albums, savedAt: Date())
        lock.lock()
        newestMem[serverKey] = file
        lock.unlock()
        write(file, name: "newest-\(safe(serverKey)).json")
    }

    static func isFresh(_ savedAt: Date, now: Date = Date()) -> Bool {
        now.timeIntervalSince(savedAt) < refreshTTL
    }

    // MARK: - Disk

    private static func directory() -> URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = root.appendingPathComponent("Drome/HomeRails", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func safe(_ key: String) -> String {
        key.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
    }

    private static func read<T: Decodable>(_ type: T.Type, name: String) -> T? {
        let url = directory().appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func write<T: Encodable>(_ value: T, name: String) {
        let url = directory().appendingPathComponent(name)
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: url, options: [.atomic])
    }
}
