import SwiftUI

/// Main Podcasts view — cover-coloured "New Episodes" cards, then starred,
/// in-progress and downloaded rails, shows to try, then subscriptions.
struct PodcastsView: View {
    @Environment(\.dromeAccent) private var accent
    @EnvironmentObject private var podcastManager: PodcastManager
    @EnvironmentObject private var podcastPlayer: PodcastPlayer
    @EnvironmentObject private var podcastDownloads: PodcastDownloadManager
    @Environment(\.tabPopToRootTrigger) private var tabPopToRootTrigger
    @Environment(\.tabScrollToTopTrigger) private var tabScrollToTopTrigger
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var isRefreshing = false
    @State private var scrollToTopToken = 0
    /// A show opened from a New Episodes card.
    @State private var openedShow: PodcastShow?
    /// Bumped by "Mark as Played": saving a position doesn't publish anything,
    /// and the cards and rails need to drop the episode.
    @State private var playedRevision = 0

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    Color.clear.frame(height: 0).id("podcasts-top")

                    if let message = podcastPlayer.errorMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .padding(.horizontal, 16)
                            .padding(.top, 8)
                    }

                    let _ = podcastManager.starsRevision
                    let _ = playedRevision
                    let fresh = newEpisodes
                    if !fresh.isEmpty {
                        newEpisodesSection(fresh)
                    }

                    let starred = podcastManager.starredEpisodes()
                    if !starred.isEmpty {
                        starredSection(starred)
                    }

                    let inProgress = podcastManager.inProgressEpisodes()
                    if !inProgress.isEmpty {
                        inProgressSection(inProgress)
                    }

                    let saved = podcastDownloads.unfinished + podcastDownloads.downloaded
                    if !saved.isEmpty {
                        downloadedSection(saved)
                    }

                    if podcastManager.subscribedShows.isEmpty {
                        emptyState
                        PodcastRecsRail()
                    } else {
                        PodcastRecsRail()
                        subscriptionsSection
                    }
                }
            }
            .onChange(of: scrollToTopToken) { _, _ in
                withAnimation(.easeOut(duration: 0.25)) {
                    proxy.scrollTo("podcasts-top", anchor: .top)
                }
            }
        }
        .navigationDestination(item: $openedShow) { show in
            PodcastShowView(show: show)
                .environmentObject(podcastManager)
                .environmentObject(podcastPlayer)
        }
        // A shared show opened from a link.
        .onAppear {
            if let show = ListenRoutes.takePodcast() { openedShow = show }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dromeOpenListenItem)) { _ in
            if let show = ListenRoutes.takePodcast() { openedShow = show }
        }
        .navigationTitle("Podcasts")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                NavigationLink {
                    PodcastFinderView()
                        .environmentObject(podcastManager)
                        .environmentObject(podcastPlayer)
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel("Find podcasts")
                .accessibilityIdentifier("podcasts-search-button")

                Button {
                    Task { await refreshAll() }
                } label: {
                    if isRefreshing {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(isRefreshing || podcastManager.subscribedShows.isEmpty)
                .accessibilityLabel("Refresh podcasts")
            }
        }
        .onChange(of: tabPopToRootTrigger) { _, trigger in
            guard trigger > 0 else { return }
            scrollToTopToken += 1
        }
        .onChange(of: tabScrollToTopTrigger) { _, trigger in
            guard trigger > 0 else { return }
            scrollToTopToken += 1
        }
        .onAppear {
            // Warm ImageLoader so show → episode list art is instant.
            ImageLoader.shared.prefetch(
                podcastManager.subscribedShows.compactMap(\.imageURL),
                limit: 40)
            PodcastFeedSync.refreshIfNeeded(manager: podcastManager)
        }
    }

    private func refreshAll() async {
        isRefreshing = true
        await podcastManager.refreshAll()
        isRefreshing = false
    }

    // MARK: - New Episodes

    private struct NewEpisode: Identifiable {
        let episode: PodcastEpisode
        let show: PodcastShow
        /// Episode ids are only unique within a feed.
        var id: String { PodcastDownloadManager.key(for: episode) }
    }

    /// Unfinished episodes from the last 60 days: the newest from each show
    /// first, then a second from a show if there's room. Four cards keeps the
    /// rails below within reach.
    private var newEpisodes: [NewEpisode] {
        let now = Date()
        let maxAge: TimeInterval = 60 * 86_400
        let shows = Dictionary(
            podcastManager.subscribedShows.map { ($0.feedURL, $0) },
            uniquingKeysWith: { first, _ in first })
        let rows = podcastManager.latestEpisodes(since: now.addingTimeInterval(-maxAge))
        return ListenPicks.newEpisodes(rows, now: now, maxAge: maxAge, perShow: 2, limit: 4) { row in
            ListenPicks.Episode(
                show: row.episode.showID,
                published: row.episode.pubDate,
                played: ListenPicks.isPlayed(
                    position: row.episode.playbackPosition,
                    duration: row.episode.duration,
                    completed: row.completed),
                isTrailer: row.episode.episodeType?.lowercased() == "trailer")
        }
        .compactMap { row in
            shows[row.episode.showID].map { NewEpisode(episode: row.episode, show: $0) }
        }
    }

    private func newEpisodesSection(_ items: [NewEpisode]) -> some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            Text("New Episodes")
                .font(DromeTheme.headlineFont)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.top, DromeTheme.Space.lg)

            VStack(spacing: DromeTheme.Space.lg) {
                ForEach(items) { item in
                    newEpisodeCard(item)
                }
            }
            .padding(.horizontal, DromeTheme.Space.screen)
        }
    }

    private func newEpisodeCard(_ item: NewEpisode) -> some View {
        let episode = item.episode
        // Show art first: the subscriptions grid has usually cached it.
        let artURL = item.show.imageURL ?? episode.imageURL
        let isCurrent = podcastPlayer.currentEpisode.map(PodcastDownloadManager.key(for:)) == item.id
        let playing = isCurrent && podcastPlayer.isPlaying
        let started = episode.playbackPosition > ListenPicks.startedAfter && !episode.isFullyPlayed
        let action = playing ? "Pause" : (started || isCurrent ? "Resume" : "Play")
        return CoverTintedCard(
            title: episode.title,
            meta: ListenText.episodeMeta(
                show: item.show.title,
                published: episode.pubDate,
                duration: episode.duration),
            description: ListenText.cardText(episode.description, memoKey: item.id),
            coverURL: artURL,
            cacheKey: artURL?.absoluteString ?? item.show.feedURL,
            placeholderSymbol: "headphones",
            progress: started ? episode.progressFraction : nil,
            progressNote: started ? episode.remainingText : nil,
            primary: CoverCardAction(
                title: action,
                systemImage: playing ? "pause.fill" : "play.fill",
                accessibilityLabel: "\(action) \(episode.title)",
                perform: {
                    if isCurrent {
                        podcastPlayer.playPause()
                    } else {
                        podcastPlayer.play(episode, resumeFromSaved: true)
                    }
                }),
            onOpen: { openedShow = item.show },
            openHint: "Opens \(item.show.title)",
            menuItems: {
                Button {
                    _ = podcastManager.toggleStar(episode)
                } label: {
                    Label(
                        episode.isStarred ? "Remove Star" : "Star Episode",
                        systemImage: episode.isStarred ? "star.slash" : "star")
                }
                PodcastDownloadMenuButtons(episode: episode, show: item.show)
                Button {
                    markPlayed(episode)
                } label: {
                    Label("Mark as Played", systemImage: "checkmark.circle")
                }
                Button {
                    if let target = BoopShareTarget.episode(episode, show: item.show) {
                        BoopShare.present(target)
                    }
                } label: {
                    Label("Share Episode", systemImage: "square.and.arrow.up")
                }
            },
            trailing: {
                PodcastEpisodeDownloadButton(episode: episode, show: item.show)
            })
    }

    private func markPlayed(_ episode: PodcastEpisode) {
        podcastManager.savePlaybackPosition(
            for: episode,
            position: episode.duration ?? episode.playbackPosition,
            completed: true)
        playedRevision &+= 1
    }

    // MARK: - Starred

    private func starredSection(_ episodes: [PodcastStore.StarredEpisode]) -> some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            Text("Starred")
                .font(DromeTheme.headlineFont)
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.top, DromeTheme.Space.lg)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DromeTheme.Space.rail) {
                    ForEach(episodes) { item in
                        starredCard(item)
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
            }
            .dromeIgnoreMiniPlayerScrollMargin()
        }
    }

    private func starredCard(_ item: PodcastStore.StarredEpisode) -> some View {
        let show = podcastManager.subscribedShows.first(where: { $0.feedURL == item.episode.showID })
        let artURL = show?.imageURL ?? item.episode.imageURL

        return Button {
            podcastPlayer.play(item.episode, resumeFromSaved: true)
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                ZStack(alignment: .topTrailing) {
                    RemoteImage(
                        url: artURL,
                        placeholderSymbol: "headphones",
                        holdImageWhileLoading: true)
                        .frame(width: 148, height: 148)
                        .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous))

                    Image(systemName: "star.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.black)
                        .padding(6)
                        .background(DromeTheme.accent, in: Circle())
                        .padding(8)
                }
                .frame(width: 148, height: 148)

                Text(item.episode.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .frame(width: 148, height: 32, alignment: .topLeading)

                Text(show?.title ?? " ")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: 148, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(role: .destructive) {
                _ = podcastManager.toggleStar(item.episode)
            } label: {
                Label("Remove Star", systemImage: "star.slash")
            }
        }
    }

    // MARK: - In Progress

    private func inProgressSection(_ episodes: [PodcastStore.InProgressEpisode]) -> some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            Text("In Progress")
                .font(DromeTheme.headlineFont)
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.top, DromeTheme.Space.lg)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DromeTheme.Space.rail) {
                    ForEach(episodes) { item in
                        inProgressCard(item)
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
            }
            .dromeIgnoreMiniPlayerScrollMargin()
        }
    }

    private func inProgressCard(_ item: PodcastStore.InProgressEpisode) -> some View {
        let show = podcastManager.subscribedShows.first(where: { $0.feedURL == item.episode.showID })
        // Prefer show art — already cached from the subscriptions grid.
        let artURL = show?.imageURL ?? item.episode.imageURL

        return Button {
            podcastPlayer.play(item.episode, resumeFromSaved: true)
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                ZStack {
                    RemoteImage(
                        url: artURL,
                        placeholderSymbol: "headphones",
                        holdImageWhileLoading: true)
                        .frame(width: 148, height: 148)
                        .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous))

                    Circle()
                        .fill(.ultraThinMaterial)
                        .frame(width: 44, height: 44)
                        .overlay {
                            Image(systemName: "play.fill")
                                .font(.body.weight(.bold))
                                .foregroundStyle(.white)
                                .offset(x: 1)
                        }
                }
                .frame(width: 148, height: 148)

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.14))
                        Capsule()
                            .fill(DromeTheme.accent)
                            .frame(width: max(4, geo.size.width * item.episode.progressFraction))
                    }
                }
                .frame(width: 148, height: 4)

                Text(item.episode.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .frame(width: 148, height: 32, alignment: .topLeading)

                Text(show?.title ?? " ")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: 148, alignment: .leading)

                Text(item.episode.remainingText ?? " ")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(item.episode.remainingText == nil ? .clear : DromeTheme.accent)
                    .lineLimit(1)
                    .frame(width: 148, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Downloaded

    private func downloadedSection(_ items: [PodcastDownload]) -> some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            Text("Downloaded")
                .font(DromeTheme.headlineFont)
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.top, DromeTheme.Space.lg)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DromeTheme.Space.rail) {
                    ForEach(items) { item in
                        downloadedCard(item)
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
            }
            .dromeIgnoreMiniPlayerScrollMargin()
        }
    }

    private func downloadedCard(_ item: PodcastDownload) -> some View {
        let show = podcastManager.subscribedShows.first(where: { $0.feedURL == item.episode.showID })
        return Button {
            podcastPlayer.play(item.episode, resumeFromSaved: true)
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                ZStack(alignment: .topTrailing) {
                    RemoteImage(
                        url: podcastDownloads.artURL(for: item),
                        placeholderSymbol: "headphones",
                        holdImageWhileLoading: true)
                        .frame(width: 148, height: 148)
                        .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous))

                    Group {
                        if item.isDone {
                            Image(systemName: "arrow.down")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.black)
                                .padding(6)
                                .background(DromeTheme.accent, in: Circle())
                        } else if item.failed {
                            Image(systemName: "exclamationmark")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.black)
                                .padding(6)
                                .background(Color.orange, in: Circle())
                        } else {
                            PodcastDownloadRing(
                                key: item.key,
                                progress: podcastDownloads.progress,
                                tint: DromeTheme.accent,
                                side: 24)
                                .padding(3)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                    }
                    .padding(8)
                }
                .frame(width: 148, height: 148)

                Text(item.episode.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .frame(width: 148, height: 32, alignment: .topLeading)

                Text(item.showTitle ?? show?.title ?? " ")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: 148, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            PodcastDownloadMenuButtons(episode: item.episode, show: show)
        }
    }

    // MARK: - Subscriptions

    private var subscriptionsSection: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            Text("Your Shows")
                .font(DromeTheme.headlineFont)
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.top, DromeTheme.Space.lg)

            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: DromeTheme.Space.lg),
                    GridItem(.flexible(), spacing: DromeTheme.Space.lg),
                ],
                spacing: DromeTheme.Space.lg
            ) {
                ForEach(podcastManager.subscribedShows) { show in
                    NavigationLink {
                        PodcastShowView(show: show)
                            .environmentObject(podcastManager)
                            .environmentObject(podcastPlayer)
                    } label: {
                        showCard(show)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, DromeTheme.Space.screen)
            .padding(.bottom, DromeTheme.Space.lg)
        }
    }

    private func showCard(_ show: PodcastShow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            RemoteImage(
                url: show.imageURL,
                placeholderSymbol: "headphones",
                holdImageWhileLoading: true)
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous))

            Text(show.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(show.author?.isEmpty == false ? (show.author ?? "") : " ")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(show.author?.isEmpty == false ? 1 : 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Empty State

    private var emptyState: some View {
        let ax = dynamicTypeSize.isAccessibilitySize
        return VStack(spacing: 16) {
            Image(systemName: "headphones")
                .font(ax ? .largeTitle : .system(size: 64))
                .foregroundStyle(.secondary)

            Text("No Podcasts Yet")
                .font(.title2.weight(.bold))

            Text("Find shows by name, or paste an RSS feed URL.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            NavigationLink {
                PodcastFinderView()
                    .environmentObject(podcastManager)
                    .environmentObject(podcastPlayer)
            } label: {
                Label("Find Podcasts", systemImage: "magnifyingglass")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DromeTheme.contrastingInk(on: accent))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(accent))
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
        .padding(.bottom, ax ? 24 : 0)
    }
}
