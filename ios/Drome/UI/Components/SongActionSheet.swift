import SwiftUI
import UIKit

/// Spotify-style bottom sheet for a song row (long-press or "…").
/// Anything that presents or navigates is handed back to the row and runs
/// after the sheet has finished dismissing.
struct SongActionSheet: View {
    enum Deferred {
        case addToPlaylist
        case share
        case handoff
        case album
        case artist(SongNavigation.ArtistRoute)
        case removeFromPlaylist
    }

    let song: Song
    var canRemoveFromPlaylist: Bool
    var removeFromPlaylistTitle: String
    var omitRotationToggle: Bool
    /// Close the sheet; run `then` (if any) once it's gone.
    var close: (Deferred?) -> Void

    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var ratings: RatingsStore
    @EnvironmentObject private var rotation: RotationManager
    @EnvironmentObject private var downloads: DownloadManager
    @Environment(\.session) private var session

    var body: some View {
        List {
            Section {
                header
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 8, trailing: 4))
                    .listRowSeparator(.hidden)
                HStack {
                    Text("Rating")
                        .foregroundStyle(DromeTheme.muted)
                    Spacer()
                    StarRatingControl(rating: ratings.rating(for: song), size: 18) { value in
                        ratings.setRating(value, for: song)
                    }
                }
                .listRowBackground(DromeTheme.elevated)
            }

            Section {
                row("Play Next", "text.line.first.and.arrowtriangle.forward") {
                    player.playNext(song)
                    close(nil)
                }
                row("Add to Queue", "text.append") {
                    player.addToQueue(song)
                    close(nil)
                }
                row("Add to Playlist", "text.badge.plus") { close(.addToPlaylist) }
            }

            Section {
                if SongNavigation.albumRoute(for: song) != nil {
                    row("Go to Album", "square.stack") { close(.album) }
                }
                let artists = SongNavigation.artistRoutes(for: song)
                if artists.count > 1 {
                    ForEach(artists) { route in
                        row("Go to \(route.name)", "person.wave.2") { close(.artist(route)) }
                    }
                } else if let route = artists.first ?? SongNavigation.artistRoute(for: song) {
                    row("Go to Artist", "person.wave.2") { close(.artist(route)) }
                }
            }

            Section {
                downloadRow
                row("Share", "square.and.arrow.up") { close(.share) }
                if canHandOff {
                    row("Send to…", "paperplane") { close(.handoff) }
                }
                if !omitRotationToggle {
                    if rotation.contains(song.id) {
                        row("Remove from Out of Rotation", "lock.open") {
                            Task { await rotation.remove(song, manual: true) }
                            close(nil)
                        }
                    } else {
                        row("Add to Out of Rotation", "lock") {
                            Task { await rotation.add(song, manual: true) }
                            close(nil)
                        }
                    }
                }
                if canRemoveFromPlaylist {
                    row(removeFromPlaylistTitle, "trash", role: .destructive) {
                        close(.removeFromPlaylist)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(12)
        .scrollContentBackground(.hidden)
        .background(DromeTheme.background)
        .preferredColorScheme(.dark)
    }

    private var canHandOff: Bool { Self.canHandOff(song, session: session) }

    /// Hand-offs need the companion, and a 30s preview can't be played by id.
    static func canHandOff(_ song: Song, session: AppSession?) -> Bool {
        session?.wishlist != nil && !song.isPreview
    }

    /// Sheet height (points) that fits every row without scrolling. Counted
    /// from the rows the sheet will show, so it holds on any phone size.
    /// Measured on device: ~50pt per row, ~12pt between sections, ~155pt
    /// for the grabber, header and Rating row.
    static func idealHeight(
        for song: Song,
        session: AppSession?,
        canRemove: Bool,
        omitRotationToggle: Bool
    ) -> CGFloat {
        var rows = 3 // Play Next, Add to Queue, Add to Playlist
        var sections = 2 // header + Rating, queue
        var nav = SongNavigation.albumRoute(for: song) != nil ? 1 : 0
        let artists = SongNavigation.artistRoutes(for: song)
        if artists.count > 1 {
            nav += artists.count
        } else if !artists.isEmpty || SongNavigation.artistRoute(for: song) != nil {
            nav += 1
        }
        if nav > 0 { sections += 1 }
        rows += nav
        rows += 2 // Download, Share
        if canHandOff(song, session: session) { rows += 1 }
        if !omitRotationToggle { rows += 1 }
        if canRemove { rows += 1 }
        sections += 1
        let metrics = UIFontMetrics(forTextStyle: .body)
        return metrics.scaledValue(for: 155)
            + CGFloat(rows) * metrics.scaledValue(for: 50)
            + CGFloat(sections - 1) * 12
            + 20
    }

    private var header: some View {
        HStack(spacing: 12) {
            RemoteImage(url: session?.artworkURL(for: song, size: 120))
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(song.title)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Text([song.displayArtist, song.album ?? ""]
                        .filter { !$0.isEmpty }
                        .joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var downloadRow: some View {
        if downloads.isDownloaded(song.id) {
            row("Remove Download", "trash", role: .destructive) {
                downloads.remove(songId: song.id)
                close(nil)
            }
        } else if downloads.isBusy(song.id) {
            row("Cancel Download", "xmark.circle", role: .destructive) {
                downloads.cancel(songId: song.id)
                close(nil)
            }
        } else {
            row("Download", "arrow.down.circle") {
                downloads.download([song])
                close(nil)
            }
        }
    }

    private func row(
        _ title: String,
        _ systemImage: String,
        role: ButtonRole? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(role: role, action: action) {
            Label(title, systemImage: systemImage)
        }
        .listRowBackground(DromeTheme.elevated)
    }
}
