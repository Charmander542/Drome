import Foundation

// MARK: - Music folders (Navidrome libraries)

/// One Navidrome library. Navidrome 0.58+ can host several (e.g. "Music" and
/// "Audiobooks"); older servers always report exactly one.
struct MusicFolder: Decodable, Hashable, Identifiable {
    let id: String
    var name: String

    private enum CodingKeys: String, CodingKey { case id, name }

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let intID = SubsonicJSON.int(c, .id) {
            id = String(intID)
        } else {
            id = (try? c.decode(String.self, forKey: .id)) ?? ""
        }
        name = (try? c.decode(String.self, forKey: .name)) ?? "Library"
    }

    /// True for a library that holds spoken-word books rather than music.
    var looksLikeAudiobooks: Bool {
        let lower = name.lowercased()
        return lower.contains("audiobook")
            || lower.contains("audio book")
            || lower == "books"
            || lower.hasSuffix(" books")
            || lower.contains("spoken")
    }

    /// True for a library of meditations / sleep sessions.
    var looksLikeMeditation: Bool {
        let lower = name.lowercased()
        return lower.contains("meditat")
            || lower.contains("mindful")
            || lower.contains("sleep")
            || lower.contains("relax")
            || lower.contains("breath")
    }

    /// The libraries music calls should stay in when the server also has
    /// book or meditation libraries: every other library. Empty when there's
    /// nothing to keep out (or nothing left to keep).
    static func musicScope(in folders: [MusicFolder]) -> [String] {
        let music = folders.filter { !$0.looksLikeAudiobooks && !$0.looksLikeMeditation }
        guard music.count < folders.count, !music.isEmpty else { return [] }
        return music.map(\.id).filter { !$0.isEmpty }
    }
}

struct MusicFoldersPayload: Decodable {
    struct List: Decodable {
        var musicFolder: SubsonicJSON.OneOrMany<MusicFolder>?
    }
    var musicFolders: List
}

// MARK: - Bookmarks (server-synced resume points)

/// Subsonic bookmark: one resume position per user per file.
struct ServerBookmark: Decodable, Hashable {
    var entry: Song
    /// Milliseconds into `entry`.
    var position: Int64
    var comment: String?
    var created: String?
    var changed: String?

    private enum CodingKeys: String, CodingKey {
        case entry, position, comment, created, changed
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entry = try c.decode(Song.self, forKey: .entry)
        if let value = try? c.decode(Int64.self, forKey: .position) {
            position = value
        } else if let text = try? c.decode(String.self, forKey: .position), let value = Int64(text) {
            position = value
        } else {
            position = 0
        }
        comment = try? c.decode(String.self, forKey: .comment)
        created = try? c.decode(String.self, forKey: .created)
        changed = try? c.decode(String.self, forKey: .changed)
    }

    var positionSeconds: TimeInterval { TimeInterval(position) / 1000 }

    var changedDate: Date? {
        guard let raw = changed ?? created else { return nil }
        return ServerBookmark.parseDate(raw)
    }

    static func parseDate(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }
}

struct BookmarksPayload: Decodable {
    struct List: Decodable {
        var bookmark: SubsonicJSON.OneOrMany<ServerBookmark>?
    }
    var bookmarks: List?
}

// MARK: - Internet radio

struct InternetRadioStation: Codable, Hashable, Identifiable {
    let id: String
    var name: String
    var streamUrl: String
    var homePageUrl: String?

    private enum CodingKeys: String, CodingKey { case id, name, streamUrl, homePageUrl }

    init(id: String, name: String, streamUrl: String, homePageUrl: String? = nil) {
        self.id = id
        self.name = name
        self.streamUrl = streamUrl
        self.homePageUrl = homePageUrl
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let intID = SubsonicJSON.int(c, .id) {
            id = String(intID)
        } else {
            id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        }
        name = (try? c.decode(String.self, forKey: .name)) ?? "Station"
        streamUrl = (try? c.decode(String.self, forKey: .streamUrl)) ?? ""
        homePageUrl = try? c.decode(String.self, forKey: .homePageUrl)
    }

    var streamURL: URL? {
        URL(string: streamUrl.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var homePageURL: URL? {
        guard let homePageUrl, !homePageUrl.isEmpty else { return nil }
        return URL(string: homePageUrl)
    }

    /// Short monogram for the generated station tile (Subsonic has no art).
    var monogram: String {
        let words = name
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        let letters = words.prefix(2).compactMap(\.first).map(String.init)
        let joined = letters.joined().uppercased()
        return joined.isEmpty ? "FM" : joined
    }
}

struct InternetRadioStationsPayload: Decodable {
    struct List: Decodable {
        var internetRadioStation: SubsonicJSON.OneOrMany<InternetRadioStation>?
    }
    var internetRadioStations: List?
}
