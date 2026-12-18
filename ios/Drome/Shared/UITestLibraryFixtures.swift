import Foundation

#if os(iOS) || os(macOS)
/// Offline library rows for XCUITest chrome walks — enough to open playlist /
/// album / artist detail without a live Navidrome.
enum UITestLibraryFixtures {
    static let artistID = "uitest-artist"
    static let albumID = "uitest-album"
    static let playlistID = "uitest-playlist"
    static let songID = "uitest-song"

    /// The fixture track, as the library and the player bar show it.
    static var song: Song {
        var song = Song(id: songID, title: "UITest Track — Now Playing")
        song.album = "UITest Album"
        song.albumId = albumID
        song.artist = "UITest Artist"
        song.artistId = artistID
        song.duration = 240
        song.track = 1
        song.bitRate = 320
        song.suffix = "mp3"
        return song
    }

    static func install(serverKey: String) {
        let song = Self.song

        let album = Album(
            id: albumID,
            name: "UITest Album",
            artist: "UITest Artist",
            artistId: artistID,
            songCount: 1,
            duration: 240,
            year: 2024)

        let artist = Artist(
            id: artistID,
            name: "UITest Artist",
            albumCount: 1)

        let playlist = Playlist(
            id: playlistID,
            name: "UITest Playlist",
            owner: "uitest",
            songCount: 1,
            duration: 240)

        LibraryListCatalog.storePlaylists([playlist], serverKey: serverKey)
        LibraryListCatalog.storeAlbums([album], serverKey: serverKey, isComplete: true)
        LibraryListCatalog.storeArtistSections(
            [(letter: "U", artists: [artist])],
            serverKey: serverKey,
            isComplete: true)
        LibraryListCatalog.storeSongs([song], serverKey: serverKey, isComplete: true)

        LibraryDetailCache.store(album: AlbumWithSongs(
            id: albumID,
            name: album.name,
            artist: album.artist,
            artistId: album.artistId,
            coverArt: nil,
            songCount: 1,
            duration: 240,
            year: 2024,
            genre: nil,
            userRating: nil,
            song: [song]))

        LibraryDetailCache.store(playlist: PlaylistWithSongs(
            id: playlistID,
            name: playlist.name,
            comment: nil,
            owner: "uitest",
            isPublic: false,
            songCount: 1,
            duration: 240,
            coverArt: nil,
            entry: [song]))

        LibraryDetailCache.store(
            artist: ArtistWithAlbums(
                id: artistID,
                name: artist.name,
                coverArt: nil,
                artistImageUrl: nil,
                albumCount: 1,
                album: [album]),
            topSongs: [song],
            owned: [song])
    }
}
#endif
