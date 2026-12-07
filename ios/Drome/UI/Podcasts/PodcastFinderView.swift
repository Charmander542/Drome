import SwiftUI

/// Find a podcast by name (Apple's directory) or by pasting an RSS feed URL,
/// then open the show or subscribe from the row. With no query it shows the
/// popular chart. Pushed from Listen → Podcasts, like Find Books.
struct PodcastFinderView: View {
    @EnvironmentObject private var podcastManager: PodcastManager
    @EnvironmentObject private var podcastPlayer: PodcastPlayer

    @State private var query = ""
    @State private var results: [PodcastDiscoverResult] = []
    @State private var feedCandidate: PodcastShow?
    @State private var popular: [PodcastDiscoverResult] = []
    @State private var loadingPopular = true
    @State private var searching = false
    @State private var searchError: String?
    @State private var lastQuery = ""
    @State private var subscribing: Set<String> = []
    @State private var subscribeError: String?
    @State private var searchTask: Task<Void, Never>?

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        List {
            if let subscribeError {
                Section {
                    Label(subscribeError, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }

            if trimmedQuery.isEmpty {
                browseSections
            } else if searching && results.isEmpty && feedCandidate == nil {
                Section {
                    HStack {
                        Spacer()
                        ProgressView("Searching…")
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                }
            } else if let searchError, results.isEmpty, feedCandidate == nil {
                Section {
                    Text(searchError).font(.footnote).foregroundStyle(.red)
                }
            } else if let feedCandidate {
                Section("Feed") {
                    row(feedCandidate, feedURLHint: true)
                }
            } else if !results.isEmpty {
                Section("Results") {
                    ForEach(results) { row($0.show, feedURLHint: false) }
                }
            } else if !lastQuery.isEmpty {
                Section {
                    Text("No podcasts found for “\(lastQuery)”.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(DromeTheme.background)
        .navigationTitle("Find Podcasts")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Show name or RSS feed URL")
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .onSubmit(of: .search) { scheduleSearch(immediate: true) }
        .onChange(of: query) { _, _ in scheduleSearch(immediate: false) }
        .task { await loadPopular() }
        .onDisappear { searchTask?.cancel() }
    }

    // MARK: Browse (no query)

    @ViewBuilder
    private var browseSections: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text("Search by show name, or paste an RSS feed URL.")
                    .font(.subheadline.weight(.semibold))
                Text("Open a show to look through its episodes, or tap + to subscribe. New episodes show up under Your Shows.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }

        if loadingPopular && popular.isEmpty {
            Section {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .listRowBackground(Color.clear)
            }
        } else if !popular.isEmpty {
            Section("Popular") {
                ForEach(popular) { row($0.show, feedURLHint: false) }
            }
        }
    }

    // MARK: Rows

    private func row(_ show: PodcastShow, feedURLHint: Bool) -> some View {
        // Subscribe sits beside the link (not inside it) so List doesn't
        // swallow the tap.
        HStack(spacing: 0) {
            NavigationLink {
                PodcastShowView(show: show)
                    .environmentObject(podcastManager)
                    .environmentObject(podcastPlayer)
            } label: {
                PodcastFinderRow(show: show, feedURLHint: feedURLHint)
            }
            subscribeButton(show)
                .padding(.leading, 4)
        }
    }

    @ViewBuilder
    private func subscribeButton(_ show: PodcastShow) -> some View {
        if podcastManager.isSubscribed(feedURL: show.feedURL) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title2)
                .foregroundStyle(DromeTheme.accent)
                .frame(width: 44, height: 44)
                .accessibilityLabel("Subscribed")
        } else {
            Button {
                Task { await subscribe(show) }
            } label: {
                Group {
                    if subscribing.contains(show.feedURL) {
                        ProgressView()
                    } else {
                        Image(systemName: "plus.circle.fill")
                            .font(.title2)
                            .foregroundStyle(DromeTheme.accent)
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(subscribing.contains(show.feedURL))
            .accessibilityLabel("Subscribe to \(show.title)")
        }
    }

    // MARK: Actions

    private func scheduleSearch(immediate: Bool) {
        searchTask?.cancel()
        let q = trimmedQuery
        guard !q.isEmpty else {
            results = []
            feedCandidate = nil
            searching = false
            searchError = nil
            lastQuery = ""
            return
        }
        searchTask = Task {
            if !immediate {
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled else { return }
            }
            await search(q)
        }
    }

    private func search(_ q: String) async {
        searching = true
        searchError = nil
        defer { if trimmedQuery == q { searching = false } }

        // A pasted http(s) URL is treated as an RSS feed to subscribe to.
        if let feedURL = PodcastManager.httpURL(from: q) {
            do {
                let show = try await PodcastManager.discover(from: feedURL)
                guard !Task.isCancelled, trimmedQuery == q else { return }
                feedCandidate = show
                results = []
                lastQuery = q
            } catch {
                guard !Task.isCancelled, trimmedQuery == q else { return }
                feedCandidate = nil
                searchError = error.localizedDescription
            }
            return
        }

        do {
            let found = try await PodcastManager.searchPodcasts(query: q)
            guard !Task.isCancelled, trimmedQuery == q else { return }
            feedCandidate = nil
            results = found
            lastQuery = q
            ImageLoader.shared.prefetch(found.compactMap(\.show.imageURL), limit: 24, priority: .userInitiated)
        } catch {
            guard !Task.isCancelled, trimmedQuery == q else { return }
            results = []
            searchError = error.localizedDescription
        }
    }

    private func loadPopular() async {
        guard popular.isEmpty else { return }
        loadingPopular = true
        defer { loadingPopular = false }
        if let top = try? await PodcastManager.topPodcasts(limit: 30) {
            popular = top
            ImageLoader.shared.prefetch(top.compactMap(\.show.imageURL), limit: 12)
        }
    }

    private func subscribe(_ show: PodcastShow) async {
        subscribing.insert(show.feedURL)
        defer { subscribing.remove(show.feedURL) }
        subscribeError = nil
        do {
            try await podcastManager.subscribe(to: show.feedURL)
            if let art = show.imageURL {
                ImageLoader.shared.prefetch([art], limit: 1)
            }
        } catch {
            subscribeError = error.localizedDescription
        }
    }
}

private struct PodcastFinderRow: View {
    let show: PodcastShow
    let feedURLHint: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            RemoteImage(url: show.imageURL,
                        placeholderSymbol: feedURLHint ? "link" : "headphones",
                        holdImageWhileLoading: true)
                .aspectRatio(1, contentMode: .fill)
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.white.opacity(0.08), lineWidth: 1)
                }
            VStack(alignment: .leading, spacing: 3) {
                Text(show.title.isEmpty ? "Podcast feed" : show.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                if feedURLHint {
                    Text(show.feedURL)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if let author = show.author, !author.isEmpty {
                    Text(author)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let category = show.category, !category.isEmpty {
                    Text(category)
                        .font(.caption2)
                        .foregroundStyle(DromeTheme.muted)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }
}
