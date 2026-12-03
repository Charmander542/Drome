import SwiftUI

/// Auto collections driven by Subsonic ratings (not server playlists).
enum RatedCollection: String, CaseIterable, Identifiable {
    case fiveStars = "5 Stars"
    case fourPlus = "4 Stars & Up"
    case topAlbums = "Top Rated Albums"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .fiveStars: return "star.fill"
        case .fourPlus: return "star.leadinghalf.filled"
        case .topAlbums: return "rectangle.stack.fill"
        }
    }

    var subtitle: String {
        switch self {
        case .fiveStars: return "Your absolute favorites"
        case .fourPlus: return "Highly rated tracks"
        case .topAlbums: return "Albums ranked by your ratings"
        }
    }

    var accent: Color {
        switch self {
        case .fiveStars, .fourPlus: return .yellow
        case .topAlbums: return DromeTheme.accent
        }
    }

    /// Modes offered by the Top Rated playlist switcher.
    static var songModes: [RatedCollection] { [.fourPlus, .fiveStars] }
}

struct RatedLibraryView: View {
    var body: some View {
        List {
            Section {
                Text("Auto playlists from your ratings. They update as you rate tracks.")
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
                    .listRowBackground(DromeTheme.background)
            }

            Section {
                ForEach(RatedCollection.allCases) { collection in
                    NavigationLink {
                        RatedCollectionDetailView(collection: collection)
                    } label: {
                        HStack(spacing: 14) {
                            ZStack {
                                RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous)
                                    .fill(collection.accent.opacity(0.22))
                                Image(systemName: collection.systemImage)
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(collection.accent)
                            }
                            .frame(width: 52, height: 52)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(collection.rawValue)
                                    .font(DromeTheme.rowTitle)
                                    .foregroundStyle(.white)
                                Text(collection.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(DromeTheme.muted)
                            }
                        }
                    }
                    .listRowBackground(DromeTheme.background)
                }
            }
        }
        .listStyle(.plain)
        .scrollIndicators(.hidden)
        .scrollContentBackground(.hidden)
        .background(DromeTheme.background)
    }
}

struct RatedCollectionDetailView: View {
    let collection: RatedCollection
    /// When true, show a 4★ / 5★ switcher (Top Rated playlist entry).
    var allowsModeSwitch: Bool = false

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var ratings: RatingsStore
    @EnvironmentObject private var downloads: DownloadManager

    @State private var activeCollection: RatedCollection
    @State private var songs: [Song] = []
    @State private var albums: [Album] = []
    @State private var isLoading = true
    @State private var error: String?
    @State private var isRefreshing = false
    /// Spinner straight away on tap; songs are looked up before their
    /// download records appear.
    @State private var downloadRequested = false

    init(collection: RatedCollection, allowsModeSwitch: Bool = false) {
        self.collection = collection
        self.allowsModeSwitch = allowsModeSwitch
        _activeCollection = State(initialValue: collection)
    }

    var body: some View {
        Group {
            if isLoading && songs.isEmpty && albums.isEmpty {
                LoadingStateView()
            } else if let error, songs.isEmpty && albums.isEmpty {
                ErrorStateView(message: error) { Task { await load(forceDiscover: true) } }
            } else if activeCollection == .topAlbums {
                albumsContent
            } else {
                songsContent
            }
        }
        .navigationTitle(allowsModeSwitch ? "Top Rated" : activeCollection.rawValue)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if activeCollection != .topAlbums, !songs.isEmpty {
                ToolbarItem(placement: .topBarTrailing) { downloadButton }
            }
        }
        .task {
            await load(forceDiscover: false)
        }
        .onChange(of: ratings.revision) { _, _ in
            applyLocalCache()
        }
        .onChange(of: activeCollection) { _, _ in
            applyLocalCache()
            Task { await load(forceDiscover: false) }
        }
        .refreshable { await load(forceDiscover: true) }
    }

    private var songsContent: some View {
        Group {
            if songs.isEmpty && !isLoading {
                EmptyStateView(
                    title: "Nothing here yet",
                    systemImage: activeCollection.systemImage,
                    message: emptyMessage
                )
            } else {
                List {
                    Section {
                        ratedHeader
                            .listRowBackground(Color.clear)
                            .listRowInsets(DromeTheme.DetailInsets.header)
                            .dromeHideListSeparators()

                        if allowsModeSwitch {
                            modeSwitcher
                                .listRowBackground(Color.clear)
                                .listRowInsets(DromeTheme.DetailInsets.actions)
                                .dromeHideListSeparators()
                        }

                        LibraryPlayShuffleRow(
                            canPlay: !songs.isEmpty,
                            usesCapsule: true,
                            onPlay: {
                                player.play(
                                    songs, startAt: 0,
                                    context: PlaybackContext(
                                        label: activeCollection.rawValue, kind: .mix))
                            },
                            onShuffle: {
                                player.playShuffled(
                                    songs,
                                    context: PlaybackContext(
                                        label: activeCollection.rawValue, kind: .mix))
                            }
                        )
                        .listRowBackground(Color.clear)
                        .listRowInsets(DromeTheme.DetailInsets.actions)
                        .dromeHideListSeparators()
                    }
                    .listSectionSeparator(.hidden)

                    Section {
                        ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                            SongRow(song: song, showAlbum: true) {
                                player.play(
                                    songs, startAt: index,
                                    context: PlaybackContext(
                                        label: activeCollection.rawValue, kind: .mix))
                            }
                            .listRowBackground(Color.clear)
                            .listRowInsets(DromeTheme.DetailInsets.songRow)
                            .dromeHideListSeparators()
                        }
                    }
                    .listSectionSeparator(.hidden)
                }
                .listStyle(.plain)
                .listSectionSpacing(0)
                .scrollContentBackground(.hidden)
                .overlay(alignment: .top) {
                    if isRefreshing {
                        ProgressView()
                            .padding(8)
                    }
                }
            }
        }
    }

    private var ratedHeader: some View {
        VStack(spacing: DromeTheme.Space.rail) {
            ZStack {
                RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.95, green: 0.62, blue: 0.12),
                                Color(red: 0.72, green: 0.28, blue: 0.08),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing))
                Image(systemName: activeCollection.systemImage)
                    .font(.system(size: 64, weight: .bold))
                    .foregroundStyle(.white.opacity(0.95))
                    .shadow(color: .black.opacity(0.3), radius: 8, y: 2)
            }
            .frame(width: 180, height: 180)
            .shadow(color: .black.opacity(0.25), radius: 12, y: 6)

            Text(activeCollection.rawValue)
                .font(.title2.bold())
                .foregroundStyle(.white)
            Text(Playlist.metaLabel(
                songCount: songs.count,
                duration: songs.compactMap(\.duration).reduce(0, +)))
                .font(.subheadline)
                .foregroundStyle(DromeTheme.muted)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
    }

    /// Save every song in this list for offline. Filled once they all are.
    @ViewBuilder
    private var downloadButton: some View {
        let ids = songs.map(\.id)
        let wanted = Set(ids)
        // `records` is published on DownloadManager (live progress lives in a
        // separate store this page doesn't observe).
        let busy = downloadRequested || downloads.records.contains {
            wanted.contains($0.songId) && ($0.state == "queued" || $0.state == "downloading")
        }
        if downloads.isPlaylistFullyDownloaded(songIds: ids) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(DromeTheme.accent)
                .accessibilityLabel("Downloaded")
                .accessibilityIdentifier("drome.rated.downloaded")
        } else if busy {
            // Tap to stop: cancels what's left of this list; finished songs stay.
            Button {
                downloadRequested = false
                downloads.cancel(songIds: ids)
            } label: {
                ZStack {
                    ProgressView()
                    Image(systemName: "stop.fill")
                        .font(.system(size: 7, weight: .bold))
                }
            }
            .accessibilityLabel("Downloading. Stop")
            .accessibilityIdentifier("drome.rated.download.stop")
        } else {
            Button {
                downloads.download(songs)
                downloadRequested = true
                Task {
                    try? await Task.sleep(for: .seconds(4))
                    downloadRequested = false
                }
            } label: {
                Image(systemName: "arrow.down.circle")
            }
            .accessibilityLabel("Download \(songs.count) songs")
            .accessibilityIdentifier("drome.rated.download")
        }
    }

    private var modeSwitcher: some View {
        HStack(spacing: 0) {
            ForEach(RatedCollection.songModes) { mode in
                let selected = activeCollection == mode
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                        activeCollection = mode
                    }
                } label: {
                    Text(mode == .fiveStars ? "5★" : "4★ & Up")
                        .font(.subheadline.weight(selected ? .bold : .semibold))
                        .foregroundStyle(selected ? Color.black : Color.white.opacity(0.78))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(
                            selected ? Color.yellow : Color.clear,
                            in: Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mode.rawValue)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(4)
        .background(DromeTheme.elevated2, in: Capsule(style: .continuous))
    }

    private var albumsContent: some View {
        Group {
            if albums.isEmpty {
                EmptyStateView(
                    title: "No rated albums yet",
                    systemImage: "rectangle.stack",
                    message: "Rate albums or tracks and they’ll show up here."
                )
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 14)], spacing: 18) {
                        ForEach(albums) { album in
                            AlbumCard(album: album)
                        }
                    }
                    .padding(16)
                }
            }
        }
    }

    private var emptyMessage: String {
        switch activeCollection {
        case .fiveStars: return "Give tracks five stars on the Now Playing screen."
        case .fourPlus: return "Rate tracks 4 or 5 stars to fill this list."
        case .topAlbums: return "Rate the album itself (not just its tracks) to see it here."
        }
    }

    private func load(forceDiscover: Bool) async {
        error = nil

        if activeCollection == .topAlbums {
            isLoading = albums.isEmpty
            defer { isLoading = false }
            do {
                let remote = try await session.client.albumList(type: .highest, size: 100)
                // Only albums that themselves have a star rating — not ones
                // where only individual tracks were rated.
                albums = remote
                    .filter { ($0.userRating ?? 0) > 0 }
                    .sorted {
                        let r0 = $0.userRating ?? 0
                        let r1 = $1.userRating ?? 0
                        if r0 != r1 { return r0 > r1 }
                        return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                    }
                songs = []
            } catch {
                self.error = error.localizedDescription
            }
            return
        }

        applyLocalCache()
        isLoading = songs.isEmpty
        defer { isLoading = false }

        if forceDiscover || songs.isEmpty {
            isRefreshing = true
            defer { isRefreshing = false }
            await ratings.discoverFromServer()
            applyLocalCache()
        } else {
            // Local cache can outlive a Navidrome reimport — heal dead ids so
            // 5★ rows don't keep a stream-404 ghost next to the live file.
            await ratings.healDeadRatings()
            applyLocalCache()
        }
    }

    private func applyLocalCache() {
        switch activeCollection {
        case .fiveStars:
            songs = ratings.cachedSongs(minRating: 5)
            albums = []
        case .fourPlus:
            songs = ratings.cachedSongs(minRating: 4)
            albums = []
        case .topAlbums:
            albums = []
            songs = []
        }
    }
}
