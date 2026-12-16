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

/// Everything on Home's Made for you shelf, as a grid of covers rather than a
/// list: the covers carry the mix names, so rows would only repeat them.
struct MadeForYouGridView: View {
    let title: String
    let mixes: [DailyMix]
    var inbox: HandoffInbox? = nil
    var mixtapes: [Mixtape] = []

    private static let spacing: CGFloat = 12
    /// Two across on a phone, more on wider screens.
    private static let minimumCover: CGFloat = 160

    var body: some View {
        GeometryReader { geo in
            let side = DromeTheme.Space.screen
            let usable = max(geo.size.width - side * 2, Self.minimumCover)
            let columns = max(2, Int((usable + Self.spacing) / (Self.minimumCover + Self.spacing)))
            let cover = floor((usable - Self.spacing * CGFloat(columns - 1)) / CGFloat(columns))
            ScrollView {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.fixed(cover), spacing: Self.spacing), count: columns),
                    alignment: .leading,
                    spacing: Self.spacing
                ) {
                    if let inbox {
                        InboxGridCell(inbox: inbox, coverSize: cover)
                    }
                    ForEach(mixtapes) { tape in
                        NavigationLink {
                            DailyMixDetailView(mix: tape.card, savesAs: tape.playlistName)
                        } label: {
                            DailyMixCard(mix: tape.card, coverSize: cover)
                        }
                        .buttonStyle(.plain)
                    }
                    // Same lead artists as the shelf, so each cover matches it.
                    ForEach(CoverArtists.distinctLeads(mixes)) { mix in
                        NavigationLink {
                            DailyMixDetailView(mix: mix)
                        } label: {
                            DailyMixCard(mix: mix, coverSize: cover)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, side)
                .padding(.vertical, 12)
            }
        }
        .background(DromeTheme.background)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
    }
}

/// "Sent to You" in the grid, kept live so the count clears after opening it.
private struct InboxGridCell: View {
    @ObservedObject var inbox: HandoffInbox
    let coverSize: CGFloat

    var body: some View {
        if let card = inbox.card {
            NavigationLink {
                HandoffInboxView(inbox: inbox)
            } label: {
                HandoffInboxCard(card: card, unseen: inbox.unseen, coverSize: coverSize)
            }
            .buttonStyle(.plain)
        }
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
                        PlaylistArtwork(
                            playlistID: playlist.id,
                            coverArt: playlist.coverArt,
                            session: session,
                            size: PlaylistArtwork.requestSize)
                            .frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(
                                cornerRadius: DromeTheme.Radius.md, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(playlist.name)
                                .font(DromeTheme.rowTitle)
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(playlist.metaLabel)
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
