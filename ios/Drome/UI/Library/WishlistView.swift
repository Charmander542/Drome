import SwiftUI

struct WishlistView: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var entries: [WishlistEntry] = []
    @State private var searchQuery = ""
    @State private var searchResults: [SpotifySearchHit] = []
    @State private var pasteURL = ""
    @State private var isLoading = false
    @State private var isSearching = false
    @State private var addingIDs: Set<String> = []
    @State private var addedIDs: Set<String> = []
    @State private var isAddingPaste = false
    @State private var error: String?
    @State private var importBanner: String?
    @State private var shareTarget: WishlistEntry?
    @State private var shareUsername = ""
    @State private var searchTask: Task<Void, Never>?
    @State private var groupByPlaylist = false
    @State private var downloadStatus: WishlistDownloadStatus?
    @State private var retryingIDs: Set<Int64> = []
    @State private var isRetryingAllFailed = false

    var body: some View {
        Group {
            if session.wishlist == nil {
                notConfiguredState
            } else if isLoading && entries.isEmpty {
                LoadingStateView()
            } else {
                list
            }
        }
        .navigationTitle("Wishlist")
        .task { await load() }
        .task(id: session.wishlist?.baseURL.absoluteString) {
            await pollDownloadStatus()
        }
        .refreshable { await load() }
        .alert("Share entry", isPresented: Binding(
            get: { shareTarget != nil },
            set: { if !$0 { shareTarget = nil } }
        )) {
            TextField("Navidrome username", text: $shareUsername)
            Button("Share") {
                guard let entry = shareTarget else { return }
                Task { await share(entry, with: shareUsername) }
            }
            Button("Cancel", role: .cancel) { shareTarget = nil }
        } message: {
            Text("Make this wishlist entry visible to another Navidrome user on your server.")
        }
        .onChange(of: searchQuery) { _, newValue in
            scheduleSearch(newValue)
        }
    }

    @ViewBuilder
    private var notConfiguredState: some View {
        if dynamicTypeSize.isAccessibilitySize {
            ScrollableEmptyState {
                EmptyStateView(
                    title: "Wishlist not configured",
                    systemImage: "heart",
                    message: "Set your companion server URL when signing in (or in Settings) to keep a shared \"songs to go get\" list.")
            }
        } else {
            EmptyStateView(
                title: "Wishlist not configured",
                systemImage: "heart",
                message: "Set your companion server URL when signing in (or in Settings) to keep a shared \"songs to go get\" list.")
        }
    }

    private var list: some View {
        List {
            Section {
                HStack {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(DromeTheme.muted)
                    TextField("Search Spotify", text: $searchQuery)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if isSearching {
                        ProgressView()
                    } else if !searchQuery.isEmpty {
                        ClearSearchButton {
                            searchQuery = ""
                            searchResults = []
                        }
                    }
                }
                .listRowBackground(DromeTheme.elevated)
            } footer: {
                Text("Search tracks, albums, or artists — or add a Spotify link below.")
            }

            if isSearching && searchResults.isEmpty && !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Section("Searching…") {
                    ForEach(0..<3, id: \.self) { _ in
                        HStack(spacing: 12) {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(DromeTheme.muted.opacity(0.2))
                                .frame(width: 44, height: 44)
                            VStack(alignment: .leading, spacing: 6) {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(DromeTheme.muted.opacity(0.2))
                                    .frame(height: 10)
                                    .frame(maxWidth: 120)
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(DromeTheme.muted.opacity(0.15))
                                    .frame(height: 8)
                                    .frame(maxWidth: 100)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 8)
                    }
                }
            } else if !searchResults.isEmpty {
                Section("Results") {
                    ForEach(searchResults) { hit in
                        searchRow(hit)
                    }
                }
            }

            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        TextField("Spotify link", text: $pasteURL)
                            .lineLimit(1)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .submitLabel(.go)
                            .onSubmit {
                                Task { await submitTypedLink() }
                            }

                        Button {
                            Task { await submitTypedLink() }
                        } label: {
                            if isAddingPaste {
                                ProgressView()
                            } else {
                                Image(systemName: "plus.circle.fill")
                                    .font(.title3)
                                    .foregroundStyle(DromeTheme.accent)
                            }
                        }
                        .disabled(isAddingPaste || pasteURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityLabel("Add link")
                    }
                }
                .listRowBackground(DromeTheme.elevated)
            } header: {
                Text("Add a Spotify link")
            } footer: {
                Text("Type or paste a Spotify link, then tap + or Go. Plus only submits the field — it never reads the clipboard. Tracks you already own are skipped; the rest queue for download.")
            }

            if let importBanner {
                Section {
                    Text(importBanner)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DromeTheme.accent)
                }
                .listRowBackground(Color.clear)
            }

            if let error {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(error)
                            .foregroundStyle(.red)
                            .font(.subheadline)
                        Button("Retry") {
                            Task {
                                await load()
                                let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                                if q.count >= 2 {
                                    await runSearch(q)
                                }
                            }
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DromeTheme.accent)
                    }
                }
                .listRowBackground(Color.clear)
            }

            if let downloadStatus, downloadStatus.hasActivity {
                downloadProgressSection(downloadStatus)
            }

            Section {
                Toggle("Group by Spotify playlist", isOn: $groupByPlaylist)
                    .listRowBackground(DromeTheme.elevated)
            }

            if groupByPlaylist {
                groupedWishlistSections
            } else {
                Section("Wishlist") {
                    if entries.isEmpty {
                        Text("Nothing here yet. Search Spotify or paste a link above.")
                            .foregroundStyle(DromeTheme.muted)
                            .listRowBackground(Color.clear)
                    }
                    ForEach(entries) { entry in
                        entryRow(entry)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder
    private var groupedWishlistSections: some View {
        let groups = Dictionary(grouping: entries) { entry -> String in
            let id = entry.sourcePlaylistId ?? ""
            return id.isEmpty ? "__ungrouped__" : id
        }
        let keys = groups.keys.sorted { a, b in
            if a == "__ungrouped__" { return false }
            if b == "__ungrouped__" { return true }
            let an = groups[a]?.first?.sourcePlaylistName ?? a
            let bn = groups[b]?.first?.sourcePlaylistName ?? b
            return an.localizedCaseInsensitiveCompare(bn) == .orderedAscending
        }
        if entries.isEmpty {
            Section("Wishlist") {
                Text("Nothing here yet. Search Spotify or paste a link above.")
                    .foregroundStyle(DromeTheme.muted)
                    .listRowBackground(Color.clear)
            }
        }
        ForEach(keys, id: \.self) { key in
            let items = groups[key] ?? []
            Section {
                ForEach(items) { entry in
                    entryRow(entry)
                }
            } header: {
                Text(key == "__ungrouped__"
                      ? "Individual items"
                      : (items.first?.sourcePlaylistName ?? "Playlist"))
            } footer: {
                if key != "__ungrouped__", items.first?.owner == session.account.username {
                    Button("Remove entire playlist import", role: .destructive) {
                        Task { await deleteSourcePlaylist(key) }
                    }
                    .font(.caption)
                }
            }
        }
    }

    @ViewBuilder
    private func downloadProgressSection(_ status: WishlistDownloadStatus) -> some View {
        Section {
            if let active = status.active {
                activeDownloadCard(active)
                    .listRowBackground(DromeTheme.elevated)
                    .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
            }

            ForEach(status.playlists) { playlist in
                playlistProgressRow(playlist)
                    .listRowBackground(DromeTheme.background)
            }

            if status.active == nil, status.playlists.isEmpty, status.queue.total > 0 {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.circle")
                        .foregroundStyle(DromeTheme.accent)
                    Text(queueSummary(status.queue))
                        .font(.subheadline)
                        .foregroundStyle(DromeTheme.muted)
                    Spacer()
                }
                .listRowBackground(DromeTheme.elevated)
            }

            if let cooldown = status.cooldownRemaining, !cooldown.isEmpty {
                Text("Waiting on provider cooldown · \(cooldown)")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .listRowBackground(Color.clear)
            }
        } header: {
            HStack(alignment: .firstTextBaseline) {
                Text("Downloads")
                Spacer()
                Text(downloadHeaderTrailing(status))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DromeTheme.muted)
                    .textCase(nil)
            }
        } footer: {
            if status.queue.failed > 0 {
                VStack(alignment: .leading, spacing: 8) {
                    Text(status.queue.failed == 1
                          ? "1 download failed."
                          : "\(status.queue.failed) downloads failed.")
                    Button {
                        Task { await retryAllFailed() }
                    } label: {
                        HStack(spacing: 6) {
                            if isRetryingAllFailed {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text(status.queue.failed == 1 ? "Retry failed download" : "Retry all failed")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(isRetryingAllFailed || !retryingIDs.isEmpty)
                    .foregroundStyle(DromeTheme.accent)
                }
            }
        }
    }

    private func activeDownloadCard(_ active: ActiveWishlistDownload) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(DromeTheme.elevated2)
                    Image(systemName: kindIcon(active.kind))
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(DromeTheme.accent)
                }
                .frame(width: 48, height: 48)

                VStack(alignment: .leading, spacing: 3) {
                    Text(active.title.isEmpty ? "Downloading…" : active.title)
                        .font(DromeTheme.rowTitle)
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Text(activeArtistLine(active))
                        .font(.caption)
                        .foregroundStyle(DromeTheme.muted)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                if active.progressFraction == nil {
                    ProgressView()
                        .tint(DromeTheme.accent)
                }
            }

            if let fraction = active.progressFraction {
                ProgressView(value: fraction)
                    .tint(DromeTheme.accent)
            }
            Text(active.statusLine)
                .font(.caption2)
                .foregroundStyle(DromeTheme.muted)
                .lineLimit(2)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Downloading \(active.title)")
        .accessibilityValue(active.statusLine)
    }

    private func playlistProgressRow(_ playlist: WishlistPlaylistProgress) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(playlist.displayName)
                    .font(DromeTheme.rowTitle)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer()
                Text("\(playlist.total) left")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(DromeTheme.muted)
            }
            Text(playlist.subtitle)
                .font(.caption)
                .foregroundStyle(DromeTheme.muted)
                .lineLimit(1)
            ProgressView(value: playlist.progressFraction)
                .tint(DromeTheme.accent)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Playlist \(playlist.displayName)")
        .accessibilityValue("\(playlist.total) left. \(playlist.subtitle)")
    }

    private func downloadHeaderTrailing(_ status: WishlistDownloadStatus) -> String {
        if status.active != nil {
            let left = max(status.remainingCount, 1)
            return left == 1 ? "1 active" : "\(left) left"
        }
        if status.remainingCount > 0 {
            return status.remainingCount == 1 ? "1 left" : "\(status.remainingCount) left"
        }
        if (status.cooldownSeconds ?? 0) > 0 {
            return "Paused"
        }
        return ""
    }

    private func queueSummary(_ queue: WishlistDownloadQueueStats) -> String {
        var parts: [String] = []
        if queue.downloading > 0 { parts.append("\(queue.downloading) downloading") }
        if queue.queued > 0 { parts.append("\(queue.queued) queued") }
        if queue.failed > 0 { parts.append("\(queue.failed) failed") }
        return parts.isEmpty ? "Working…" : parts.joined(separator: " · ")
    }

    private func activeArtistLine(_ active: ActiveWishlistDownload) -> String {
        var parts: [String] = []
        if !active.artist.isEmpty { parts.append(active.artist) }
        if let playlist = active.sourcePlaylistName, !playlist.isEmpty {
            parts.append(playlist)
        } else if !active.kind.isEmpty {
            parts.append(active.kind)
        }
        return parts.joined(separator: " · ")
    }

    private func kindIcon(_ kind: String) -> String {
        switch kind {
        case "album": return "square.stack"
        case "playlist": return "music.note.list"
        default: return "music.note"
        }
    }

    @ViewBuilder
    private func searchRow(_ hit: SpotifySearchHit) -> some View {
        HStack(spacing: 12) {
            CachedAsyncImage(url: URL(string: hit.coverUrl)) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().aspectRatio(contentMode: .fill)
                default:
                    Color(white: 0.16)
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(hit.title)
                    .font(DromeTheme.rowTitle)
                Text([hit.artist, hit.album].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
            }
            Spacer()
            if hit.kind == "album" {
                Text("ALBUM")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(DromeTheme.muted)
            } else if hit.kind == "playlist" {
                Text("PLAYLIST")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(DromeTheme.muted)
            }
            Button {
                Task { await addHit(hit) }
            } label: {
                Group {
                    if addingIDs.contains(hit.id) {
                        ProgressView()
                    } else if addedIDs.contains(hit.id) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(DromeTheme.accent)
                    } else {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                            .foregroundStyle(DromeTheme.accent)
                    }
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(addingIDs.contains(hit.id) || addedIDs.contains(hit.id))
            .accessibilityLabel(addedIDs.contains(hit.id) ? "Added to Wishlist" : "Add to Wishlist")
        }
        .listRowBackground(DromeTheme.background)
    }

    @ViewBuilder
    private func entryRow(_ entry: WishlistEntry) -> some View {
        HStack(spacing: 12) {
            CachedAsyncImage(url: URL(string: entry.coverUrl)) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().aspectRatio(contentMode: .fill)
                default:
                    Color(white: 0.16)
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(DromeTheme.rowTitle)
                Text([entry.artist, entry.album].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
                if let statusLine = downloadStatusLine(entry) {
                    Text(statusLine)
                        .font(.caption2)
                        .foregroundStyle(statusColor(entry))
                        .lineLimit(2)
                }
                if let sharedBy = entry.sharedBy {
                    Text("Shared by \(sharedBy)")
                        .font(.caption2)
                        .foregroundStyle(DromeTheme.accent)
                }
                if let playlist = entry.sourcePlaylistName, !playlist.isEmpty, !groupByPlaylist {
                    Text("From \(playlist)")
                        .font(.caption2)
                        .foregroundStyle(DromeTheme.muted)
                }
                if downloadStatus?.active?.entryId == entry.id,
                   let fraction = downloadStatus?.active?.progressFraction {
                    ProgressView(value: fraction)
                        .tint(DromeTheme.accent)
                        .padding(.top, 4)
                }
            }
            Spacer(minLength: 8)
            if canRetryDownload(entry) {
                Button {
                    Task { await retryDownload(entry) }
                } label: {
                    if retryingIDs.contains(entry.id) {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise.circle.fill")
                            .font(.title2)
                            .foregroundStyle(DromeTheme.accent)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(retryingIDs.contains(entry.id))
                .accessibilityLabel("Retry download")
            }
            if entry.kind == "album" || entry.kind == "playlist" {
                Text(entry.kind == "album" ? "ALBUM" : "PLAYLIST")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(DromeTheme.muted)
            }
        }
        .opacity(1)
        .listRowBackground(DromeTheme.background)
        .swipeActions(edge: .trailing) {
            if entry.owner == session.account.username {
                Button(role: .destructive) {
                    Task { await delete(entry) }
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .tint(.red)
            }
        }
        .swipeActions(edge: .leading) {
            if entry.owner == session.account.username {
                if canRetryDownload(entry) {
                    Button {
                        Task { await retryDownload(entry) }
                    } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                    }
                    .tint(DromeTheme.accent)
                    .disabled(retryingIDs.contains(entry.id))
                }
                Button {
                    Task { await toggleAcquired(entry) }
                } label: {
                    Label("Got it", systemImage: "checkmark")
                }
                .tint(DromeTheme.accent)
                Button {
                    shareUsername = ""
                    shareTarget = entry
                } label: {
                    Label("Share", systemImage: "person.badge.plus")
                }
            }
        }
    }

    private func canRetryDownload(_ entry: WishlistEntry) -> Bool {
        guard entry.owner == session.account.username, !entry.acquired else { return false }
        switch entry.status {
        case "failed", "skipped": return true
        default: return false
        }
    }

    private func downloadStatusLine(_ entry: WishlistEntry) -> String? {
        if isActivelyDownloading(entry), let active = downloadStatus?.active {
            return active.statusLine
        }
        switch entry.status {
        case "queued": return "Queued for download"
        case "downloading":
            if let msg = entry.statusMessage, !msg.isEmpty {
                return msg
            }
            return "Downloading…"
        case "failed":
            if let msg = entry.statusMessage, !msg.isEmpty {
                return "Download failed: \(msg)"
            }
            return "Download failed"
        case "done": return entry.acquired ? nil : "Downloaded"
        default: return nil
        }
    }

    private func statusColor(_ entry: WishlistEntry) -> Color {
        switch entry.status {
        case "failed": return .red
        case "downloading", "queued": return DromeTheme.accent
        default: return DromeTheme.muted
        }
    }

    private func isActivelyDownloading(_ entry: WishlistEntry) -> Bool {
        downloadStatus?.active?.entryId == entry.id || entry.status == "downloading"
    }

    private func scheduleSearch(_ raw: String) {
        searchTask?.cancel()
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 2 else {
            searchResults = []
            isSearching = false
            return
        }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            await runSearch(query)
        }
    }

    private func runSearch(_ query: String) async {
        guard let client = session.wishlist else { return }
        isSearching = true
        defer { isSearching = false }
        do {
            searchResults = try await client.search(query: query)
            error = nil
        } catch {
            if !Task.isCancelled {
                self.error = CompanionNetworkError.shortReason(for: error)
            }
        }
    }

    private func load() async {
        guard let client = session.wishlist else { return }
        isLoading = true
        error = nil
        defer { isLoading = false }
        do {
            async let listTask = client.list()
            async let statusTask = client.downloadStatus()
            entries = try await listTask
            if let status = try? await statusTask {
                downloadStatus = status
            }
        } catch {
            self.error = CompanionNetworkError.shortReason(for: error)
        }
    }

    /// Poll companion download progress while this screen is visible.
    private func pollDownloadStatus() async {
        guard session.wishlist != nil else {
            downloadStatus = nil
            return
        }
        while !Task.isCancelled {
            await refreshDownloadStatus()
            let hasWork = downloadStatus?.hasActivity == true
            let delay: UInt64 = hasWork ? 2_500_000_000 : 8_000_000_000
            try? await Task.sleep(nanoseconds: delay)
        }
    }

    private func refreshDownloadStatus() async {
        guard let client = session.wishlist else { return }
        do {
            let status = try await client.downloadStatus()
            downloadStatus = status
            // Keep list rows in sync when the worker finishes / advances jobs.
            if status.hasActivity || !entries.isEmpty {
                if let latest = try? await client.list() {
                    entries = latest
                }
            }
        } catch {
            // Soft-fail: progress is advisory; wishlist list remains usable.
        }
    }

    private func addHit(_ hit: SpotifySearchHit) async {
        guard let client = session.wishlist else {
            error = "Connect the wishlist companion to add tracks."
            return
        }
        guard !addingIDs.contains(hit.id), !addedIDs.contains(hit.id) else { return }

        let trimmed = hit.spotifyUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let link: String
        if !trimmed.isEmpty {
            link = trimmed
        } else if !hit.spotifyId.isEmpty {
            let kind = hit.kind.isEmpty ? "track" : hit.kind
            link = "https://open.spotify.com/\(kind)/\(hit.spotifyId)"
        } else {
            error = "That result has no Spotify link."
            return
        }

        addingIDs.insert(hit.id)
        defer { addingIDs.remove(hit.id) }
        error = nil
        do {
            try await applyAddResult(client.add(spotifyLink: link))
            addedIDs.insert(hit.id)
        } catch {
            self.error = CompanionNetworkError.shortReason(for: error)
        }
    }

    /// Submit the text field only. Never reads the clipboard.
    private func submitTypedLink() async {
        await addPaste()
    }

    private func addPaste() async {
        guard let client = session.wishlist else { return }
        let raw = pasteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        isAddingPaste = true
        error = nil
        importBanner = nil
        defer { isAddingPaste = false }
        do {
            let links = Self.extractSpotifyLinks(from: raw)
            let result: WishlistAddResult
            if links.count > 1 {
                result = try await client.add(spotifyLinks: links)
            } else {
                result = try await client.add(spotifyLink: links.first ?? raw)
            }
            try await applyAddResult(result)
            pasteURL = ""
        } catch {
            self.error = CompanionNetworkError.shortReason(for: error)
        }
    }

    /// Pull Spotify URLs/URIs out of pasted text (mirrors server extractor).
    private static func extractSpotifyLinks(from raw: String) -> [String] {
        let pattern = #"(?i)(?:https?://(?:open|play)\.spotify\.com/[^\s<>"']+|https?://spotify\.link/[^\s<>"']+|spotify:(?:track|album|playlist):[0-9A-Za-z]{15,40})"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return [raw]
        }
        let ns = raw as NSString
        let matches = regex.matches(in: raw, range: NSRange(location: 0, length: ns.length))
        var seen = Set<String>()
        var out: [String] = []
        for match in matches {
            var link = ns.substring(with: match.range)
            while let last = link.last, ".,);]}>'\"\n".contains(last) {
                link.removeLast()
            }
            let key = link.lowercased()
            if seen.insert(key).inserted {
                out.append(link)
            }
        }
        return out.isEmpty ? [raw] : out
    }

    private func applyAddResult(_ result: WishlistAddResult) async {
        switch result {
        case .entry(let entry):
            if let idx = entries.firstIndex(where: { $0.id == entry.id }) {
                entries[idx] = entry
            } else {
                entries.insert(entry, at: 0)
            }
            let label = entry.kind == "album" ? "Album" : "Track"
            importBanner = "\(label) queued: \(entry.title)"
            await refreshDownloadStatus()
        case .playlist(let imported):
            for entry in imported.entries.reversed() {
                if let idx = entries.firstIndex(where: { $0.id == entry.id }) {
                    entries[idx] = entry
                } else {
                    entries.insert(entry, at: 0)
                }
            }
            let name = imported.displayName
            if imported.kind == "albumImport" {
                let label = name.map { "“\($0)”" } ?? "album"
                importBanner = "Album \(label) · added \(imported.added)"
                    + (imported.skippedOwned > 0 ? " · skipped \(imported.skippedOwned) owned" : "")
                await refreshDownloadStatus()
                return
            }
            if imported.added == 1, imported.entries.first?.kind == "playlist" {
                if let name, !name.isEmpty {
                    importBanner = "Queued “\(name)” — downloading via SpotiFLAC (editorial playlists aren’t listable with the app token)"
                } else {
                    importBanner = "Queued playlist — downloading via SpotiFLAC (editorial playlists aren’t listable with the app token)"
                }
            } else {
                var parts: [String] = []
                if let name, !name.isEmpty {
                    parts.append("Imported “\(name)”")
                } else {
                    parts.append("Imported links")
                }
                parts.append("added \(imported.added)")
                if imported.skippedOwned > 0 {
                    parts.append("skipped \(imported.skippedOwned) already owned")
                }
                if imported.navidromePlaylistCreated == true, let name, !name.isEmpty {
                    parts.append("created playlist “\(name)”")
                } else if imported.navidromeSongsAdded ?? 0 > 0, let name, !name.isEmpty {
                    parts.append("updated playlist “\(name)”")
                }
                if let failed = imported.failed, !failed.isEmpty {
                    parts.append("\(failed.count) failed")
                }
                importBanner = parts.joined(separator: " · ")
            }

            if imported.added == 0 && imported.skippedOwned > 0 {
                let name = imported.displayName
                if imported.navidromePlaylistCreated == true {
                    importBanner = "All \(imported.skippedOwned) tracks were already in your library · created playlist “\(name ?? "Spotify playlist")”"
                    error = nil
                } else if imported.navidromePlaylistId?.isEmpty == false {
                    importBanner = "All \(imported.skippedOwned) tracks were already in your library · playlist “\(name ?? "Spotify playlist")” is up to date"
                    error = nil
                } else if imported.playlistFile?.isEmpty == false {
                    importBanner = "All \(imported.skippedOwned) tracks were already in your library · wrote playlist file “\(name ?? "Spotify playlist")”"
                    error = nil
                } else {
                    error = "All \(imported.skippedOwned) tracks already look like they’re in your library."
                }
            } else {
                error = nil
            }
            if imported.added > 0 || (imported.sourcePlaylistId?.isEmpty == false) {
                groupByPlaylist = true
            }
            await refreshDownloadStatus()
        }
    }

    private func retryDownload(_ entry: WishlistEntry) async {
        guard canRetryDownload(entry), let client = session.wishlist else { return }
        retryingIDs.insert(entry.id)
        defer { retryingIDs.remove(entry.id) }
        error = nil
        do {
            let updated = try await client.retry(id: entry.id)
            if let idx = entries.firstIndex(where: { $0.id == entry.id }) {
                entries[idx] = updated
            }
            await refreshDownloadStatus()
        } catch {
            self.error = CompanionNetworkError.shortReason(for: error)
        }
    }

    private func retryAllFailed() async {
        guard let client = session.wishlist else { return }
        let failed = entries.filter { canRetryDownload($0) }
        guard !failed.isEmpty else { return }
        isRetryingAllFailed = true
        defer { isRetryingAllFailed = false }
        error = nil
        var firstError: String?
        for entry in failed {
            retryingIDs.insert(entry.id)
            defer { retryingIDs.remove(entry.id) }
            do {
                let updated = try await client.retry(id: entry.id)
                if let idx = entries.firstIndex(where: { $0.id == entry.id }) {
                    entries[idx] = updated
                }
            } catch {
                if firstError == nil {
                    firstError = CompanionNetworkError.shortReason(for: error)
                }
            }
        }
        if let firstError {
            self.error = firstError
        }
        await refreshDownloadStatus()
    }

    private func delete(_ entry: WishlistEntry) async {
        guard let client = session.wishlist else { return }
        try? await client.delete(id: entry.id)
        entries.removeAll { $0.id == entry.id }
    }

    private func deleteSourcePlaylist(_ playlistId: String) async {
        guard let client = session.wishlist else { return }
        try? await client.deleteSourcePlaylist(id: playlistId)
        entries.removeAll { $0.sourcePlaylistId == playlistId }
    }

    private func toggleAcquired(_ entry: WishlistEntry) async {
        guard let client = session.wishlist else { return }
        // “Got it” removes the row — downloads already do this automatically.
        try? await client.setAcquired(id: entry.id, acquired: true)
        entries.removeAll { $0.id == entry.id }
    }

    private func share(_ entry: WishlistEntry, with user: String) async {
        defer { shareTarget = nil }
        let trimmed = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let client = session.wishlist else { return }
        do {
            try await client.share(id: entry.id, with: trimmed)
        } catch {
            self.error = CompanionNetworkError.shortReason(for: error)
        }
    }
}
