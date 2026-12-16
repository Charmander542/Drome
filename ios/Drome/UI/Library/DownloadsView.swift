import SwiftUI

/// A downloaded audiobook: its saved parts, in book order.
private struct DownloadedBook: Identifiable {
    var book: Audiobook
    var parts: [Song]
    var bytes: Int64

    var id: String { book.id }
}

/// Search results over downloads, each list best match first.
private struct DownloadHits: Equatable {
    var songIDs: [String] = []
    var bookIDs: [String] = []
    var episodeKeys: [String] = []

    var isEmpty: Bool { songIDs.isEmpty && bookIDs.isEmpty && episodeKeys.isEmpty }

    struct Row: Sendable {
        var id: String
        var primary: String
        var secondary: String?
        var tertiary: String?
    }

    /// Runs off the main actor: tokenizing thousands of songs per keystroke
    /// would hitch typing.
    static func compute(query: String, songs: [Row], books: [Row], episodes: [Row]) -> DownloadHits {
        func entries(_ rows: [Row]) -> [DownloadSearch.Entry<String>] {
            rows.map {
                DownloadSearch.Entry(id: $0.id, fields: [
                    DownloadSearch.Field($0.primary, weight: 1),
                    DownloadSearch.Field($0.secondary, weight: 0.85),
                    DownloadSearch.Field($0.tertiary, weight: 0.7),
                ])
            }
        }
        return DownloadHits(
            songIDs: DownloadSearch.rank(entries(songs), query: query),
            bookIDs: DownloadSearch.rank(entries(books), query: query),
            episodeKeys: DownloadSearch.rank(entries(episodes), query: query))
    }
}

struct DownloadsView: View {
    var isOfflineMode: Bool = false

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var audiobooks: AudiobookLibrary
    @EnvironmentObject private var podcastDownloads: PodcastDownloadManager
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.miniPlayerClearance) private var miniPlayerClearance

    @State private var isEditing = false
    /// Music only — book parts are listed (and played) as books.
    @State private var downloadedSongs: [Song] = []
    @State private var books: [DownloadedBook] = []
    @State private var active: [DownloadRecord] = []
    @State private var showDeleteConfirmation = false
    @State private var query = ""
    /// nil until the first search finishes (and whenever the field is empty).
    @State private var hits: DownloadHits?
    /// Bumped when the lists change so an open search re-runs.
    @State private var listRevision = 0

    private var playbackContext: PlaybackContext {
        PlaybackContext(label: isOfflineMode ? "Offline Library" : "Downloaded", kind: .mix)
    }

    private var episodes: [PodcastDownload] { podcastDownloads.downloaded }

    private var hasDownloads: Bool {
        !downloadedSongs.isEmpty || !books.isEmpty || !episodes.isEmpty
    }

    private var canEdit: Bool {
        !isOfflineMode && hasDownloads
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool { !trimmedQuery.isEmpty }

    var body: some View {
        List {
            if isSearching {
                searchResults
            } else {
                headerSection
                inProgressSection
                booksSection(books)
                episodesSection(episodes)
                songsSection(downloadedSongs, showHeader: !books.isEmpty || !episodes.isEmpty)
            }
        }
        .listStyle(.plain)
        .listSectionSpacing(0)
        .scrollIndicators(.hidden)
        .scrollContentBackground(.hidden)
        // iOS 17+. The margin is the mini player's measured height, so the
        // last AX5 row (~250pt) can scroll fully above the bar. Default
        // size already clears through the navigation inset; repeating the
        // margin there would open a second gap under the last row.
        .contentMargins(
            .bottom,
            dynamicTypeSize.isAccessibilitySize ? miniPlayerClearance : 0,
            for: .scrollContent)
        .background(DromeTheme.background)
        .searchable(
            text: $query,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "Search downloads")
        .autocorrectionDisabled()
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .dromeDetailNavigationBackdrop()
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            if canEdit {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(isEditing ? "Done" : "Edit") {
                        // No withAnimation — animating every row’s trailing trash froze large libraries.
                        isEditing.toggle()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .onAppear { refreshLists() }
        .onChange(of: downloads.downloadedCount) { _, _ in refreshLists() }
        .onChange(of: downloads.records.count) { _, _ in refreshLists() }
        .onChange(of: audiobooks.books.count) { _, _ in refreshLists() }
        .onChange(of: podcastDownloads.items.count) { _, _ in listRevision &+= 1 }
        .onChange(of: hasDownloads) { _, has in
            if !has { isEditing = false }
        }
        .task(id: SearchKey(query: trimmedQuery, revision: listRevision)) {
            await runSearch()
        }
        .alert("Delete all downloads?", isPresented: $showDeleteConfirmation) {
            Button("Delete", role: .destructive) {
                downloads.removeAll()
                podcastDownloads.removeAll()
                isEditing = false
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This can't be undone. All downloaded songs, books and podcast episodes will be deleted.")
        }
        .accessibilityIdentifier("drome.downloads.screen")
    }

    // MARK: Sections

    @ViewBuilder
    private var headerSection: some View {
        Section {
            downloadsHero
                .listRowBackground(Color.clear)
                .listRowInsets(DromeTheme.DetailInsets.header)
                .dromeHideListSeparators()

            LibraryPlayShuffleRow(
                canPlay: !downloadedSongs.isEmpty,
                usesCapsule: true,
                onPlay: {
                    player.play(downloadedSongs, startAt: 0, context: playbackContext)
                },
                onShuffle: {
                    player.playShuffled(downloadedSongs, context: playbackContext)
                }
            )
            .listRowBackground(Color.clear)
            .listRowInsets(DromeTheme.DetailInsets.actions)
            .dromeHideListSeparators()

            if isEditing, canEdit {
                Button(role: .destructive) {
                    showDeleteConfirmation = true
                } label: {
                    Label("Delete All Downloads", systemImage: "trash")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(
                            Color.red.opacity(0.18),
                            in: Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .listRowBackground(Color.clear)
                .listRowInsets(DromeTheme.DetailInsets.actions)
                .dromeHideListSeparators()
            }
        }
        .listSectionSeparator(.hidden)
    }

    @ViewBuilder
    private var inProgressSection: some View {
        let unfinishedEpisodes = podcastDownloads.unfinished
        if !active.isEmpty || !unfinishedEpisodes.isEmpty {
            Section {
                ForEach(active, id: \.songId) { record in
                    ActiveDownloadRow(record: record, progress: downloads.liveProgress) {
                        downloads.cancel(songId: record.songId)
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(DromeTheme.DetailInsets.songRow)
                    .dromeHideListSeparators()
                }
                ForEach(unfinishedEpisodes) { item in
                    UnfinishedEpisodeRow(item: item)
                        .listRowBackground(Color.clear)
                        .listRowInsets(DromeTheme.DetailInsets.songRow)
                        .dromeHideListSeparators()
                }
            } header: {
                sectionHeader("In progress")
            }
            .listSectionSeparator(.hidden)
        }
    }

    @ViewBuilder
    private func booksSection(_ items: [DownloadedBook]) -> some View {
        if !items.isEmpty {
            Section {
                ForEach(items) { item in
                    DownloadedBookRow(
                        item: item,
                        coverURL: item.parts.first.flatMap { session.artworkURL(for: $0, size: 200) },
                        trailing: isEditing && canEdit ? AnyView(deleteButton { removeBook(item) }) : nil)
                        .id("\(item.id)-edit-\(isEditing)")
                        .listRowBackground(Color.clear)
                        .listRowInsets(DromeTheme.DetailInsets.songRow)
                        .dromeHideListSeparators()
                }
            } header: {
                sectionHeader("Books")
            }
            .listSectionSeparator(.hidden)
        }
    }

    @ViewBuilder
    private func episodesSection(_ items: [PodcastDownload]) -> some View {
        if !items.isEmpty {
            Section {
                ForEach(items) { item in
                    DownloadedEpisodeRow(
                        item: item,
                        trailing: isEditing && canEdit
                            ? AnyView(deleteButton { podcastDownloads.remove(key: item.key) })
                            : nil)
                        .id("\(item.id)-edit-\(isEditing)")
                        .listRowBackground(Color.clear)
                        .listRowInsets(DromeTheme.DetailInsets.songRow)
                        .dromeHideListSeparators()
                }
            } header: {
                sectionHeader("Podcasts")
            }
            .listSectionSeparator(.hidden)
        }
    }

    @ViewBuilder
    private func songsSection(_ songs: [Song], showHeader: Bool) -> some View {
        Section {
            if songs.isEmpty, !hasDownloads {
                EmptyStateView(
                    title: isOfflineMode ? "No downloads available" : "No downloads yet",
                    systemImage: "arrow.down.circle",
                    message: isOfflineMode
                        ? "Connect to your server, then download albums, books or podcast episodes for offline listening."
                        : "Download albums, playlists, books or podcast episodes for offline listening.")
                    .listRowBackground(Color.clear)
                    .dromeHideListSeparators()
            } else {
                ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                    SongRow(
                        song: song,
                        showAlbum: true,
                        trailing: isEditing && canEdit
                            ? AnyView(deleteButton { downloads.remove(songId: song.id) })
                            : nil,
                        onPlay: {
                            player.play(songs, startAt: index, context: playbackContext)
                        }
                    )
                    // Include edit state so rows refresh without animating the whole List.
                    .id("\(song.id)-edit-\(isEditing)")
                    .listRowBackground(Color.clear)
                    .listRowInsets(DromeTheme.DetailInsets.songRow)
                    .dromeHideListSeparators()
                }
            }
        } header: {
            if showHeader, !songs.isEmpty {
                sectionHeader("Songs")
            }
        }
        .listSectionSeparator(.hidden)
    }

    @ViewBuilder
    private var searchResults: some View {
        if let hits {
            if hits.isEmpty {
                Section {
                    EmptyStateView(
                        title: "No matches",
                        systemImage: "magnifyingglass",
                        message: "Nothing downloaded matches “\(trimmedQuery)”.")
                        .listRowBackground(Color.clear)
                        .dromeHideListSeparators()
                }
                .listSectionSeparator(.hidden)
            } else {
                let bookByID = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                let episodeByKey = Dictionary(episodes.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
                let songByID = Dictionary(downloadedSongs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                let matchedBooks = hits.bookIDs.compactMap { bookByID[$0] }
                let matchedEpisodes = hits.episodeKeys.compactMap { episodeByKey[$0] }
                let matchedSongs = hits.songIDs.compactMap { songByID[$0] }
                booksSection(matchedBooks)
                episodesSection(matchedEpisodes)
                songsSection(matchedSongs, showHeader: true)
            }
        } else {
            Section {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                    .listRowBackground(Color.clear)
                    .dromeHideListSeparators()
            }
            .listSectionSeparator(.hidden)
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(DromeTheme.muted)
            .textCase(nil)
    }

    // MARK: Hero

    private var downloadsHero: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                // AX5 on an 874pt phone: the player top is near y=594, so a
                // 180pt plate pushes Play under the bar and Shuffle off screen.
                // Cap the art and the title so both buttons are on screen.
                VStack(spacing: 8) {
                    downloadsHeroArt
                        .frame(width: 96, height: 96)
                    Text(isOfflineMode ? "Offline Library" : "Downloaded")
                        .font(.title3.bold())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .multilineTextAlignment(.center)
                    Text(headerSubtitle)
                        .font(.subheadline)
                        .foregroundStyle(DromeTheme.muted)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                }
                .padding(.top, 4)
            } else {
                VStack(spacing: DromeTheme.Space.rail) {
                    downloadsHeroArt
                        .frame(width: 180, height: 180)
                        .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
                    Text(isOfflineMode ? "Offline Library" : "Downloaded")
                        .font(.title2.bold())
                        .foregroundStyle(.white)
                    Text(headerSubtitle)
                        .font(.subheadline)
                        .foregroundStyle(DromeTheme.muted)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 12)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var downloadsHeroArt: some View {
        ZStack {
            RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.18, green: 0.55, blue: 0.92),
                            Color(red: 0.08, green: 0.22, blue: 0.48),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing))
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: dynamicTypeSize.isAccessibilitySize ? 36 : 64, weight: .bold))
                .foregroundStyle(.white.opacity(0.95))
                .shadow(color: .black.opacity(0.3), radius: 8, y: 2)
                .accessibilityLabel(isOfflineMode ? "Offline Library" : "Downloaded")
        }
    }

    private var headerSubtitle: String {
        let quality = PlaybackPreferences.downloadQuality.title
        guard hasDownloads else {
            return "New downloads · \(quality)"
        }
        var parts: [String] = []
        if !downloadedSongs.isEmpty { parts.append(Playlist.songCountLabel(downloadedSongs.count)) }
        if !books.isEmpty { parts.append(books.count == 1 ? "1 book" : "\(books.count) books") }
        if !episodes.isEmpty { parts.append(episodes.count == 1 ? "1 episode" : "\(episodes.count) episodes") }
        parts.append(Formatters.fileSize(downloads.totalBytesUsed + podcastDownloads.totalBytes))
        parts.append(quality)
        return parts.joined(separator: " · ")
    }

    // MARK: Actions

    private func deleteButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "trash")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.red.opacity(0.9))
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Delete download")
    }

    private func removeBook(_ item: DownloadedBook) {
        for part in item.parts {
            downloads.remove(songId: part.id)
        }
    }

    private struct SearchKey: Equatable {
        var query: String
        var revision: Int
    }

    private func runSearch() async {
        let text = trimmedQuery
        guard !text.isEmpty else {
            hits = nil
            return
        }
        // Let a burst of keystrokes settle before scoring.
        try? await Task.sleep(nanoseconds: 120_000_000)
        guard !Task.isCancelled else { return }
        let songRows = downloadedSongs.map {
            DownloadHits.Row(id: $0.id, primary: $0.title, secondary: $0.displayArtist, tertiary: $0.album)
        }
        let bookRows = books.map {
            DownloadHits.Row(id: $0.id, primary: $0.book.title, secondary: $0.book.author, tertiary: nil)
        }
        let episodeRows = episodes.map {
            DownloadHits.Row(id: $0.key, primary: $0.episode.title, secondary: $0.showTitle, tertiary: nil)
        }
        let result = await Task.detached(priority: .userInitiated) {
            DownloadHits.compute(query: text, songs: songRows, books: bookRows, episodes: episodeRows)
        }.value
        guard !Task.isCancelled else { return }
        hits = result
    }

    // MARK: Lists

    private func refreshLists() {
        let records = downloads.records
        active = records.filter {
            $0.state == "downloading" || $0.state == "queued" || $0.state == "failed"
        }

        let bookByID = Dictionary(audiobooks.books.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var music: [Song] = []
        var partsByBook: [String: [Song]] = [:]
        var bytesByBook: [String: Int64] = [:]
        var namesByBook: [String: (title: String, author: String)] = [:]
        for record in records where record.state == "done" {
            guard let song = song(from: record) else { continue }
            let albumID = record.albumId.isEmpty ? (song.albumId ?? "") : record.albumId
            let isBook = !albumID.isEmpty && (bookByID[albumID] != nil
                || song.albumId.map { bookByID[$0] != nil } == true
                || NonMusicCatalog.isBookGenre(song.genre ?? ""))
            guard isBook else {
                music.append(song)
                continue
            }
            partsByBook[albumID, default: []].append(song)
            bytesByBook[albumID, default: 0] += record.fileSize
            if namesByBook[albumID] == nil {
                namesByBook[albumID] = (record.albumName, record.artist)
            }
        }

        downloadedSongs = music.sorted {
            $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
        books = partsByBook.map { id, songs in
            let ordered = AudiobookLibrary.partOrder(songs)
            // Books the shelf hasn't listed (genre-tagged only) still play.
            let book = bookByID[id] ?? Audiobook(
                id: id,
                title: namesByBook[id]?.title.nilIfEmpty ?? ordered.first?.album ?? "Book",
                author: namesByBook[id]?.author.nilIfEmpty ?? ordered.first?.artist,
                coverArt: ordered.first?.coverArt,
                duration: ordered.reduce(0) { $0 + ($1.duration ?? 0) },
                partCount: nil)
            return DownloadedBook(book: book, parts: ordered, bytes: bytesByBook[id] ?? 0)
        }
        .sorted { $0.book.title.localizedStandardCompare($1.book.title) == .orderedAscending }
        listRevision &+= 1
    }

    private func song(from record: DownloadRecord) -> Song? {
        downloads.song(forDownloadedId: record.songId)
            ?? (try? JSONDecoder().decode(Song.self, from: Data(record.songJSON.utf8)))
    }
}

private extension String {
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// A downloaded book. Plays in the audiobook player (chapters, speed,
/// resume point), not as songs.
private struct DownloadedBookRow: View {
    let item: DownloadedBook
    let coverURL: URL?
    var trailing: AnyView?

    @EnvironmentObject private var library: AudiobookLibrary
    @EnvironmentObject private var player: AudiobookPlayer
    @Environment(\.dromeAccent) private var accent

    private var isCurrent: Bool { player.loaded?.book.id == item.book.id }

    var body: some View {
        Button {
            if isCurrent {
                player.playPause()
            } else {
                player.play(item.book)
            }
        } label: {
            HStack(spacing: 12) {
                RemoteImage(url: coverURL, placeholderSymbol: "book.closed.fill", holdImageWhileLoading: true)
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.book.title)
                        .font(DromeTheme.rowTitle)
                        .foregroundStyle(isCurrent ? accent : .white)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(DromeTheme.muted)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let trailing {
                    trailing
                } else if isCurrent, player.isLoading {
                    ProgressView()
                        .frame(width: 28, height: 28)
                } else {
                    Image(systemName: isCurrent && player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.title2)
                        .foregroundStyle(isCurrent ? accent : DromeTheme.muted)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("drome.downloads.book")
    }

    private var subtitle: String {
        var parts = [item.book.displayAuthor]
        let progress = library.progress(for: item.book)
        if let total = item.book.partCount, total > item.parts.count {
            parts.append("\(item.parts.count) of \(total) parts")
        } else if progress?.finished == true {
            parts.append("Finished")
        } else if let progress, progress.position > 30, progress.duration > 0 {
            parts.append(AudiobookFormat.remaining(progress.remaining))
        } else {
            let length = item.parts.reduce(0) { $0 + TimeInterval($1.duration ?? 0) }
            if length > 0 { parts.append(AudiobookFormat.length(length)) }
        }
        return parts.joined(separator: " · ")
    }
}

private struct ActiveDownloadRow: View {
    let record: DownloadRecord
    @ObservedObject var progress: DownloadProgressStore
    let onCancel: () -> Void

    /// Cached decoder to avoid allocation during render.
    private static let decoder = JSONDecoder()

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(DromeTheme.rowTitle)
                Text(record.state.capitalized)
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
            }
            Spacer()
            if let value = progress.values[record.songId] {
                ProgressView(value: value)
                    .frame(width: 60)
            }
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(DromeTheme.muted)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel download")
        }
    }

    private var title: String {
        (try? Self.decoder.decode(Song.self, from: Data(record.songJSON.utf8)))?.title
            ?? record.songId
    }
}
