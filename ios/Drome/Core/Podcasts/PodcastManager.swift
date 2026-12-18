import Foundation
import Combine

/// Manages podcast subscriptions, feed refreshes, and episode discovery.
@MainActor
final class PodcastManager: ObservableObject {
    @Published var subscribedShows: [PodcastShow] = []
    @Published var isRefreshing = false
    @Published var refreshError: String?
    /// Bumped when stars change so Podcasts tab / lists refresh.
    @Published private(set) var starsRevision = 0

    private let store: PodcastStore

    init(store: PodcastStore) {
        self.store = store
        loadSubscriptions()
    }

    // MARK: - Subscriptions

    func loadSubscriptions() {
        do {
            subscribedShows = try store.subscribedShows()
        } catch {
            print("[PodcastManager] Failed to load subscriptions: \(error)")
        }
    }

    func isSubscribed(feedURL: String) -> Bool {
        (try? store.isSubscribed(feedURL: feedURL)) ?? false
    }

    func subscribe(to feedURL: String) async throws {
        guard let url = Self.httpURL(from: feedURL) else {
            throw PodcastError.invalidFeed
        }
        let (show, episodes) = try await RSSPodcastParser.fetchFeed(url: url)

        var updatedShow = show
        updatedShow.episodeCount = episodes.count
        updatedShow.lastUpdated = Date()

        try store.subscribe(updatedShow)
        try store.upsertEpisodes(episodes)

        loadSubscriptions()
        CloudSync.shared.podcastsChanged()
    }

    func subscribe(to show: PodcastShow) throws {
        guard RSSPodcastParser.isHTTPURL(show.feedURL) else {
            throw PodcastError.invalidFeed
        }
        try store.subscribe(show)
        loadSubscriptions()
        CloudSync.shared.podcastsChanged()
    }

    func unsubscribe(feedURL: String) throws {
        try store.unsubscribe(feedURL: feedURL)
        loadSubscriptions()
        CloudSync.shared.podcastUnsubscribed(feedURL: feedURL)
    }

    // MARK: - iCloud

    /// Folds iCloud's copy of the subscriptions and positions into this
    /// device and returns the merged copy for iCloud. Shows subscribed on
    /// another device are fetched in the background, then merged again so
    /// their positions land on the new episodes.
    func mergeCloud(_ remote: CloudPodcasts?) -> CloudPodcasts {
        var out = remote ?? CloudPodcasts()
        let before = (try? store.subscriptionDates()) ?? [:]
        // An unsubscribe elsewhere, after this device subscribed.
        for (feed, removedAt) in out.removed {
            if let subscribed = before[feed], removedAt > subscribed {
                try? store.unsubscribe(feedURL: feed)
            }
        }
        // Subscribed elsewhere and not since removed.
        var toFetch: [String] = []
        for (feed, show) in out.shows where before[feed] == nil {
            if let removedAt = out.removed[feed], removedAt >= show.at { continue }
            toFetch.append(feed)
        }
        // This device's shows go up; a resubscribe here beats an older removal.
        let dates = (try? store.subscriptionDates()) ?? [:]
        let titles = Dictionary(
            ((try? store.subscribedShows()) ?? []).map { ($0.feedURL, $0.title) },
            uniquingKeysWith: { first, _ in first })
        for (feed, at) in dates {
            if let removedAt = out.removed[feed], removedAt > at { continue }
            out.removed[feed] = nil
            out.shows[feed] = CloudPodcasts.Show(title: titles[feed] ?? "", at: out.shows[feed]?.at ?? at)
        }
        // Positions: the newest on either side.
        for position in out.positions.values {
            try? store.mergePlaybackPosition(position)
        }
        for position in (try? store.recentPlayback(limit: CloudPodcasts.maxPositions)) ?? [] {
            let key = CloudPodcasts.positionKey(feedURL: position.feedURL, episodeID: position.episodeID)
            if (out.positions[key]?.at ?? 0) < position.at { out.positions[key] = position }
        }
        if out.positions.count > CloudPodcasts.maxPositions {
            let keep = out.positions.sorted { $0.value.at > $1.value.at }.prefix(CloudPodcasts.maxPositions)
            out.positions = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        loadSubscriptions()
        if !toFetch.isEmpty {
            Task {
                for feed in toFetch { try? await subscribe(to: feed) }
            }
        }
        return out
    }

    // MARK: - Episodes

    func episodes(for feedURL: String) throws -> [PodcastEpisode] {
        try store.episodes(for: feedURL)
    }

    /// Episodes for a show — store first, otherwise fetch the feed so Search
    /// can open an unsubscribed show without forcing Subscribe first.
    func episodesForBrowse(feedURL: String) async throws -> [PodcastEpisode] {
        let cached = try store.episodes(for: feedURL)
        if !cached.isEmpty { return cached }
        guard let url = URL(string: feedURL), RSSPodcastParser.isHTTPURL(feedURL) else {
            return []
        }
        let (_, episodes) = try await RSSPodcastParser.fetchFeed(url: url)
        return episodes
    }

    /// Refresh a single show's feed, adding any new episodes.
    func refreshFeed(feedURL: String) async {
        guard let url = Self.httpURL(from: feedURL) else { return }

        do {
            let (show, episodes) = try await RSSPodcastParser.fetchFeed(url: url)

            var updatedShow = show
            updatedShow.episodeCount = episodes.count
            updatedShow.lastUpdated = Date()

            try store.updateShow(updatedShow)
            try store.upsertEpisodes(episodes)
            loadSubscriptions()
        } catch {
            print("[PodcastManager] Failed to refresh feed \(feedURL): \(error)")
        }
    }

    /// Refresh all subscribed feeds.
    func refreshAll() async {
        isRefreshing = true
        refreshError = nil

        let shows = subscribedShows
        var errors: [String] = []

        for show in shows {
            guard let url = Self.httpURL(from: show.feedURL) else {
                errors.append("\(show.title): invalid feed URL")
                continue
            }
            do {
                let (updatedShow, episodes) = try await RSSPodcastParser.fetchFeed(url: url)

                var finalShow = updatedShow
                finalShow.episodeCount = episodes.count
                finalShow.lastUpdated = Date()

                try store.updateShow(finalShow)
                try store.upsertEpisodes(episodes)
            } catch {
                errors.append("\(show.title): \(error.localizedDescription)")
            }
        }

        loadSubscriptions()
        isRefreshing = false
        // New episodes may be ones another device has a position for.
        CloudSync.shared.podcastsChanged()
        if !errors.isEmpty {
            refreshError = errors.prefix(3).joined(separator: "\n")
        }
    }

    /// Quiet background pass: only re-fetch feeds older than `maxAge`.
    /// Does not flip `isRefreshing` so toolbar / UI stay idle.
    func refreshStaleFeeds(olderThan maxAge: TimeInterval) async {
        let cutoff = Date().addingTimeInterval(-maxAge)
        let stale = subscribedShows.filter { show in
            guard let updated = show.lastUpdated else { return true }
            return updated < cutoff
        }
        guard !stale.isEmpty else { return }

        for show in stale {
            await refreshFeed(feedURL: show.feedURL)
        }
    }

    // MARK: - Playback Position

    func savePlaybackPosition(for episode: PodcastEpisode, position: TimeInterval, completed: Bool = false) {
        try? store.savePlaybackPosition(
            episodeID: episode.id,
            showFeedURL: episode.showID,
            position: position,
            completed: completed
        )
        CloudSync.shared.podcastsChanged()
    }

    func playbackPosition(for episode: PodcastEpisode) -> TimeInterval {
        (try? store.playbackPosition(episodeID: episode.id, showFeedURL: episode.showID)) ?? 0
    }

    func inProgressEpisodes() -> [PodcastStore.InProgressEpisode] {
        (try? store.inProgressEpisodes()) ?? []
    }

    /// Unfinished episodes from subscribed shows published since `since`,
    /// newest first, at most `perShow` from each show.
    func latestEpisodes(since: Date, perShow: Int = 4, limit: Int = 80) -> [PodcastStore.LatestEpisode] {
        (try? store.latestEpisodes(since: since, perShow: perShow, limit: limit)) ?? []
    }

    // MARK: - Stars

    func starredEpisodes() -> [PodcastStore.StarredEpisode] {
        (try? store.starredEpisodes()) ?? []
    }

    func isStarred(_ episode: PodcastEpisode) -> Bool {
        (try? store.isStarred(episodeID: episode.id, showFeedURL: episode.showID)) ?? false
    }

    @discardableResult
    func toggleStar(_ episode: PodcastEpisode) -> Bool {
        do {
            let next = try store.toggleStarred(episodeID: episode.id, showFeedURL: episode.showID)
            starsRevision &+= 1
            return next
        } catch {
            print("[PodcastManager] Failed to toggle star: \(error)")
            return episode.isStarred
        }
    }

    // MARK: - Discover

    /// Try to discover a podcast from a URL (could be a direct RSS feed or a website).
    static func discover(from url: URL) async throws -> PodcastShow {
        let (show, _) = try await RSSPodcastParser.fetchFeed(url: url)
        return show
    }

    /// Search for podcasts using the iTunes Search API.
    static func searchPodcasts(query: String, limit: Int = 20) async throws -> [PodcastDiscoverResult] {
        guard !query.isEmpty else { return [] }

        var components = URLComponents(string: "https://itunes.apple.com/search")!
        components.queryItems = [
            URLQueryItem(name: "term", value: query),
            URLQueryItem(name: "media", value: "podcast"),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "entity", value: "podcast"),
        ]

        guard let url = components.url else { return [] }
        let (data, _) = try await URLSession.shared.data(from: url)
        let response = try JSONDecoder().decode(iTunesSearchResponse.self, from: data)

        return response.results.compactMap { result -> PodcastDiscoverResult? in
            guard let feedURL = result.feedURL, RSSPodcastParser.isHTTPURL(feedURL) else {
                return nil
            }
            var imageURL: URL?
            if let urlString = result.artworkURL600 ?? result.artworkURL100,
               RSSPodcastParser.isHTTPURL(urlString) {
                imageURL = URL(string: urlString)
            }

            let show = PodcastShow(
                id: feedURL,
                title: result.collectionName ?? result.trackName ?? "Unknown",
                author: result.artistName,
                description: result.collectionDescription ?? result.trackDescription,
                imageURL: imageURL,
                category: result.primaryGenreName,
                explicit: result.collectionExplicitness == "explicit",
                link: (result.collectionViewURL ?? result.trackViewURL).flatMap { URL(string: $0) },
                feedURL: feedURL
            )

            return PodcastDiscoverResult(id: feedURL, show: show, source: "directory")
        }
    }

    /// Popular podcasts — iTunes search with a broad term returns ranked results.
    static func topPodcasts(limit: Int = 50) async throws -> [PodcastDiscoverResult] {
        // The old rss.itunes.apple.com charts feed is retired. A broad search
        // still returns a useful popular set with real feed URLs.
        let queries = ["podcast", "news", "comedy", "technology"]
        var seen = Set<String>()
        var results: [PodcastDiscoverResult] = []
        for query in queries {
            let batch = try await searchPodcasts(query: query, limit: min(25, limit))
            for item in batch where seen.insert(item.id).inserted {
                results.append(item)
                if results.count >= limit { return results }
            }
        }
        return results
    }

    static func httpURL(from string: String) -> URL? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard RSSPodcastParser.isHTTPURL(trimmed) else { return nil }
        return URL(string: trimmed)
    }
}

// MARK: - iTunes Search API Response

private struct iTunesSearchResponse: Decodable {
    let results: [iTunesPodcastResult]
}

private struct iTunesPodcastResult: Decodable {
    let collectionId: Int?
    let collectionName: String?
    let trackName: String?
    let artistName: String?
    let collectionDescription: String?
    let trackDescription: String?
    let artworkURL600: String?
    let artworkURL100: String?
    let feedURL: String?
    let collectionViewURL: String?
    let trackViewURL: String?
    let primaryGenreName: String?
    let collectionExplicitness: String?

    enum CodingKeys: String, CodingKey {
        case collectionId, collectionName, trackName, artistName
        case collectionDescription, trackDescription
        case artworkURL600 = "artworkUrl600"
        case artworkURL100 = "artworkUrl100"
        // iTunes uses "Url" (lowercase L), not Swift's "URL".
        case feedURL = "feedUrl"
        case collectionViewURL = "collectionViewUrl"
        case trackViewURL = "trackViewUrl"
        case primaryGenreName, collectionExplicitness
    }
}
