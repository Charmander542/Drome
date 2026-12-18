import SwiftUI

struct SongRow: View {
    let song: Song
    var index: Int?
    /// Album pages: one of the artist's most-played songs (a star by the
    /// number). Declared before `onPlay` so the trailing-closure call still works.
    var isPopular: Bool = false
    var showAlbum: Bool = false
    var trailing: AnyView? = nil
    /// Kind label ("SONG") shown under the subtitle at accessibility sizes so
    /// the title keeps the full row width.
    var footnote: String? = nil
    /// When true (default), attaches List swipe actions for queue.
    var enablesSwipeActions: Bool = true
    /// Cheaper row for huge catalogs (plain artist text, still shows cover).
    var lightweight: Bool = false
    /// Tap anywhere on the row to play. View Artist / View Album stay in the context menu.
    var playsOnTap: Bool = true
    /// Override the default single-track play (album/playlist context, search queue, etc).
    var onPlay: (() -> Void)? = nil
    /// When set (playlist detail), swipe + context menu can remove this row.
    var onRemoveFromPlaylist: (() -> Void)? = nil
    /// Context-menu label for `onRemoveFromPlaylist` (Out of Rotation vs playlist).
    var removeFromPlaylistTitle: String = "Remove from Playlist"
    /// Hide Add/Remove Out of Rotation when the row is already on that playlist.
    var omitRotationToggle: Bool = false

    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var ratings: RatingsStore
    @EnvironmentObject private var rotation: RotationManager
    @EnvironmentObject private var downloads: DownloadManager
    @Environment(\.session) private var session
    @Environment(\.dromeAccent) private var dromeAccent

    @State private var showAddToPlaylist = false
    @State private var showReplaceQueueConfirm = false

    @Environment(\.songNavigator) private var songNavigator
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// iPad / Mac album, playlist and Songs pages: Aura's table columns.
    @Environment(\.wideSongColumns) private var pageColumns

    /// Columns only for plain rows (a custom trailing view keeps its layout).
    private var columns: WideSongColumns { trailing == nil ? pageColumns : .off }

    var body: some View {
        // Equatable content skips heavy row rebuilds when global stores tick
        // (play/pause, download progress, rating ingest) but this song's
        // visible state is unchanged.
        //
        // List (Search, albums, playlists) swallows nested Buttons — tap the
        // row itself so play always fires. "…" sits outside the tap area so it
        // can't also start playback.
        HStack(spacing: 2) {
        EquatableSongRowContent(
            song: song,
            index: index,
            showAlbum: showAlbum,
            trailing: trailing,
            footnote: footnote,
            stacksDuration: dynamicTypeSize.isAccessibilitySize,
            isCurrent: player.current?.song.id == song.id,
            rating: ratings.rating(for: song),
            inRotation: rotation.contains(song.id),
            isDownloaded: downloads.isDownloaded(song.id),
            coverURL: session?.artworkURL(for: song, size: 96),
            accent: dromeAccent,
            accentToken: "\(dromeAccent)",
            lightweight: lightweight,
            titleLineLimit: dynamicTypeSize.isAccessibilitySize ? 2 : 1,
            isPopular: isPopular,
            columns: columns
        )
        .equatable()
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded {
            playTapped()
        })
        .onLongPressGesture(minimumDuration: 0.4) {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            presentActions()
        }
        .accessibilityAddTraits(playsOnTap ? .isButton : [])
        .accessibilityHint(playsOnTap ? "Plays this song" : "")
        .accessibilityAction(named: "More actions") { presentActions() }

        if columns != .off {
            WideRowStars(rating: ratings.rating(for: song)) { ratings.setRating($0, for: song) }
            Text(song.durationText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(DromeTheme.muted)
                .lineLimit(1)
                .frame(width: WideSongColumns.timeWidth, alignment: .trailing)
        }

        if trailing == nil {
            Button {
                presentActions()
            } label: {
                Color.clear
                    .frame(width: 46, height: 46)
                    .overlay {
                        Image(systemName: "ellipsis")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(DromeTheme.muted)
                    }
                    .contentShape(Rectangle())
            }
            // Borderless so the List doesn't route the whole row's tap here.
            // 46pt measures at least 44pt in a medium-detent sheet (~4% scale).
            .buttonStyle(.borderless)
            .frame(width: 46, height: 46)
            .contentShape(Rectangle())
            .accessibilityLabel("More actions")
        }
        }
        .sheet(isPresented: $showAddToPlaylist) {
            if let session {
                NavigationStack {
                    AddToPlaylistView(song: song)
                        .dromeSession(session)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                DromeSheetCloseButton { showAddToPlaylist = false }
                            }
                        }
                }
                .preferredColorScheme(.dark)
            }
        }
        // Swipes stay available on lightweight Search/Library rows.
        .modifier(ConditionalSongSwipe(
            enabled: enablesSwipeActions,
            song: song,
            onRemoveFromPlaylist: onRemoveFromPlaylist))
        .confirmReplaceUserQueue(
            isPresented: $showReplaceQueueConfirm,
            queueCount: player.userQueue.count,
            onClearAndPlay: { commitPlay(clearUserQueue: true) },
            onKeepAndPlay: { commitPlay(clearUserQueue: false) }
        )
    }

    private func playTapped() {
        guard playsOnTap else { return }
        if !player.userQueue.isEmpty {
            showReplaceQueueConfirm = true
            return
        }
        commitPlay(clearUserQueue: true)
    }

    private func commitPlay(clearUserQueue: Bool) {
        if let onPlay {
            if clearUserQueue {
                onPlay()
            } else {
                player.performPreservingUserQueue(onPlay)
            }
        } else {
            player.play([song], startAt: 0,
                        context: PlaybackContext(label: song.title, kind: .search),
                        clearUserQueue: clearUserQueue)
        }
    }

    /// The sheet is presented outside the List (see `SongActionsPresenter`)
    /// so a row rebuild can't close it while it opens.
    private func presentActions() {
        guard let session else { return }
        SongActionsPresenter.present(song: song, session: session, context: .init(
            canRemoveFromPlaylist: onRemoveFromPlaylist != nil,
            removeFromPlaylistTitle: removeFromPlaylistTitle,
            omitRotationToggle: omitRotationToggle,
            accent: dromeAccent,
            usesLargeDetent: dynamicTypeSize.isAccessibilitySize,
            navigator: songNavigator,
            onRemoveFromPlaylist: onRemoveFromPlaylist,
            onAddToPlaylist: { showAddToPlaylist = true }))
    }
}

/// Heavy row chrome — skipped via `.equatable()` when inputs are unchanged.
private struct EquatableSongRowContent: View, Equatable {
    let song: Song
    let index: Int?
    let showAlbum: Bool
    let trailing: AnyView?
    var footnote: String? = nil
    var stacksDuration: Bool = false
    let isCurrent: Bool
    let rating: Int
    let inRotation: Bool
    let isDownloaded: Bool
    let coverURL: URL?
    let accent: Color
    /// String form so equatable reliably notices accent changes (Color == is flaky).
    let accentToken: String
    let lightweight: Bool
    var titleLineLimit: Int = 1
    var isPopular: Bool = false
    var columns: WideSongColumns = .off

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.song.id == rhs.song.id
            && lhs.song.title == rhs.song.title
            && lhs.song.duration == rhs.song.duration
            && lhs.song.album == rhs.song.album
            && lhs.song.displayArtist == rhs.song.displayArtist
            && lhs.index == rhs.index
            && lhs.showAlbum == rhs.showAlbum
            && lhs.footnote == rhs.footnote
            && lhs.stacksDuration == rhs.stacksDuration
            && lhs.isCurrent == rhs.isCurrent
            && lhs.rating == rhs.rating
            && lhs.inRotation == rhs.inRotation
            && lhs.isDownloaded == rhs.isDownloaded
            && lhs.coverURL == rhs.coverURL
            && lhs.accentToken == rhs.accentToken
            && lhs.lightweight == rhs.lightweight
            && lhs.titleLineLimit == rhs.titleLineLimit
            && lhs.isPopular == rhs.isPopular
            && lhs.columns == rhs.columns
            && (lhs.trailing == nil) == (rhs.trailing == nil)
    }

    var body: some View {
        HStack(spacing: 12) {
            if let index {
                Text("\(index)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(isCurrent ? accent : DromeTheme.muted)
                    .frame(width: 22, alignment: .trailing)
                    // Apple Music-style popular star, just left of the number
                    // (an overlay, so the numbers stay lined up).
                    .overlay(alignment: .leading) {
                        if isPopular {
                            Image(systemName: "star.fill")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(accent)
                                .offset(x: -7)
                                .accessibilityLabel("Popular")
                        }
                    }
            } else {
                RemoteImage(url: coverURL)
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(song.title)
                        .font(DromeTheme.rowTitle)
                        .foregroundStyle(isCurrent ? accent : .white)
                        .lineLimit(titleLineLimit)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                        .layoutPriority(1)
                    // The columns have the stars themselves.
                    if columns == .off {
                        RatingBadge(rating: rating)
                    }
                    if inRotation {
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(DromeTheme.muted)
                    }
                    if isDownloaded {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(DromeTheme.muted)
                            .accessibilityLabel("Downloaded")
                    }
                }
                if columns <= .compact {
                    Text(subtitleLine)
                        .font(.subheadline)
                        .foregroundStyle(DromeTheme.muted)
                        .lineLimit(titleLineLimit)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                }
                if stacksDuration, trailing == nil {
                    Text(song.durationText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(DromeTheme.muted)
                        .lineLimit(1)
                }
                if let footnote, !footnote.isEmpty {
                    Text(footnote)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(DromeTheme.muted)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            if columns >= .artist {
                Text(song.displayArtist)
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(1)
                    .frame(width: WideSongColumns.artistWidth, alignment: .leading)
            }
            if columns == .full, showAlbum {
                Text(song.album ?? "")
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(1)
                    .frame(width: WideSongColumns.albumWidth, alignment: .leading)
            }

            if let trailing {
                trailing
            } else if columns != .off {
                // Rating and Time sit beside the row (SongRow), outside its tap area.
                EmptyView()
            } else if !stacksDuration {
                Text(song.durationText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(1)
            }
        }
    }

    private var subtitleLine: String {
        var parts: [String] = []
        let artist = song.displayArtist.trimmingCharacters(in: .whitespaces)
        if !artist.isEmpty { parts.append(artist) }
        if showAlbum, let album = song.album?.trimmingCharacters(in: .whitespaces), !album.isEmpty {
            parts.append(album)
        }
        return parts.joined(separator: " · ")
    }
}

private struct ConditionalSongSwipe: ViewModifier {
    let enabled: Bool
    let song: Song
    var onRemoveFromPlaylist: (() -> Void)? = nil

    func body(content: Content) -> some View {
        if enabled {
            content.songSwipeActions(for: song, onRemoveFromPlaylist: onRemoveFromPlaylist)
        } else {
            content
        }
    }
}
