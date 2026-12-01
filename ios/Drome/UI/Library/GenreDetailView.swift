import SwiftUI

/// Genre playlist page — Aura Mix / Radio chrome: editorial genre cover, Play / Shuffle,
/// Save as Playlist, Instant Mix (radio), then songs and albums.
struct GenreDetailView: View {
    let genre: NormalizedGenre

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var ratings: RatingsStore

    @State private var albums: [Album] = []
    @State private var songs: [Song] = []
    @State private var error: String?
    @State private var isLoading = true
    @State private var isSaving = false
    @State private var saved = false
    @State private var statusMessage: String?
    @State private var mixBusy = false
    @State private var visibleSongCount = ProgressiveSongReveal.initial

    /// Synthetic mix so `EditorialMixCover` uses the genre Archivo / duotone template.
    private var coverMix: DailyMix {
        DailyMix(
            id: "mfy.genre.\(genre.displayName)",
            index: 0,
            title: genre.displayName,
            subtitle: String(localized: "Genre"),
            colors: [],
            coverArtIds: albums.prefix(4).compactMap { $0.coverArt ?? $0.id },
            songs: songs)
    }

    private var canPlay: Bool { !songs.isEmpty && !isLoading }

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
        // Title lives on the editorial cover — keep the nav bar clear like Aura mixes.
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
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

                // Aura radio / mix secondary actions under Play · Shuffle.
                HStack(spacing: 12) {
                    Button {
                        Task { await saveAsPlaylist() }
                    } label: {
                        HStack {
                            Text(saved ? "Saved to Playlists" : "Save as Playlist")
                            Spacer()
                            if isSaving {
                                ProgressView()
                            } else if saved {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(DromeTheme.muted)
                            }
                        }
                        .font(DromeTheme.rowTitle)
                        .foregroundStyle(saved ? DromeTheme.muted : DromeTheme.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(songs.isEmpty || isSaving || saved)

                    Button {
                        Task { await startGenreRadio() }
                    } label: {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .font(.title3)
                            .foregroundStyle(.white)
                            .frame(width: 50, height: 40)
                            .background(
                                DromeTheme.elevated2,
                                in: RoundedRectangle(
                                    cornerRadius: DromeTheme.Radius.md, style: .continuous))
                    }
                    .buttonStyle(.borderless)
                    .disabled(!canPlay || mixBusy)
                    .accessibilityLabel(mixBusy ? "Starting radio" : "Start genre radio")
                }
                .listRowBackground(DromeTheme.elevated)
                .dromeHideListSeparators()

                if let statusMessage {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(DromeTheme.muted)
                        .listRowBackground(Color.clear)
                        .dromeHideListSeparators()
                }
            }
            .listSectionSeparator(.hidden)

            if !songs.isEmpty {
                Section {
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
                } header: {
                    Text("Songs")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DromeTheme.muted)
                        .textCase(nil)
                }
                .listSectionSeparator(.hidden)
            }

            if !albums.isEmpty {
                Section {
                    ForEach(albums) { album in
                        AlbumMediaRow(album: album, coverSize: 48)
                            .listRowBackground(Color.clear)
                            .dromeHideListSeparators()
                    }
                } header: {
                    Text("Albums")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DromeTheme.muted)
                        .textCase(nil)
                }
                .listSectionSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .listSectionSpacing(0)
        .scrollContentBackground(.hidden)
        .scrollIndicators(.hidden)
        .background(pageCanvas)
        .accessibilityIdentifier("drome.genre.screen")
    }

    private var header: some View {
        VStack(spacing: DromeTheme.Space.rail) {
            EditorialMixCover(
                mix: coverMix,
                size: 200,
                cornerRadius: DromeTheme.Radius.md,
                artworkURL: { session.artworkURL(id: $0, size: 800) })
                .shadow(color: .black.opacity(0.25), radius: 12, y: 6)

            // Cover already prints the genre name — keep a light kicker only.
            Text(String(localized: "Genre"))
                .font(.subheadline)
                .foregroundStyle(DromeTheme.muted)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
    }

    @ViewBuilder
    private var pageCanvas: some View {
        let spec = MixCoverSpec(coverMix, artworkURL: { session.artworkURL(id: $0, size: 300) })
        if let art = MixCoverArt.cached(spec) {
            TintedCanvas(tint: PageTint.tone(spec.accent(art)), height: 440)
        } else if let palette = GeneratedCoverView.previewPalette(
            for: .genre(genre.displayName)).first {
            TintedCanvas(tint: PageTint.tone(UIColor(palette)), height: 440)
        } else {
            TintedCanvas(tint: nil)
        }
    }

    private func startGenreRadio() async {
        guard !mixBusy, let seed = songs.first else { return }
        mixBusy = true
        defer { mixBusy = false }
        let mixed = await InstantMix.songs(from: seed, client: session.client)
        guard !mixed.isEmpty else { return }
        player.play(
            mixed, startAt: 0,
            context: PlaybackContext(
                label: "Radio · \(genre.displayName)", kind: .mix))
        NowPlayingPresenter.open()
    }

    private func saveAsPlaylist() async {
        guard !isSaving, !songs.isEmpty else { return }
        isSaving = true
        defer { isSaving = false }
        let name = genre.displayName
        let ids = songs.map(\.id)
        do {
            let existing = try await session.client.playlists()
            if let match = existing.first(where: { $0.name == name }) {
                try await session.client.replacePlaylist(id: match.id, name: name, songIds: ids)
            } else {
                _ = try await session.client.createPlaylist(name: name, songIds: ids)
            }
            saved = true
            statusMessage = "Saved “\(name)” to your playlists"
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    private func load() async {
        isLoading = true
        error = nil
        saved = false
        statusMessage = nil
        defer { isLoading = false }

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
}
