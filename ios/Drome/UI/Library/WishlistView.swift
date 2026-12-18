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
                    message: "Set your companion server URL when signing in (or in Settings) to keep a list of songs you want but don't have yet.")
            }
        } else {
            EmptyStateView(
                title: "Wishlist not configured",
                systemImage: "heart",
                message: "Set your companion server URL when signing in (or in Settings) to keep a list of songs you want but don't have yet.")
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
                Text("Type or paste a Spotify link, then tap + or Go. Plus only submits the field — it never reads the clipboard. Songs already in your library are skipped; the rest go on your wishlist.")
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
                        Button("Try Again") {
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

            Section {
                Toggle("Group by Spotify playlist", isOn: $groupByPlaylist)
                    .listRowBackground(DromeTheme.elevated)
            } footer: {
                Text("Songs you want but don't have yet. When one shows up in your library, it leaves this list and appears under New in your library.")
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
                if key != "__ungrouped__", items.first.map { isMine($0) } == true {
                    Button("Remove entire playlist import", role: .destructive) {
                        Task { await deleteSourcePlaylist(key) }
                    }
                    .font(.caption)
                }
            }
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
            }
            Spacer(minLength: 8)
            if entry.kind == "album" || entry.kind == "playlist" {
                Text(entry.kind == "album" ? "ALBUM" : "PLAYLIST")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(DromeTheme.muted)
            }
        }
        .listRowBackground(DromeTheme.background)
        .swipeActions(edge: .trailing) {
            if isMine(entry) {
                Button(role: .destructive) {
                    Task { await delete(entry) }
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .tint(.red)
            }
        }
        .swipeActions(edge: .leading) {
            if isMine(entry) {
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

    /// Entries without an owner come from a companion that only lists the
    /// listener's own wishes.
    private func isMine(_ entry: WishlistEntry) -> Bool {
        entry.owner.isEmpty || entry.owner == session.account.username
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
            entries = try await client.list()
        } catch {
            self.error = CompanionNetworkError.shortReason(for: error)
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
            applyAddResult(result)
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

    private func applyAddResult(_ result: WishlistAddResult) {
        switch result {
        case .entry(let entry):
            merge([entry])
            importBanner = entry.title.isEmpty
                ? "Added to your wishlist"
                : "Added “\(entry.title)” to your wishlist"
            error = nil
        case .playlist(let imported):
            merge(imported.entries)
            importBanner = Self.importBanner(imported)
            error = nil
            if imported.added > 0 || (imported.sourcePlaylistId?.isEmpty == false) {
                groupByPlaylist = true
            }
        }
    }

    /// New entries go on top; ones already listed are updated in place.
    private func merge(_ incoming: [WishlistEntry]) {
        for entry in incoming.reversed() {
            if let idx = entries.firstIndex(where: { $0.id == entry.id }) {
                entries[idx] = entry
            } else {
                entries.insert(entry, at: 0)
            }
        }
    }

    /// "Added 9 songs from Road Trip to your wishlist · 3 already in your library".
    private static func importBanner(_ imported: WishlistPlaylistImport) -> String {
        let name = imported.displayName
        let from = name.map { " from “\($0)”" } ?? ""
        // A playlist the server can't list comes back as one playlist entry.
        if imported.added == 1, imported.entries.first?.kind == "playlist" {
            return name.map { "Added “\($0)” to your wishlist" } ?? "Added the playlist to your wishlist"
        }
        var parts: [String] = []
        if imported.added == 0 && imported.skippedOwned > 0 {
            parts.append(imported.skippedOwned == 1
                ? "That song is already in your library"
                : "All \(imported.skippedOwned) songs\(from) are already in your library")
        } else {
            let songs = imported.added == 1 ? "1 song" : "\(imported.added) songs"
            parts.append("Added \(songs)\(from) to your wishlist")
            if imported.skippedOwned > 0 {
                parts.append("\(imported.skippedOwned) already in your library")
            }
        }
        if let failed = imported.failed, !failed.isEmpty {
            parts.append(failed.count == 1 ? "1 link didn't work" : "\(failed.count) links didn't work")
        }
        return parts.joined(separator: " · ")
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
        // “Got it” takes the song off the list.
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
