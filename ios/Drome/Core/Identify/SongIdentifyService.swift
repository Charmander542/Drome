#if os(iOS) || os(macOS)
import Foundation
import SwiftUI

/// Where an identified song stands against the library and the wishlist.
enum IdentifyLookup: Equatable {
    case inLibrary(Song)
    /// Not in the library; the Spotify track to wishlist, when one matched.
    case missing(SpotifySearchHit?)
    /// Not in the library, and the companion couldn't be asked.
    case companionUnreachable(String)
    case failed(String)
}

/// Library + Spotify lookups for "Identify Song".
@MainActor
enum SongIdentifyService {
    /// The library copy of the song, if there is one.
    static func librarySong(for song: IdentifiedSong, client: SubsonicClient) async throws -> Song? {
        for query in SongIdentifyMatching.libraryQueries(title: song.title, artist: song.artist) {
            let songs = try await client.search(query, artistCount: 0, albumCount: 0, songCount: 40).song ?? []
            let candidates = songs.map {
                SongIdentifyMatching.Candidate(id: $0.id, title: $0.title, artist: $0.displayArtist)
            }
            if let hit = SongIdentifyMatching.bestMatch(candidates, title: song.title, artist: song.artist, isrc: song.isrc),
               let match = songs.first(where: { $0.id == hit.id }) {
                return match
            }
        }
        return nil
    }

    /// The Spotify track for the song: by ISRC first, then by name.
    static func spotifyTrack(for song: IdentifiedSong, wishlist: DromeWishlistClient) async throws -> SpotifySearchHit? {
        var firstISRCHit: SpotifySearchHit?
        for query in SongIdentifyMatching.spotifyQueries(title: song.title, artist: song.artist, isrc: song.isrc) {
            let hits = try await wishlist.search(query: query, types: "track", limit: 8)
                .filter { $0.kind == "track" && !$0.spotifyId.isEmpty }
            if query.hasPrefix("isrc:"), let first = hits.first { firstISRCHit = firstISRCHit ?? first }
            let candidates = hits.map {
                SongIdentifyMatching.Candidate(id: $0.spotifyId, title: $0.title, artist: $0.artist)
            }
            if let hit = SongIdentifyMatching.bestMatch(candidates, title: song.title, artist: song.artist, isrc: nil),
               let match = hits.first(where: { $0.spotifyId == hit.id }) {
                return match
            }
        }
        // An ISRC hit is the same recording even when the names differ.
        return firstISRCHit
    }

    static func lookup(_ song: IdentifiedSong, session: AppSession) async -> IdentifyLookup {
        do {
            if let local = try await librarySong(for: song, client: session.client) {
                return .inLibrary(local)
            }
        } catch {
            return .failed("Couldn’t search your library: \(error.localizedDescription)")
        }
        guard let wishlist = session.wishlist else { return .missing(nil) }
        do {
            return .missing(try await spotifyTrack(for: song, wishlist: wishlist))
        } catch {
            return .companionUnreachable(CompanionNetworkError.shortReason(for: error))
        }
    }

    /// Adds the track to the wishlist. Returns a short result line.
    /// What a wishlist add did. `isOnWishlist` turns the button into its
    /// "Added" state; `detail` is shown under it when the button alone
    /// doesn't say everything (song counts, or why nothing was added).
    struct WishlistOutcome {
        var isOnWishlist: Bool
        var detail: String?
    }

    static func wishlistTrack(_ hit: SpotifySearchHit, wishlist: DromeWishlistClient) async throws -> WishlistOutcome {
        _ = try await wishlist.add(spotifyLink: link(for: hit, kind: "track"))
        return WishlistOutcome(isOnWishlist: true, detail: nil)
    }

    /// Finds the track's album on Spotify and wishlists it; the companion
    /// skips songs already in the library.
    static func wishlistAlbum(of hit: SpotifySearchHit, wishlist: DromeWishlistClient) async throws -> WishlistOutcome {
        let message = try await wishlistAlbumMessage(of: hit, wishlist: wishlist)
        return WishlistOutcome(isOnWishlist: message.added, detail: message.text)
    }

    private static func wishlistAlbumMessage(
        of hit: SpotifySearchHit, wishlist: DromeWishlistClient
    ) async throws -> (text: String, added: Bool) {
        let album = hit.album.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !album.isEmpty else { return ("Spotify didn’t say which album this is on.", false) }
        let artist = SongIdentifyMatching.leadArtist(hit.artist)
        let albums = try await wishlist.search(
            query: "album:\"\(album)\" artist:\"\(artist)\"", types: "album", limit: 10)
            .filter { $0.kind == "album" && !$0.spotifyId.isEmpty }
        let pick = AlbumCompletion.pickAlbum(
            albums.map { AlbumCompletion.AlbumCandidate(id: $0.spotifyId, title: $0.title, artist: $0.artist, trackCount: $0.trackCount) },
            title: album, artist: artist, localTrackCount: 0)
        let chosenID: String?
        switch pick {
        case .match(let candidate): chosenID = candidate.id
        case .choose(let options): chosenID = options.first?.id
        case .none: chosenID = nil
        }
        guard let chosenID, let chosen = albums.first(where: { $0.spotifyId == chosenID }) else {
            return ("Couldn’t find “\(album)” on Spotify.", false)
        }
        switch try await wishlist.add(spotifyLink: link(for: chosen, kind: "album")) {
        case .entry:
            return ("Added “\(album)” to your wishlist.", true)
        case .playlist(let result):
            if result.added == 0 {
                return (result.skippedOwned > 0 ? "You already have every song on “\(album)”." : "“\(album)” is already on your wishlist.", true)
            }
            return ("Added \(result.added == 1 ? "1 song" : "\(result.added) songs") from “\(album)” to your wishlist.", true)
        }
    }

    private static func link(for hit: SpotifySearchHit, kind: String) -> String {
        let trimmed = hit.spotifyUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "https://open.spotify.com/\(kind)/\(hit.spotifyId)" : trimmed
    }
}

/// Recently identified songs (newest first), kept on this device.
enum IdentifiedSongHistory {
    private static let key = "drome.identify.history.v1"
    static let limit = 40

    static func load() -> [IdentifiedSong] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let songs = try? JSONDecoder().decode([IdentifiedSong].self, from: data) else { return [] }
        return songs
    }

    @discardableResult
    static func add(_ song: IdentifiedSong) -> [IdentifiedSong] {
        var songs = load().filter { !sameSong($0, song) }
        songs.insert(song, at: 0)
        if songs.count > limit { songs.removeLast(songs.count - limit) }
        save(songs)
        return songs
    }

    /// Updates a saved song in place (same id).
    @discardableResult
    static func replace(_ song: IdentifiedSong) -> [IdentifiedSong] {
        let songs = load().map { $0.id == song.id ? song : $0 }
        save(songs)
        return songs
    }

    @discardableResult
    static func remove(_ song: IdentifiedSong) -> [IdentifiedSong] {
        let songs = load().filter { $0.id != song.id }
        save(songs)
        return songs
    }

    private static func sameSong(_ a: IdentifiedSong, _ b: IdentifiedSong) -> Bool {
        if let x = a.shazamID, let y = b.shazamID { return x == y }
        return AlbumCompletion.normalizeTitle(a.title) == AlbumCompletion.normalizeTitle(b.title)
            && AlbumCompletion.normalizeArtist(a.artist) == AlbumCompletion.normalizeArtist(b.artist)
    }

    private static func save(_ songs: [IdentifiedSong]) {
        if let data = try? JSONEncoder().encode(songs) { UserDefaults.standard.set(data, forKey: key) }
    }
}

/// Opens the Identify sheet from anywhere: the Search button, Control
/// Center, Siri / Shortcuts, `drome://identify`.
@MainActor
final class IdentifyCenter: ObservableObject {
    static let shared = IdentifyCenter()

    @Published var isPresented = false
    /// Bumped on each "listen now" request so an open sheet starts again.
    @Published private(set) var listenRequest = 0

    func present(listen: Bool = true) {
        if listen { listenRequest += 1 }
        isPresented = true
    }

    /// Picks up a Control Center / Shortcuts tap that launched the app.
    func consumePendingRequest() {
        if IdentifySongBridge.consumePending() { present() }
    }
}
#endif
