import SwiftUI

struct DownloadsView: View {
    var isOfflineMode: Bool = false

    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var player: PlayerEngine
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.miniPlayerClearance) private var miniPlayerClearance

    @State private var isEditing = false
    @State private var downloadedSongs: [Song] = []
    @State private var active: [DownloadRecord] = []
    @State private var showDeleteConfirmation = false

    private var playbackContext: PlaybackContext {
        PlaybackContext(label: isOfflineMode ? "Offline Library" : "Downloaded", kind: .mix)
    }

    private var canEdit: Bool {
        !isOfflineMode && !downloadedSongs.isEmpty
    }

    var body: some View {
        List {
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

            if !active.isEmpty {
                Section {
                    ForEach(active, id: \.songId) { record in
                        ActiveDownloadRow(record: record, progress: downloads.liveProgress) {
                            downloads.cancel(songId: record.songId)
                        }
                        .listRowBackground(Color.clear)
                        .listRowInsets(DromeTheme.DetailInsets.songRow)
                        .dromeHideListSeparators()
                    }
                } header: {
                    Text("In progress")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DromeTheme.muted)
                        .textCase(nil)
                }
                .listSectionSeparator(.hidden)
            }

            Section {
                if downloadedSongs.isEmpty {
                    EmptyStateView(
                        title: isOfflineMode ? "No downloads available" : "No downloads yet",
                        systemImage: "arrow.down.circle",
                        message: isOfflineMode
                            ? "Connect to your server, then download albums or playlists for offline listening."
                            : "Download albums or playlists from their detail screens for offline listening.")
                        .listRowBackground(Color.clear)
                        .dromeHideListSeparators()
                } else {
                    ForEach(Array(downloadedSongs.enumerated()), id: \.element.id) { index, song in
                        SongRow(
                            song: song,
                            showAlbum: true,
                            trailing: isEditing && canEdit
                                ? AnyView(deleteSongButton(song.id))
                                : nil,
                            onPlay: {
                                player.play(
                                    downloadedSongs, startAt: index,
                                    context: playbackContext)
                            }
                        )
                        // Include edit state so rows refresh without animating the whole List.
                        .id("\(song.id)-edit-\(isEditing)")
                        .listRowBackground(Color.clear)
                        .listRowInsets(DromeTheme.DetailInsets.songRow)
                        .dromeHideListSeparators()
                    }
                }
            }
            .listSectionSeparator(.hidden)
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
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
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
        .onChange(of: downloadedSongs.isEmpty) { _, empty in
            if empty { isEditing = false }
        }
        .alert("Delete all downloads?", isPresented: $showDeleteConfirmation) {
            Button("Delete", role: .destructive) {
                downloads.removeAll()
                isEditing = false
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This action cannot be undone. All downloaded songs will be deleted.")
        }
        .accessibilityIdentifier("drome.downloads.screen")
    }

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
        let count = downloadedSongs.count
        let quality = PlaybackPreferences.downloadQuality.title
        if count == 0 {
            return "New downloads · \(quality)"
        }
        let size = Formatters.fileSize(downloads.totalBytesUsed)
        return "\(Playlist.songCountLabel(count)) · \(size) · \(quality)"
    }

    private func deleteSongButton(_ songId: String) -> some View {
        Button {
            downloads.remove(songId: songId)
        } label: {
            Image(systemName: "trash")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.red.opacity(0.9))
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Delete download")
    }

    private func refreshLists() {
        let records = downloads.records
        active = records.filter {
            $0.state == "downloading" || $0.state == "queued" || $0.state == "failed"
        }
        downloadedSongs = records
            .filter { $0.state == "done" }
            .compactMap(song(from:))
            .sorted {
                $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
            }
    }

    private func song(from record: DownloadRecord) -> Song? {
        downloads.song(forDownloadedId: record.songId)
            ?? (try? JSONDecoder().decode(Song.self, from: Data(record.songJSON.utf8)))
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
