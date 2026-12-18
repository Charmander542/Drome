#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import LinkPresentation

/// Share a playlist the way we share tracks — deep link + friendly card.
/// Recipients on the same Navidrome open the playlist; others still get the name.
enum PlaylistShare {
    static func url(playlistId: String) -> URL {
        URL(string: "drome://playlist/\(playlistId)")!
    }

    static func playURL(playlistId: String, name: String) -> URL {
        var components = URLComponents()
        components.scheme = "drome"
        components.host = "play"
        components.queryItems = [
            URLQueryItem(name: "resume", value: "playlist:\(playlistId)"),
            URLQueryItem(name: "entry", value: "playlist:\(playlistId)"),
        ]
        return components.url ?? url(playlistId: playlistId)
    }

    /// An https page with the playlist's cover when there's a companion
    /// server (works in Messages), else the drome:// link.
    @MainActor
    static func present(playlist: Playlist, songs: [Song] = []) {
        #if os(iOS) || os(macOS)
        BoopShare.present(.playlist(playlist, songs: songs))
        #endif
    }
}
