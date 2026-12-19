import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Genre playlist page — same wash + rotated cover as the Search browse card,
/// centered capsule Play / Shuffle (Aura Rock rhythm), then songs and albums.
struct GenreDetailView: View {
    let genre: NormalizedGenre
    /// Browse-card wash so detail matches the tile that opened it.
    var wash: Color? = nil
    /// Same cover URL used on the Search browse tile.
    var artworkURL: URL? = nil

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var ratings: RatingsStore

    @State private var albums: [Album] = []
    @State private var songs: [Song] = []
    @State private var error: String?
    @State private var isLoading = true
    @State private var resolvedArtURL: URL?
    @State private var visibleSongCount = ProgressiveSongReveal.initial
    /// Nav title appears once the banner title has scrolled under the bar.
    @State private var showNavTitle = false
    /// The bar turns solid once the list starts sliding under it.
    @State private var barSolid = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var canPlay: Bool { !songs.isEmpty && !isLoading }

    private var cardWash: Color {
        wash ?? SearchBrowsePalette.wash(for: genre.id)
    }

    private var coverURL: URL? {
        artworkURL ?? resolvedArtURL
    }

    var body: some View {
        Group {
            if isLoading && albums.isEmpty && songs.isEmpty {
                LoadingStateView()
            } else if let error, albums.isEmpty && songs.isEmpty {
                ErrorStateView(message: error) { Task { await load() } }
            } else {
                content
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        // Solid in the genre's colour once scrolled, so rows don't show
        // through the bar; clear at rest, where the banner's wash already
        // fills it with the same colour.
        .toolbarBackground(barFill, for: .navigationBar)
        .toolbarBackground(barSolid || typeSize.isAccessibilitySize ? .visible : .hidden,
                           for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(genre.displayName)
                    .font(.headline)
                    .lineLimit(1)
                    .opacity(showNavTitle ? 1 : 0)
                    .accessibilityHidden(!showNavTitle)
            }
        }
        .task(id: genre.id) { await load() }
    }

    private var content: some View {
        let visible = Array(songs.prefix(visibleSongCount))

        return List {
            Section {
                header
                    .listRowBackground(Color.clear)
                    .listRowInsets(DromeTheme.DetailInsets.header)
                    .dromeHideListSeparators()

                LibraryPlayShuffleRow(
                    canPlay: canPlay,
                    songsReady: !isLoading || !songs.isEmpty,
                    usesCapsule: true,
                    onPlay: {
                        player.play(
                            songs, startAt: 0,
                            context: PlaybackContext(label: genre.displayName, kind: .genre))
                    },
                    onShuffle: {
                        player.playShuffled(
                            songs,
                            context: PlaybackContext(label: genre.displayName, kind: .genre))
                    }
                )
                .listRowBackground(Color.clear)
                .listRowInsets(DromeTheme.DetailInsets.actions)
                .dromeHideListSeparators()
            }
            .listSectionSeparator(.hidden)

            if !songs.isEmpty {
                Section {
                    sectionLabel("Songs")
                    ForEach(Array(visible.enumerated()), id: \.element.id) { _, song in
                        SongRow(song: song, showAlbum: true) {
                            let start = songs.firstIndex(where: { $0.id == song.id }) ?? 0
                            player.play(
                                songs, startAt: start,
                                context: PlaybackContext(label: genre.displayName, kind: .genre))
                        }
                        .listRowBackground(Color.clear)
                        .listRowInsets(DromeTheme.DetailInsets.songRow)
                        .dromeHideListSeparators()
                    }

                    if visibleSongCount < songs.count {
                        HStack {
                            Spacer()
                            ProgressView()
                                .padding(.vertical, 8)
                            Spacer()
                        }
                        .listRowBackground(Color.clear)
                        .dromeHideListSeparators()
                        .onAppear {
                            ProgressiveSongReveal.expand(
                                visibleCount: &visibleSongCount, total: songs.count)
                        }
                    }

                    ListSummaryRow(text: ListSummaryRow.text(
                        songCount: songs.count,
                        seconds: songs.compactMap(\.duration).reduce(0, +)))
                }
                .listSectionSeparator(.hidden)
            }

            if !albums.isEmpty {
                Section {
                    sectionLabel("Albums")
                    ForEach(albums) { album in
                        AlbumMediaRow(album: album, coverSize: 48)
                            .listRowBackground(Color.clear)
                            .dromeHideListSeparators()
                    }
                }
                .listSectionSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .listSectionSpacing(0)
        .scrollContentBackground(.hidden)
        .scrollIndicators(.hidden)
        .background(pageCanvas)
        .onScrollGeometryChange(for: Bool.self) { geo in
            geo.contentOffset.y + geo.contentInsets.top > 8
        } action: { _, solid in
            guard barSolid != solid else { return }
            withAnimation(.easeInOut(duration: 0.18)) { barSolid = solid }
        }
        .onScrollGeometryChange(for: Bool.self) { geo in
            geo.contentOffset.y > geo.contentInsets.top + 160
        } action: { _, shouldShow in
            guard showNavTitle != shouldShow else { return }
            withAnimation(.easeInOut(duration: 0.18)) {
                showNavTitle = shouldShow
            }
        }
        .accessibilityIdentifier("drome.genre.screen")
    }

    private var header: some View {
        VStack(spacing: DromeTheme.Space.rail) {
            // Match playlist hero footprint (200×200).
            SearchGenreTile(
                title: genre.displayName,
                artworkURL: coverURL,
                color: cardWash,
                height: 200,
                cornerRadius: DromeTheme.Radius.md,
                titleSize: 26
            )
            .frame(width: 200)
            .shadow(color: .black.opacity(0.25), radius: 12, y: 6)

            if !songs.isEmpty {
                Text("\(songs.count) songs")
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
    }

    /// The bar's fill: the banner wash's top colour, deepening a little
    /// toward its bottom edge.
    private var barFill: LinearGradient {
        let tone = Color(uiColor: PageTint.tone(UIColor(cardWash)))
        return LinearGradient(
            colors: [tone, tone.mix(with: DromeTheme.background, by: 0.25)],
            startPoint: .top, endPoint: .bottom)
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(DromeTheme.muted)
            .padding(.top, DromeTheme.Space.md)
            .listRowBackground(Color.clear)
            .listRowInsets(DromeTheme.DetailInsets.songRow)
            .dromeHideListSeparators()
    }

    private var pageCanvas: some View {
        TintedCanvas(tint: PageTint.tone(UIColor(cardWash)), height: 440)
    }

    /// Most songs a genre page holds (and queues) — keeps Play snappy on huge genres.
    private static let localSongLimit = 800

    private func load() async {
        isLoading = true
        error = nil
        defer { isLoading = false }

        // On-phone library first: instant, no server round-trip.
        let library = session.library
        let serverKey = session.account.serverKey
        let target = genre
        if let local = await Task.detached(priority: .userInitiated, operation: {
            GenreCatalog.localContents(target, library: library, serverKey: serverKey)
        }).value {
            applyLocal(local)
            return
        }

        let tags = Array((genre.rawTags.isEmpty ? [genre.displayName] : genre.rawTags).prefix(8))
        let client = session.client
        var albumByID: [String: Album] = [:]
        var songByID: [String: Song] = [:]
        var lastError: Error?

        // Bound concurrency — many raw tag aliases used to stampede the server.
        await withTaskGroup(of: (albums: [Album], songs: [Song], error: Error?).self) { group in
            var inFlight = 0
            var tagIterator = tags.makeIterator()

            func enqueueNext() {
                guard let tag = tagIterator.next() else { return }
                inFlight += 1
                group.addTask {
                    do {
                        async let a = client.albumList(type: .byGenre, size: 80, genre: tag)
                        async let s = client.songsByGenre(tag, count: 80)
                        let (albums, songs) = try await (a, s)
                        return (albums, songs, nil)
                    } catch {
                        return ([], [], error)
                    }
                }
            }

            func publish() async {
                let nextAlbums = albumByID.values.sorted {
                    $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
                let nextSongs = songByID.values.sorted {
                    $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
                }
                await MainActor.run {
                    albums = nextAlbums
                    songs = nextSongs
                    visibleSongCount = ProgressiveSongReveal.clampInitial(total: nextSongs.count)
                    if !nextSongs.isEmpty || !nextAlbums.isEmpty {
                        isLoading = false
                    }
                    // Match Search browse when we weren't handed a tile URL.
                    if artworkURL == nil, resolvedArtURL == nil,
                       let coverId = nextAlbums.first.flatMap({ $0.coverArt ?? $0.id }) {
                        resolvedArtURL = session.artworkURL(id: coverId, size: GenreCatalog.tileArtSize)
                    }
                    prefetchRowArt()
                }
            }

            for _ in 0..<min(3, tags.count) {
                enqueueNext()
            }
            while let result = await group.next() {
                inFlight -= 1
                for album in result.albums { albumByID[album.id] = album }
                for song in result.songs { songByID[song.id] = song }
                if let err = result.error { lastError = err }
                await publish()
                enqueueNext()
            }
        }

        await MainActor.run {
            ratings.ingest(songs)
            if albums.isEmpty && songs.isEmpty, let lastError {
                self.error = lastError.localizedDescription
            }
        }
    }

    private func applyLocal(_ local: (albums: [Album], songs: [Song])) {
        var picked = local.songs
        if picked.count > Self.localSongLimit {
            // Keep the ones you play; break ties stably so the page doesn't reshuffle.
            picked = Array(picked.sorted {
                let (a, b) = ($0.playCount ?? 0, $1.playCount ?? 0)
                return a != b ? a > b : $0.id < $1.id
            }.prefix(Self.localSongLimit))
        }
        let sortedSongs = picked.sorted {
            $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
        let sortedAlbums = local.albums.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        albums = sortedAlbums
        songs = sortedSongs
        visibleSongCount = ProgressiveSongReveal.clampInitial(total: sortedSongs.count)
        if artworkURL == nil, resolvedArtURL == nil,
           let coverId = sortedAlbums.first.flatMap({ $0.coverArt ?? $0.id }) {
            resolvedArtURL = session.artworkURL(id: coverId, size: GenreCatalog.tileArtSize)
        }
        prefetchRowArt()
        ratings.ingest(sortedSongs)
    }

    /// Warm the first screenfuls of row covers in the background lane. A
    /// genre's songs come from dozens of albums, so otherwise every row waits
    /// on its own cold cover as it scrolls in. Song and album rows ask for
    /// the same size, so a shared album cover loads once.
    private func prefetchRowArt() {
        var seen = Set<URL>()
        var urls: [URL] = []
        for song in songs.prefix(40) {
            if let url = session.artworkURL(for: song, size: 96), seen.insert(url).inserted {
                urls.append(url)
            }
        }
        for album in albums.prefix(16) {
            if let url = session.artworkURL(id: album.coverArt ?? album.id, size: 120),
               seen.insert(url).inserted {
                urls.append(url)
            }
        }
        ImageLoader.shared.prefetch(urls, limit: urls.count, priority: .utility)
    }
}
