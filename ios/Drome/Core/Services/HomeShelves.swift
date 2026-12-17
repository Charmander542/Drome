import Foundation

// Home's "Your favorite artists" and "Random albums" rails: who gets a
// circle, and which albums are safe to deal out.

/// An artist the listener plays a lot, for a circle on Home.
struct FavoriteArtist: Codable, Hashable, Identifiable, Sendable {
    /// The server's artist id.
    let id: String
    var name: String
    var plays: Int
    /// The cover of the album they're played most from: the circle's picture
    /// when the artist has no photo.
    var cover: String?
    /// The artist's own picture on the server ("ar-…"), once looked up.
    var photo: String?
    /// The server was asked for `photo`, so an artist without one isn't asked again.
    var photoChecked = false
}

enum FavoriteArtists {
    /// One artist's plays from one album: a slice of this phone's play
    /// history, or an album's play count on the server.
    struct Plays: Hashable, Sendable {
        var artistId: String?
        var artist: String?
        var albumId: String?
        var album: String?
        var genre: String?
        var cover: String?
        var count: Int
    }

    /// Fewer than this and the rail stays hidden: a new listener has no favorites yet.
    static let minimum = 3
    static let limit = 15

    /// Most played first. The server's counts cover every app the listener
    /// plays from; this phone's history covers plays the server never heard
    /// about. A scrobbled play sits in both, so each artist keeps the larger
    /// of its two counts instead of their sum. Meditations, books,
    /// compilations and nameless artists never get a circle.
    static func rank(
        local: [Plays],
        server: [Plays],
        listen: NonMusicCatalog,
        limit: Int = limit
    ) -> [FavoriteArtist] {
        let here = tally(local, listen: listen)
        var merged = tally(server, listen: listen)
        for (id, mine) in here {
            guard let theirs = merged[id] else {
                merged[id] = mine
                continue
            }
            var best = theirs.count >= mine.count ? theirs : mine
            // The server's names come from album artists, cleaner than a
            // track's "A feat. B".
            best.name = theirs.name
            if best.cover == nil { best.cover = theirs.cover ?? mine.cover }
            merged[id] = best
        }
        return merged
            .map { id, tally in
                FavoriteArtist(id: id, name: tally.name, plays: tally.count, cover: tally.cover)
            }
            .sorted {
                if $0.plays != $1.plays { return $0.plays > $1.plays }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            .prefix(limit)
            .map { $0 }
    }

    /// Credits that aren't one artist.
    static func isPlaceholder(_ name: String) -> Bool {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["various artists", "various", "va", "unknown artist", "[unknown artist]",
                "unknown", "[unknown]"].contains(key)
    }

    private struct Tally {
        var name: String
        var namePlays: Int
        var count = 0
        var cover: String?
        var coverPlays = 0
    }

    private static func tally(_ rows: [Plays], listen: NonMusicCatalog) -> [String: Tally] {
        var out: [String: Tally] = [:]
        for row in rows where row.count > 0 {
            guard let id = row.artistId?.trimmingCharacters(in: .whitespaces), !id.isEmpty,
                  let name = row.artist?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, !isPlaceholder(name),
                  !listen.contains(albumID: row.albumId),
                  !listen.isListenArtistName(name),
                  !NonMusicCatalog.looksLikeListen(genre: row.genre, title: row.album)
            else { continue }
            var entry = out[id] ?? Tally(name: name, namePlays: 0)
            entry.count += row.count
            // The credit they're played under most ("A" over "A feat. B").
            if row.count > entry.namePlays
                || (row.count == entry.namePlays && name.count < entry.name.count) {
                entry.name = name
                entry.namePlays = row.count
            }
            if let cover = row.cover, !cover.isEmpty, row.count > entry.coverPlays {
                entry.cover = cover
                entry.coverPlays = row.count
            }
            out[id] = entry
        }
        return out
    }
}

enum RandomAlbums {
    static let limit = 20
    /// Asked for more than shown, so the rail stays full after filtering.
    static let fetchSize = 40

    /// A new hand from the server's random albums. The phone shuffles them
    /// again, so a server or proxy that hands back the same "random" list
    /// still gives a different rail each time the app starts.
    static func deal<R: RandomNumberGenerator>(_ albums: [Album], listen: NonMusicCatalog,
                                               limit: Int = limit,
                                               using generator: inout R) -> [Album] {
        pick(albums.shuffled(using: &generator), listen: listen, limit: limit)
    }

    static func deal(_ albums: [Album], listen: NonMusicCatalog, limit: Int = limit) -> [Album] {
        var generator = SystemRandomNumberGenerator()
        return deal(albums, listen: listen, limit: limit, using: &generator)
    }

    /// These albums in their order (a hand already on screen stays put),
    /// minus anything that could be a meditation or a book, repeats and
    /// nameless albums.
    static func pick(_ albums: [Album], listen: NonMusicCatalog, limit: Int = limit) -> [Album] {
        var seen = Set<String>()
        return listen.clearlyMusic(albums)
            .filter {
                !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && seen.insert($0.id).inserted
            }
            .prefix(limit)
            .map { $0 }
    }
}
