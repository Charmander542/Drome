import Foundation

/// Dedup rules for the New Picks / Discover preview shelf.
/// Kept free of AVFoundation / UIKit so unit tests can compile this file alone.
enum NewPicksPolicy {
    /// Fold title/artist for remaster-style clones ("Song", "Song - Remastered").
    static func fold(_ raw: String) -> String {
        raw.lowercased()
            .folding(options: .diacriticInsensitive, locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Identity keys for an inbox / outside pick. Claim every key or skip.
    static func pickKeys(spotifyId: String, title: String, artist: String) -> [String] {
        var keys: [String] = []
        let sid = spotifyId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !sid.isEmpty { keys.append("s:\(sid)") }
        let ta = fold(title) + "|" + fold(artist)
        if ta != "|" { keys.append("t:\(ta)") }
        return keys
    }

    /// Identity keys for a resolved preview song (Spotify id and/or title+artist).
    static func songKeys(id: String, title: String, artist: String) -> [String] {
        var keys: [String] = []
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { keys.append("i:\(trimmed)") }
        if trimmed.hasPrefix("preview:") {
            let sid = String(trimmed.dropFirst("preview:".count)).lowercased()
            if !sid.isEmpty { keys.append("s:\(sid)") }
        }
        let ta = fold(title) + "|" + fold(artist)
        if ta != "|" { keys.append("t:\(ta)") }
        return keys
    }

    /// Insert all `keys` into `seen` when none collide. Returns false on any hit.
    static func claim(_ keys: [String], seen: inout Set<String>) -> Bool {
        guard !keys.isEmpty else { return false }
        guard keys.allSatisfy({ !seen.contains($0) }) else { return false }
        for key in keys { seen.insert(key) }
        return true
    }
}
