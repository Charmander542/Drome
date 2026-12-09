import Foundation

/// "New in your library" = Navidrome's newest albums plus the albums that
/// wishlist downloads just landed in. Navidrome dates an album by when it
/// first appeared, so a song that joins an album you already had never moves
/// it up; the companion's arrivals log fills that gap.
/// Pure helpers (tested by `scripts/test-new-in-library.swift`).
enum NewInLibrary {
    /// Newest first by date, one entry per id. Items without a date keep
    /// their place after every dated item, in their original order.
    static func merge<T>(arrived: [(item: T, at: Date)], newest: [(item: T, at: Date?)],
                         id: (T) -> String, limit: Int = 24) -> [T] {
        var best: [String: (item: T, at: Date?, order: Int)] = [:]
        var order = 0
        func offer(_ item: T, _ at: Date?) {
            let key = id(item)
            order += 1
            if let existing = best[key] {
                if let at, existing.at.map({ at > $0 }) ?? true {
                    best[key] = (item, at, existing.order)
                }
            } else {
                best[key] = (item, at, order)
            }
        }
        for entry in arrived { offer(entry.item, entry.at) }
        for entry in newest { offer(entry.item, entry.at) }
        let sorted = best.values.sorted { a, b in
            switch (a.at, b.at) {
            case let (x?, y?): return x != y ? x > y : a.order < b.order
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return a.order < b.order
            }
        }
        return Array(sorted.prefix(limit).map(\.item))
    }

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Navidrome `created` ("2026-12-01T10:22:33.123Z") or the companion's RFC 3339.
    static func date(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        return isoFractional.date(from: raw) ?? iso.date(from: raw)
    }

    /// Lowercased, accents and punctuation dropped, edition suffixes in
    /// brackets removed: "Discovery (Remastered)" → "discovery".
    static func normalized(_ text: String) -> String {
        var s = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        while let open = s.lastIndex(where: { $0 == "(" || $0 == "[" }),
              let close = s[open...].firstIndex(where: { $0 == ")" || $0 == "]" }) {
            s.removeSubrange(open...close)
        }
        s = s.replacingOccurrences(of: "&", with: " and ")
        let kept = s.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    /// Does a library album (name, artist) match the album an arrival landed in?
    static func albumMatches(name: String, artist: String?, arrivalAlbum: String,
                             arrivalArtists: [String]) -> Bool {
        guard normalized(name) == normalized(arrivalAlbum), !normalized(arrivalAlbum).isEmpty else { return false }
        guard let artist, !artist.isEmpty else { return true }
        let have = normalized(artist)
        return arrivalArtists.contains { candidate in
            let want = normalized(candidate)
            return !want.isEmpty && (have.contains(want) || want.contains(have))
        }
    }
}
