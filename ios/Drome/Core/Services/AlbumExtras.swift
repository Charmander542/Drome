import Foundation

/// Apple Music-style "popular" stars on an album's tracks, from the artist's
/// top songs (Navidrome's getTopSongs, which ranks by Last.fm listeners).
/// Pure so the swiftc test runner checks it.
enum PopularTracks {
    struct Track: Sendable {
        var id: String
        var title: String
    }

    /// Only songs this high in the artist's ranking count as popular.
    static let rankCutoff = 20

    /// Most stars one album gets: about a third of it, 1...5.
    static func limit(forTrackCount count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(5, max(1, Int((Double(count) * 0.35).rounded(.up))))
    }

    /// Track ids to star, best-ranked first. `top` is the artist's top songs
    /// in rank order. A song can match by id, or by title when the ranked copy
    /// lives on another album (a single or a best-of).
    static func pick(album: [Track], top: [Track]) -> [String] {
        guard !album.isEmpty, !top.isEmpty else { return [] }
        let ranked = Array(top.prefix(rankCutoff))
        var rankByID: [String: Int] = [:]
        var rankByTitle: [String: Int] = [:]
        for (rank, track) in ranked.enumerated() {
            if rankByID[track.id] == nil { rankByID[track.id] = rank }
            let key = titleKey(track.title)
            if !key.isEmpty, rankByTitle[key] == nil { rankByTitle[key] = rank }
        }
        var hits: [(id: String, rank: Int)] = []
        var claimedTitles = Set<String>()
        for track in album {
            let key = titleKey(track.title)
            guard let rank = rankByID[track.id] ?? (key.isEmpty ? nil : rankByTitle[key]) else { continue }
            // Two copies of one song on an album (a bonus mix): star the first.
            if !key.isEmpty, !claimedTitles.insert(key).inserted { continue }
            hits.append((track.id, rank))
        }
        return hits
            .sorted { $0.rank < $1.rank }
            .prefix(limit(forTrackCount: album.count))
            .map(\.id)
    }

    /// Title without versions, features or punctuation: "Hey Jude (Remastered
    /// 2015)" and "Hey Jude - 2015 Remaster" both become "heyjude".
    static func titleKey(_ raw: String) -> String {
        var text = raw.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
        // Drop bracketed parts: (Remastered), [Live], {Demo}.
        var depth = 0
        var kept = ""
        for character in text {
            switch character {
            case "(", "[", "{": depth += 1
            case ")", "]", "}": depth = max(0, depth - 1)
            default: if depth == 0 { kept.append(character) }
            }
        }
        text = kept
        // " - 2009 Remaster", " - Live at …", " – Radio Edit".
        for separator in [" - ", " – ", " — "] {
            if let range = text.range(of: separator) {
                text = String(text[..<range.lowerBound])
            }
        }
        // "Song feat. Someone" / "Song ft Someone".
        for marker in [" feat. ", " feat ", " ft. ", " ft ", " featuring "] {
            if let range = text.range(of: marker) {
                text = String(text[..<range.lowerBound])
            }
        }
        return String(text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// Compilations have no single artist to rank against.
    static func isCompilationArtist(_ name: String?) -> Bool {
        let folded = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return folded.isEmpty || folded == "various artists" || folded == "various"
            || folded == "[unknown artist]" || folded == "unknown artist"
    }
}

/// Wishlist songs on their way into an album: "Get Rest of Album" adds, or
/// tracks wished some other way. Shown as loading rows on the album page.
enum WishlistPending {
    struct Wish: Sendable, Equatable {
        var id: Int64
        var kind: String
        var title: String
        var artist: String
        var album: String
        var status: String?
        var acquired: Bool
    }

    /// Still coming: not arrived, and not failed or skipped.
    static func isPending(_ wish: Wish) -> Bool {
        guard !wish.acquired, wish.kind.isEmpty || wish.kind == "track" else { return false }
        switch wish.status ?? "" {
        case "", "queued", "downloading": return true
        default: return false
        }
    }

    /// Pending wishes for one album, minus songs the album already has
    /// (the wishlist can lag a scan by a minute).
    static func forAlbum(
        _ wishes: [Wish],
        albumName: String,
        albumArtist: String?,
        ownedTitles: [String]
    ) -> [Wish] {
        let albumKey = albumKey(albumName)
        guard !albumKey.isEmpty else { return [] }
        let artistKey = PopularTracks.titleKey(albumArtist ?? "")
        let checkArtist = !PopularTracks.isCompilationArtist(albumArtist) && !artistKey.isEmpty
        let owned = Set(ownedTitles.map(PopularTracks.titleKey))
        var seen = Set<String>()
        return wishes.filter { wish in
            guard isPending(wish) else { return false }
            let wishAlbum = Self.albumKey(wish.album)
            guard !wishAlbum.isEmpty,
                  wishAlbum == albumKey || wishAlbum.hasPrefix(albumKey) || albumKey.hasPrefix(wishAlbum)
            else { return false }
            if checkArtist {
                let wishArtist = PopularTracks.titleKey(wish.artist)
                guard wishArtist.contains(artistKey) || artistKey.contains(wishArtist) else { return false }
            }
            let title = PopularTracks.titleKey(wish.title)
            guard !owned.contains(title) else { return false }
            return seen.insert(title).inserted
        }
    }

    /// Album name without edition tags: "Abbey Road (Super Deluxe Edition)"
    /// matches "Abbey Road".
    static func albumKey(_ raw: String) -> String {
        PopularTracks.titleKey(raw)
    }
}
