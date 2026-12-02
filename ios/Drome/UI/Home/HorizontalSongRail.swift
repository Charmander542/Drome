import SwiftUI

/// Horizontal rail of recently played *tracks* (not albums).
struct HorizontalSongRail: View {
    let title: String
    let songs: [Song]

    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var ratings: RatingsStore
    @State private var pendingPlayIndex: Int?
    @State private var showReplaceQueueConfirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            Text(title)
                .font(DromeTheme.headlineFont)
                .padding(.horizontal, DromeTheme.Space.screen)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: DromeTheme.Space.rail) {
                    ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                        songCard(song, index: index)
                            .frame(width: 148, alignment: .topLeading)
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
            }
            .dromeIgnoreMiniPlayerScrollMargin()
        }
        .confirmReplaceUserQueue(
            isPresented: $showReplaceQueueConfirm,
            queueCount: player.userQueue.count,
            onClearAndPlay: {
                if let index = pendingPlayIndex { commitPlay(index: index, clearUserQueue: true) }
                pendingPlayIndex = nil
            },
            onKeepAndPlay: {
                if let index = pendingPlayIndex { commitPlay(index: index, clearUserQueue: false) }
                pendingPlayIndex = nil
            },
            onCancel: { pendingPlayIndex = nil }
        )
    }

    private func songCard(_ song: Song, index: Int) -> some View {
        Button {
            requestPlay(index: index)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                RemoteImage(url: session.artworkURL(
                    id: song.coverArt ?? song.albumId ?? song.id, size: 300))
                    .aspectRatio(1, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                HStack(spacing: 4) {
                    Text(song.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    RatingBadge(rating: ratings.rating(for: song), size: 10)
                }
                SongArtistLinks(song: song, font: .caption, color: DromeTheme.muted,
                                navigatesOnTap: false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffectDisabled()
    }

    private func requestPlay(index: Int) {
        guard songs.indices.contains(index) else { return }
        if !player.userQueue.isEmpty {
            pendingPlayIndex = index
            showReplaceQueueConfirm = true
            return
        }
        commitPlay(index: index, clearUserQueue: true)
    }

    private func commitPlay(index: Int, clearUserQueue: Bool) {
        let song = songs[index]
        player.play(songs, startAt: index,
                    context: PlaybackContext(label: song.title, kind: .search),
                    clearUserQueue: clearUserQueue)
    }
}
