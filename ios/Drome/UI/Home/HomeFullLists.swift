import SwiftUI

/// Aura-style “see all” destinations for Home section chevrons.
struct AlbumsFullListView: View {
    let title: String
    let albums: [Album]

    @EnvironmentObject private var session: AppSession

    var body: some View {
        List {
            ForEach(albums) { album in
                NavigationLink {
                    AlbumDetailView(albumID: album.id, placeholder: album)
                } label: {
                    HStack(spacing: 12) {
                        RemoteImage(url: session.artworkURL(id: album.coverArt ?? album.id, size: 120))
                            .frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(album.name)
                                .font(DromeTheme.rowTitle)
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            if let artist = album.artist, !artist.isEmpty {
                                Text(artist)
                                    .font(.caption)
                                    .foregroundStyle(DromeTheme.muted)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(DromeTheme.background)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
    }
}

struct PlaylistsFullListView: View {
    let title: String
    let playlists: [Playlist]

    @EnvironmentObject private var session: AppSession

    var body: some View {
        List {
            ForEach(playlists) { playlist in
                NavigationLink {
                    PlaylistDetailView(playlistID: playlist.id, placeholder: playlist)
                } label: {
                    HStack(spacing: 12) {
                        RemoteImage(
                            url: session.artworkURL(
                                id: PlaylistCoverStore.serverCoverID(
                                    coverArt: playlist.coverArt, playlistID: playlist.id),
                                size: 120))
                            .frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(playlist.name)
                                .font(DromeTheme.rowTitle)
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(Playlist.songCountLabel(playlist.songCount ?? 0))
                                .font(.caption)
                                .foregroundStyle(DromeTheme.muted)
                        }
                    }
                }
                .listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(DromeTheme.background)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
    }
}
