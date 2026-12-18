import SwiftUI

enum LibraryPlayback {
    @MainActor
    static func play(album: Album, session: AppSession) {
        Task {
            if let full = try? await session.client.album(id: album.id), !full.songs.isEmpty {
                LibraryDetailCache.store(album: full)
                session.player.play(
                    full.songs, startAt: 0,
                    context: PlaybackContext(label: album.name, kind: .album(id: album.id)))
            }
        }
    }
}

struct AlbumCard: View {
    // Aura Home covers use a 12pt corner — keep Listening Club tokens.
    let album: Album
    @Environment(\.session) private var session
    @Environment(\.songNavigator) private var songNavigator

    var body: some View {
        // NavigationLink stacks on top of an already-pushed artist page.
        // `songNavigator.viewAlbum` shares one root `navigationDestination(item:)`
        // slot and replaces the artist — back then skips to the player / tab root.
        NavigationLink {
            AlbumDetailView(albumID: album.id, placeholder: album)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                RemoteImage(url: session?.artworkURL(id: album.coverArt ?? album.id, size: 300))
                    .aspectRatio(1, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
                HStack(spacing: 4) {
                    Text(album.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let rating = album.userRating, rating > 0 {
                        RatingBadge(rating: rating, size: 10)
                    }
                }
                Text(album.artist ?? "Unknown Artist")
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(1)
            }
            // A plain-style link only takes taps on what's drawn: the gap
            // under the cover and the space beside a short title missed.
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffectDisabled()
        .transaction { $0.animation = nil }
        .accessibilityHint("Opens the album")
        .contextMenu {
            if album.artist?.isEmpty == false {
                Button(action: openArtist) {
                    Label("View Artist", systemImage: "person.wave.2")
                }
            }
        }
    }

    private func openArtist() {
        if let id = album.artistId, !id.isEmpty {
            songNavigator?.viewArtist(id: id, name: album.artist ?? "")
            return
        }
        guard let session, let name = album.artist, !name.isEmpty else { return }
        Task { @MainActor in
            if let id = await SongArtistLinks.resolveArtistID(name: name, client: session.client) {
                songNavigator?.viewArtist(id: id, name: name)
            }
        }
    }
}

/// List/search album row: tap anywhere opens the album (List swallows nested Buttons).
struct AlbumMediaRow: View {
    let album: Album
    var subtitle: String? = nil
    var artistTappable: Bool = true
    var showsChevron: Bool = false
    var coverSize: CGFloat = 56
    var trailing: AnyView? = nil
    /// Extra work before navigation (e.g. remember a search hit).
    var onOpen: (() -> Void)? = nil

    @Environment(\.session) private var session
    @Environment(\.songNavigator) private var songNavigator
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var stacksTrailing: Bool {
        dynamicTypeSize.isAccessibilitySize && trailing != nil
    }

    var body: some View {
        HStack(spacing: 12) {
            RemoteImage(url: session?.artworkURL(id: album.coverArt ?? album.id, size: 120))
                .frame(width: coverSize, height: coverSize)
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(album.name)
                    .font(DromeTheme.rowTitle)
                    .foregroundStyle(.white)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(subtitle ?? album.artist ?? "Unknown Artist")
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                if stacksTrailing, let trailing {
                    trailing
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !stacksTrailing {
                Spacer(minLength: 0)
                if let trailing {
                    trailing
                } else if showsChevron {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DromeTheme.muted.opacity(0.6))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { openAlbum() })
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("View album \(album.name)")
        .accessibilityHint("Opens the album")
        .contextMenu { contextMenu }
    }

    @ViewBuilder
    private var contextMenu: some View {
        Button {
            guard let session else { return }
            LibraryPlayback.play(album: album, session: session)
        } label: {
            Label("Play", systemImage: "play.fill")
        }
        if artistTappable, album.artist?.isEmpty == false {
            Button(action: openArtist) {
                Label("View Artist", systemImage: "person.wave.2")
            }
        }
    }

    private func openAlbum() {
        onOpen?()
        songNavigator?.viewAlbum(album)
    }

    private func openArtist() {
        if let id = album.artistId, !id.isEmpty {
            songNavigator?.viewArtist(id: id, name: album.artist ?? "")
            return
        }
        guard let session, let name = album.artist, !name.isEmpty else { return }
        Task { @MainActor in
            if let id = await SongArtistLinks.resolveArtistID(name: name, client: session.client) {
                songNavigator?.viewArtist(id: id, name: name)
            }
        }
    }
}

struct HorizontalAlbumRail: View {
    /// Nil / empty hides the section title (Qobuz-style bare album strip).
    var title: String? = nil
    let albums: [Album]
    /// Optional year · type caption under each album (discography style).
    var showsReleaseMeta: Bool = false
    var cardWidth: CGFloat = 150
    /// When set, the section title becomes a chevron link to a longer list.
    var seeAllDestination: (() -> AnyView)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title, !title.isEmpty {
                if let seeAllDestination {
                    NavigationLink {
                        seeAllDestination()
                    } label: {
                        HomeSectionHeader(title: title, showsChevron: true)
                    }
                    .buttonStyle(.plain)
                } else {
                    HomeSectionHeader(title: title, showsChevron: false)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(albums) { album in
                        if showsReleaseMeta {
                            DiscographyAlbumCard(album: album)
                                .frame(width: cardWidth, alignment: .topLeading)
                        } else {
                            AlbumCard(album: album)
                                .frame(width: cardWidth, alignment: .topLeading)
                        }
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
            }
            .dromeIgnoreMiniPlayerScrollMargin()
        }
    }
}

/// Square cover + title + "Year · Album" caption for artist discography rails.
struct DiscographyAlbumCard: View {
    let album: Album
    @Environment(\.session) private var session

    private var meta: String {
        var parts: [String] = []
        if let year = album.year { parts.append(String(year)) }
        parts.append("Album")
        return parts.joined(separator: " · ")
    }

    var body: some View {
        // Same as AlbumCard — push via NavigationLink so artist → album → back
        // returns to the artist (not the Now Playing sheet / tab root).
        NavigationLink {
            AlbumDetailView(albumID: album.id, placeholder: album)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                RemoteImage(url: session?.artworkURL(id: album.coverArt ?? album.id, size: 300))
                    .aspectRatio(1, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
                Text(album.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(meta)
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .hoverEffectDisabled()
        .transaction { $0.animation = nil }
        .accessibilityHint("Opens the album")
    }
}

struct HorizontalArtistRail: View {
    let title: String
    let artists: [Artist]

    var body: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            Text(title)
                .font(DromeTheme.headlineFont)
                .padding(.horizontal, DromeTheme.Space.screen)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: DromeTheme.Space.lg) {
                    ForEach(artists) { artist in
                        // NavigationLink stacks correctly when already on an artist page
                        // (songNavigator.artistRoute would replace instead of push).
                        NavigationLink {
                            ArtistDetailView(artistID: artist.id, placeholderName: artist.name)
                        } label: {
                            VStack(spacing: 8) {
                                ArtistAvatar(
                                    artistId: artist.id,
                                    name: artist.name,
                                    size: 96,
                                    navidromeCoverArt: artist.coverArt,
                                    allowsSpotifyLookup: true)
                                Text(artist.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.center)
                                    .frame(width: 96)
                                Text("Artist")
                                    .font(.caption)
                                    .foregroundStyle(DromeTheme.muted)
                            }
                        }
                        .buttonStyle(.plain)
                        .hoverEffectDisabled()
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
            }
            .dromeIgnoreMiniPlayerScrollMargin()
        }
    }
}

struct PlaylistCard: View {
    let playlist: Playlist
    @Environment(\.session) private var session
    @EnvironmentObject private var downloads: DownloadManager

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            cover
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
            HStack(spacing: 4) {
                Text(playlist.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if downloads.isPlaylistFullyDownloaded(
                    playlistId: playlist.id,
                    expectedCount: playlist.songCount ?? 0)
                {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(DromeTheme.muted)
                }
            }
            Text(playlist.metaLabel)
                .font(.caption)
                .foregroundStyle(DromeTheme.muted)
                .lineLimit(1)
        }
        // The whole card answers its link, the gap under the cover included.
        .contentShape(Rectangle())
        .hoverEffectDisabled()
        .transaction { $0.animation = nil }
    }

    @ViewBuilder
    private var cover: some View {
        if let session {
            PlaylistArtwork(
                playlistID: playlist.id,
                coverArt: playlist.coverArt,
                session: session,
                size: PlaylistArtwork.requestSize)
        } else {
            Color(white: 0.16)
        }
    }
}

/// Playlist cover from Navidrome (`getCoverArt` on the playlist id).
/// Always hits the server image so custom uploads and mosaics load; never gates
/// on a local “remembered collage” flag that left Library/Home blank.
///
/// List rows, Home cards, and playlist detail must share one request size —
/// Navidrome mosaics at 96 vs 800 look like different covers when they swap.
struct PlaylistArtwork: View {
    /// Shared `getCoverArt` size for every playlist surface (list → open).
    static let requestSize = 400

    let playlistID: String
    var coverArt: String?
    let session: AppSession
    /// Request size — floored/clamped by `PlaybackPreferences` so remote never
    /// serves muddy thumbs. Prefer `requestSize` so open matches the row.
    var size: Int = PlaylistArtwork.requestSize
    var cacheBust: TimeInterval = 0
    var placeholderSymbol: String = "music.note.list"

    private var coverID: String {
        PlaylistCoverStore.serverCoverID(coverArt: coverArt, playlistID: playlistID)
    }

    private var url: URL? {
        session.artworkURL(id: coverID, size: size)
    }

    var body: some View {
        RemoteImage(
            url: url,
            placeholderSymbol: placeholderSymbol,
            holdImageWhileLoading: true)
            .id("\(playlistID)-\(Int(cacheBust))")
            .onAppear {
                guard let url else { return }
                ImageLoader.shared.clearFailed(for: url)
                // Kick the exact size immediately; preview paints from coverCache.
                ImageLoader.shared.prefetch([url], limit: 1, priority: .userInitiated)
            }
    }
}

/// Fills a square from 1–4 album covers with no empty mosaic tiles.
/// Kept for detail fallbacks; list/home prefer `PlaylistArtwork`.
struct PlaylistCoverCollage: View {
    let coverIDs: [String]
    let session: AppSession

    var body: some View {
        let ids = Array(coverIDs.prefix(4))
        GeometryReader { geo in
            let side = geo.size.width
            let half = side / 2
            switch ids.count {
            case 0:
                Color(white: 0.16)
            case 1:
                tile(ids[0], width: side, height: side)
            case 2:
                HStack(spacing: 0) {
                    tile(ids[0], width: half, height: side)
                    tile(ids[1], width: half, height: side)
                }
            case 3:
                HStack(spacing: 0) {
                    tile(ids[0], width: half, height: side)
                    VStack(spacing: 0) {
                        tile(ids[1], width: half, height: half)
                        tile(ids[2], width: half, height: half)
                    }
                }
            default:
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        tile(ids[0], width: half, height: half)
                        tile(ids[1], width: half, height: half)
                    }
                    HStack(spacing: 0) {
                        tile(ids[2], width: half, height: half)
                        tile(ids[3], width: half, height: half)
                    }
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }

    private func tile(_ id: String, width: CGFloat, height: CGFloat) -> some View {
        RemoteImage(
            url: session.artworkURL(id: id, size: 300),
            placeholderSymbol: "music.note")
            .frame(width: width, height: height)
            .clipped()
    }
}

struct HorizontalPlaylistRail: View {
    let title: String
    let playlists: [Playlist]
    var cardWidth: CGFloat = 150
    var showsSeeAll: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsSeeAll {
                NavigationLink {
                    PlaylistsFullListView(title: title, playlists: playlists)
                } label: {
                    HomeSectionHeader(title: title, showsChevron: true)
                }
                .buttonStyle(.plain)
            } else {
                HomeSectionHeader(title: title, showsChevron: false)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(playlists) { playlist in
                        NavigationLink {
                            PlaylistDetailView(playlistID: playlist.id, placeholder: playlist)
                        } label: {
                            PlaylistCard(playlist: playlist)
                                .frame(width: cardWidth)
                        }
                        .buttonStyle(.plain)
                        .hoverEffectDisabled()
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
            }
            .dromeIgnoreMiniPlayerScrollMargin()
        }
    }
}

struct SectionHeader: View {
    let title: String
    var subtitle: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(DromeTheme.headlineFont)
            if let subtitle {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DromeTheme.Space.screen)
    }
}

struct LoadingStateView: View {
    var message: String = "Loading…"

    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(message)
                .font(.subheadline)
                .foregroundStyle(DromeTheme.muted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ErrorStateView: View {
    let message: String
    /// When true (default), fills the parent so the error centers on full-screen
    /// placeholders. Pass false inside ScrollViews at accessibility sizes — a
    /// viewport-tall frame clips oversized Dynamic Type content.
    var expandsToFill: Bool = true
    var retry: (() -> Void)?

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(DromeTheme.muted)
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundStyle(DromeTheme.muted)
                .padding(.horizontal, 32)
            if let retry {
                Button("Try Again", action: retry)
                    .buttonStyle(.borderedProminent)
                    .tint(DromeTheme.accent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: expandsToFill ? .infinity : nil)
        .padding(.vertical, expandsToFill ? 0 : 24)
    }
}

struct EmptyStateView: View {
    let title: String
    var systemImage: String = "music.note"
    var message: String? = nil

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: systemImage)
        } description: {
            if let message {
                Text(message)
            }
        }
        .foregroundStyle(DromeTheme.muted)
    }
}

/// Scrollable empty chrome for accessibility sizes so oversized
/// `ContentUnavailableView` text stays reachable above the mini player.
struct ScrollableEmptyState<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            content()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
                .padding(.bottom, 24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Album / playlist action chrome (Aura-inspired, Drome colors)

/// Equal Play + Shuffle pills — Aura playlist header rhythm, DromeTheme ink.
struct LibraryPlayShuffleRow: View {
    var canPlay: Bool
    var songsReady: Bool = true
    /// Primary button title (e.g. "Start" for Nonstop).
    var playTitle: String = "Play"
    var playSystemImage: String = "play.fill"
    var showsShuffle: Bool = true
    /// Fully rounded ends (Aura genre / Rock page).
    var usesCapsule: Bool = false
    var onPlay: () -> Void
    var onShuffle: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: 10) {
                playButton
                if showsShuffle { shuffleButton }
            }
            .frame(maxWidth: .infinity)
        } else {
            HStack(spacing: DromeTheme.Space.md) {
                playButton
                if showsShuffle { shuffleButton }
            }
        }
    }

    private var playButton: some View {
        Button(action: onPlay) {
            Label(playTitle, systemImage: playSystemImage)
                .lineLimit(1)
                .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 0.6 : 0.8)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
                .foregroundStyle(.white)
                .background { pillBackground(DromeTheme.accent) }
        }
        .buttonStyle(.plain)
        .disabled(!canPlay)
    }

    private var shuffleButton: some View {
        Button(action: onShuffle) {
            Group {
                if songsReady {
                    Label("Shuffle", systemImage: "shuffle")
                } else {
                    ProgressView()
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 0.6 : 0.8)
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 11)
            .foregroundStyle(.white)
            .background { pillBackground(Color.white.opacity(0.12)) }
        }
        .buttonStyle(.plain)
        .disabled(!canPlay)
    }

    @ViewBuilder
    private func pillBackground(_ fill: Color) -> some View {
        if usesCapsule {
            Capsule(style: .continuous).fill(fill)
        } else {
            RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous).fill(fill)
        }
    }
}

/// Caps secondary album-action icons at accessibility sizes. Off at the default size.
private struct AlbumActionIconCap: ViewModifier {
    var enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.dynamicTypeSize(...DynamicTypeSize.accessibility2)
        } else {
            content
        }
    }
}

/// Album action strip: icon chips + wide Play (Aura album page layout).
struct LibraryAlbumActionRow: View {
    var canPlay: Bool
    var songsReady: Bool
    /// Songs the download chip tracks (progress ring + done badge).
    var songIDs: [String]
    var mixBusy: Bool
    var onShuffle: () -> Void
    var onPlay: () -> Void
    var onInstantMix: () -> Void
    var onDownload: () -> Void
    var onCancelDownload: () -> Void

    @State private var downloadRequested = false
    @State private var confirmCancel = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            // Full-width rows. Side by side, AX5 headline truncates to
            // "Pl…" / "S…" because Label ignores minimumScaleFactor.
            // Capped at AX1 so the pair stays above the mini player.
            VStack(spacing: 8) {
                labeledAction(
                    title: "Play",
                    systemImage: "play.fill",
                    fill: DromeTheme.accent,
                    showsProgress: !songsReady,
                    action: onPlay)
                labeledAction(
                    title: "Shuffle",
                    systemImage: "shuffle",
                    fill: DromeTheme.elevated2,
                    showsProgress: false,
                    action: onShuffle)
                HStack(spacing: 12) {
                    chip(
                        systemImage: "antenna.radiowaves.left.and.right",
                        label: mixBusy ? "Mixing" : "Instant Mix",
                        disabled: !canPlay || mixBusy,
                        flexible: true,
                        action: onInstantMix)
                    downloadChip(flexible: true)
                    Spacer(minLength: 0)
                }
            }
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .frame(maxWidth: .infinity)
        } else {
            HStack(spacing: 12) {
                chip(
                    systemImage: "shuffle",
                    label: "Shuffle",
                    disabled: !canPlay,
                    action: onShuffle)

                Button(action: onPlay) {
                    Group {
                        if songsReady {
                            Label("Play", systemImage: "play.fill")
                        } else {
                            ProgressView()
                        }
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background(DromeTheme.accent, in: RoundedRectangle(
                        cornerRadius: DromeTheme.Radius.md, style: .continuous))
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(!canPlay)

                chip(
                    systemImage: "antenna.radiowaves.left.and.right",
                    label: mixBusy ? "Mixing" : "Instant Mix",
                    disabled: !canPlay || mixBusy,
                    action: onInstantMix)

                downloadChip()
            }
        }
    }

    private func labeledAction(
        title: String,
        systemImage: String,
        fill: Color,
        showsProgress: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if showsProgress {
                    ProgressView()
                        .tint(.white)
                } else {
                    // Color on the glyphs themselves. A later
                    // `.foregroundStyle` after `background(_:in:)` was dropped
                    // when the list reused the cell, so Shuffle came back as
                    // an empty gray bar. minimumScaleFactor did the same by
                    // scaling the off-screen label down to nothing.
                    Image(systemName: systemImage)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(Color.white)
                        .accessibilityHidden(true)
                    Text(title)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .center)
            .padding(.vertical, 8)
            .padding(.horizontal, 12)
            .background {
                RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous)
                    .fill(fill)
            }
        }
        .buttonStyle(.plain)
        .disabled(!canPlay)
        .accessibilityLabel(title)
    }

    private func downloadChip(flexible: Bool = false) -> some View {
        CollectionDownloadObserver(songIDs: songIDs, requested: $downloadRequested) { phase in
            Button {
                switch phase {
                case .idle:
                    downloadRequested = true
                    onDownload()
                case .preparing, .downloading:
                    confirmCancel = true
                case .done:
                    break
                }
            } label: {
                DownloadProgressGlyph(phase: phase, size: flexible ? 28 : 22)
                    .frame(width: flexible ? nil : 50, height: flexible ? nil : 40)
                    .frame(minWidth: flexible ? 44 : nil, minHeight: flexible ? 44 : nil)
                    .padding(.horizontal, flexible ? 12 : 0)
                    .background(
                        DromeTheme.elevated2,
                        in: RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canPlay)
            .accessibilityLabel(downloadLabel(phase))
            .confirmationDialog("Stop downloading this album?", isPresented: $confirmCancel,
                                titleVisibility: .visible) {
                Button("Stop Download", role: .destructive) {
                    downloadRequested = false
                    onCancelDownload()
                }
                Button("Keep Downloading", role: .cancel) {}
            } message: {
                Text("Songs that already finished stay on your phone.")
            }
        }
    }

    private func downloadLabel(_ phase: CollectionDownloadPhase) -> String {
        switch phase {
        case .idle: "Download album"
        case .preparing: "Preparing download. Tap to stop."
        case .downloading(let f): "Downloading, \(Int(f * 100)) percent. Tap to stop."
        case .done: "Downloaded"
        }
    }

    private func chip(
        systemImage: String,
        label: String,
        disabled: Bool,
        accent: Bool = false,
        flexible: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.title3)
                .modifier(AlbumActionIconCap(enabled: flexible))
                .foregroundStyle(accent ? DromeTheme.accent : .white)
                .frame(width: flexible ? nil : 50, height: flexible ? nil : 40)
                .frame(minWidth: flexible ? 44 : nil, minHeight: flexible ? 44 : nil)
                .padding(.horizontal, flexible ? 12 : 0)
                .background(
                    DromeTheme.elevated2,
                    in: RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(label)
    }
}

// MARK: - Detail list / nav chrome

extension View {
    /// Kill List hairlines on album / playlist / mix detail rows.
    func dromeHideListSeparators() -> some View {
        self
            .listRowSeparator(.hidden)
            .listSectionSeparator(.hidden)
    }
}

/// Opaque nav bar matching `DromeTheme.background` with no bottom hairline.
/// Scoped to the pushed screen's `navigationItem` so Search / artist heroes stay intact.
#if os(macOS)
/// The Mac window toolbar is already opaque.
struct OpaqueDetailNavChrome: View {
    var body: some View { Color.clear.allowsHitTesting(false) }
}
#else
struct OpaqueDetailNavChrome: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async {
            Self.apply(from: uiView)
        }
    }

    @discardableResult
    private static func apply(from seed: UIView) -> Bool {
        var responder: UIView? = seed
        var host: UIViewController?
        while let current = responder {
            if let vc = current.next as? UIViewController {
                host = vc
                break
            }
            responder = current.superview
        }
        guard let host else { return false }
        let item = host.navigationItem
        let bg = UIColor(DromeTheme.background)
        let appearance = UINavigationBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = bg
        appearance.shadowColor = .clear
        appearance.titleTextAttributes = [.foregroundColor: UIColor.white]
        item.standardAppearance = appearance
        item.scrollEdgeAppearance = appearance
        item.compactAppearance = appearance
        return true
    }
}
#endif
