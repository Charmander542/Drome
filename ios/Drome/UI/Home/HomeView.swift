import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.tabPopToRootTrigger) private var tabPopToRootTrigger
    @Environment(\.tabScrollToTopTrigger) private var tabScrollToTopTrigger
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .largeTitle) private var settingsGearSize: CGFloat = 40

    @State private var recentEntries: [RecentPlayEntry] = []
    @State private var homePlaylists: [Playlist] = []
    @State private var newest: [Album] = []
    @State private var dailyMixes: [DailyMix] = []
    @State private var dailyMixesDate: String?
    /// Start true so the rail shows placeholders instead of the generic empty
    /// copy before `.task` assigns a real `mixesError`.
    @State private var mixesLoading = true
    @State private var mixesError: String?
    /// Start true so rails reserve space instead of popping in after network.
    @State private var isLoading = true
    @State private var error: String?
    @State private var showSettings = false
    @Environment(\.isWideLayout) private var isWideLayout
    @State private var scrollToTopToken = 0
    @State private var showTunePrompt = false
    @State private var showTuneSheet = false
    @State private var screen = ScreenMetrics.window
    @StateObject private var handoffs = HandoffInbox()
    @StateObject private var housemates = HousematesShelf()
    @StateObject private var shelves = HomeShelves()
    @Environment(\.scenePhase) private var scenePhase
    /// Home stays mounted behind the other tabs (MainTabView's ZStack), so
    /// `.task` runs once per login. Aura's TabView reloads Home each time
    /// you come back to it — this is how Drome does the same.
    var isSelected: Bool

    init(isSelected: Bool = true) {
        self.isSelected = isSelected
    }

    private var hasCompanion: Bool { session.wishlist != nil }

    /// New Picks come from the companion; a cached copy shouldn't outlive it.
    private var visibleMixes: [DailyMix] {
        hasCompanion ? dailyMixes : dailyMixes.filter { $0.id != "mfy.newpicks" }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: DromeTheme.Space.stack) {
                    // No wordmark: the Vibe Tuner is the top of Home, its photo
                    // running up under the status bar and the sticky Settings gear.
                    VibePortraitTuner(
                        topInset: screen.top,
                        gearRow: isWideLayout ? 0 : settingsGearSize + 8,
                        height: min(max(screen.height * 0.66, 460), 590))
                    .id("home-top")

                    if showTunePrompt {
                        tunePromptCard
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }

                    // Made for you: time of day + Daily Mix packs (+ New Picks with wishlist).
                    DailyMixRail(
                        mixes: visibleMixes,
                        title: "Made for you",
                        isLoading: mixesLoading,
                        loadError: mixesError,
                        onRetry: { Task { await loadMixes(force: true) } },
                        inbox: handoffs,
                        inboxCard: handoffs.card,
                        inboxUnseen: handoffs.unseen,
                        mixtapes: housemates.mixtapes
                    )

                    if !recentEntries.isEmpty {
                        HorizontalRecentRail(
                            title: "Continue",
                            entries: recentEntries,
                            dailyMixes: visibleMixes)
                    } else if isLoading {
                        HomeRailPlaceholder(title: "Continue")
                    }

                    // Opt-in housemates: what other people on the server have been playing.
                    ForEach(housemates.housemates) { person in
                        HorizontalSongRail(
                            title: "What \(person.displayName)'s been playing",
                            songs: person.plays.map(\.song))
                    }

                    if !homePlaylists.isEmpty {
                        HorizontalPlaylistRail(title: "Playlists", playlists: homePlaylists)
                    } else if isLoading {
                        HomeRailPlaceholder(title: "Playlists")
                    }

                    if !newest.isEmpty {
                        HorizontalAlbumRail(
                            title: "New in your library",
                            albums: newest,
                            seeAllDestination: {
                                AnyView(AlbumsFullListView(
                                    title: "New in your library", albums: newest))
                            })
                    } else if isLoading {
                        HomeRailPlaceholder(title: "New in your library")
                    }

                    if shelves.favoriteArtists.count >= FavoriteArtists.minimum {
                        FavoriteArtistsRail(
                            title: "Your favorite artists",
                            artists: shelves.favoriteArtists)
                    }

                    if !shelves.randomAlbums.isEmpty {
                        HorizontalAlbumRail(title: "Random albums", albums: shelves.randomAlbums)
                    } else if shelves.dealingRandom {
                        HomeRailPlaceholder(title: "Random albums")
                    }

                    if let error, recentEntries.isEmpty && newest.isEmpty {
                        if dynamicTypeSize.isAccessibilitySize {
                            ErrorStateView(message: error, expandsToFill: false) {
                                Task { await loadAll(force: true) }
                            }
                        } else {
                            ErrorStateView(message: error) {
                                Task { await loadAll(force: true) }
                            }
                        }
                    } else if !isLoading && recentEntries.isEmpty
                                && newest.isEmpty && dailyMixes.isEmpty {
                        if dynamicTypeSize.isAccessibilitySize {
                            EmptyStateView(title: "Your library is empty",
                                           message: "Add music to Navidrome and pull to refresh.")
                                .padding(.vertical, 24)
                        } else {
                            EmptyStateView(title: "Your library is empty",
                                           message: "Add music to Navidrome and pull to refresh.")
                                .frame(height: 220)
                        }
                    }
                }
                .padding(.top, 0)
                .padding(.bottom, 12)
                // Cross-fade content into reserved rails — avoid layout animation jumps.
                .animation(nil, value: isLoading)
                .animation(nil, value: recentEntries.count)
                .animation(nil, value: homePlaylists.count)
                .animation(nil, value: newest.count)
                .animation(nil, value: dailyMixes.count)
                .animation(nil, value: shelves.favoriteArtists.count)
                .animation(nil, value: shelves.randomAlbums.count)
            }
            .onChange(of: shelves.favoriteArtists) { _, artists in
                warmFavoriteArtistPhotos(artists)
            }
            .onChange(of: scrollToTopToken) { _, _ in
                withAnimation(.easeOut(duration: 0.25)) {
                    proxy.scrollTo("home-top", anchor: .top)
                }
            }
        }
        .onGeometryChange(for: ScreenMetrics.self) { proxy in
            ScreenMetrics(
                top: proxy.safeAreaInsets.top,
                height: proxy.size.height + proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom)
        } action: { screen = $0 }
        .overlay(alignment: .topTrailing) {
            // The iPad / Mac sidebar has its own Settings row.
            if !isWideLayout {
                stickySettingsButton
            }
        }
        .task(id: session.id) { await loadAll(force: false) }
        .refreshable {
            // Its own task: SwiftUI cancels the refresh's task when a rail
            // changes mid-refresh (a new Random albums deal), which silently
            // dropped whatever was still loading.
            await Task { await loadAll(force: true) }.value
        }
        .onChange(of: scenePhase) { _, phase in
            // Pick up songs sent while the app was in the background.
            guard phase == .active else { return }
            Task { await handoffs.refresh(session.wishlist, sessionKey: session.account.userKey) }
            Task { await housemates.refresh(session) }
            // "New in your library" used to load once per launch; songs added
            // while the app stayed alive never showed up. The 60s cache
            // throttle in loadHome keeps this cheap.
            Task { await loadHome(force: false) }
            // Swap the time-of-day / season / weather card if the clock, the
            // calendar or the sky moved on while the app sat in the background
            // (a no-op when nothing did; weather is read at most hourly).
            Task { await loadMixes(force: false) }
            Task { await shelves.refreshFavorites(session) }
        }
        .onChange(of: isSelected) { _, selected in
            // Back on Home: pick up albums added since (60 s throttle in loadHome).
            guard selected else { return }
            Task { await loadHome(force: false) }
            Task { await shelves.refreshFavorites(session) }
        }
        .task(id: isSelected && scenePhase == .active) {
            // Sitting on Home with the app open: check now and then, so new
            // downloads show up without leaving the tab.
            guard isSelected, scenePhase == .active else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 180_000_000_000)
                guard !Task.isCancelled else { return }
                await loadHome(force: false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dromeListenCatalogChanged)
            .debounce(for: .seconds(1), scheduler: RunLoop.main)) { _ in
            // New meditation packs / books found: drop them from what's on
            // screen now, then let the shelf rebuild without them.
            let listen = NonMusicCatalog.shared
            newest = listen.music(newest)
            dailyMixes = listen.music(dailyMixes)
            shelves.dropListen()
            recentEntries = recentEntries.filter { entry in
                switch entry {
                case .song(let song): return !listen.contains(song)
                case .album(let id, _, _): return !listen.contains(albumID: id)
                default: return true
                }
            }
            Task { await loadMixes(force: false) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dromeMadeForYouRebuilt)) { note in
            // Settings changed what the shelf holds (weather on, packs off…):
            // show the rebuilt shelf as it is, even if it has fewer packs.
            guard note.userInfo?["userKey"] as? String == session.account.userKey,
                  let built = note.userInfo?["mixes"] as? [DailyMix] else { return }
            applySettingsShelf(built)
        }
        .onReceive(NotificationCenter.default.publisher(for: .dromeLibraryIndexUpdated)) { note in
            // Navidrome finished a scan with new music — refetch newest now.
            let key = note.userInfo?["serverKey"] as? String
            guard key == nil || key == session.account.serverKey else { return }
            Task { await loadHome(force: true) }
        }
        .onChange(of: tabPopToRootTrigger) { _, trigger in
            guard trigger > 0 else { return }
            dismissHomeSheets()
        }
        .onChange(of: tabScrollToTopTrigger) { _, trigger in
            guard trigger > 0 else { return }
            dismissHomeSheets()
            scrollToTopToken += 1
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showTuneSheet, onDismiss: refreshTunePrompt) {
            NavigationStack {
                TuneTasteView(presentedAsSheet: true)
            }
            .dromeSession(session)
            .environmentObject(env)
            .presentationDragIndicator(.visible)
            .presentationBackground(Color.black)
        }
        .sheet(isPresented: $showSettings, onDismiss: {
            // Sharing may have just been turned on or off.
            Task { await housemates.refresh(session) }
        }) {
            SettingsView()
                .dromeSession(session)
                .environmentObject(env)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(28)
                // Avoid the post-present content inset settle that nudges the page down.
                .presentationContentInteraction(.scrolls)
                .presentationBackground(DromeTheme.background)
        }
    }

    /// Fixed top-trailing Settings — does not scroll with Home content.
    private var stickySettingsButton: some View {
        Button {
            showSettings = true
        } label: {
            Image(systemName: "gearshape.circle.fill")
                .font(.system(size: settingsGearSize, weight: .regular))
                .symbolRenderingMode(.palette)
                .foregroundStyle(DromeTheme.accent, DromeTheme.elevated.opacity(0.94))
                .padding(4)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .padding(.trailing, 12)
        .padding(.top, 0)
        .accessibilityIdentifier("drome.home.settings")
        .accessibilityLabel("Settings")
    }

    /// The status bar's height and the whole screen's, which size the tuner.
    private struct ScreenMetrics: Equatable {
        var top: CGFloat
        var height: CGFloat

        /// The key window's, until Home's first layout reports its own.
        static var window: ScreenMetrics {
            let window = UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.keyWindow }
                .first
            return ScreenMetrics(top: window?.safeAreaInsets.top ?? 59,
                                 height: window?.bounds.height ?? 852)
        }
    }

    private func dismissHomeSheets() {
        showSettings = false
        showTuneSheet = false
    }

    private func loadAll(force: Bool) async {
        // Aura Home pattern: paint disk snapshot first, refresh in parallel,
        // skip network within TTL unless pull-to-refresh.
        async let home: Void = loadHome(force: force)
        async let mixes: Void = loadMixes(force: force)
        async let inbox: Void = handoffs.refresh(session.wishlist, sessionKey: session.account.userKey)
        async let shelf: Void = housemates.refresh(session)
        async let library: Void = shelves.load(session, force: force)
        await home
        await mixes
        await inbox
        await shelf
        await library
        warmFavoriteArtistPhotos(shelves.favoriteArtists)
        refreshTunePrompt()
    }

    /// New listener on this account (no plays, ratings or picks yet).
    private func refreshTunePrompt() {
        let key = TastePreferences.tunePromptDismissedKey(userKey: session.account.userKey)
        let memory = session.ratings.memory
        let show = !UserDefaults.standard.bool(forKey: key)
            && !memory.hasSignal && !memory.hasTuning
            && session.ratings.ratings.count < 12
        guard show != showTunePrompt else { return }
        withAnimation(.snappy) { showTunePrompt = show }
    }

    private func dismissTunePrompt() {
        UserDefaults.standard.set(
            true, forKey: TastePreferences.tunePromptDismissedKey(userKey: session.account.userKey))
        withAnimation(.snappy) { showTunePrompt = false }
    }

    private var tunePromptCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "slider.horizontal.3")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(DromeTheme.accent)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Tune your taste")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text("Sharing this library? Pick the genres and artists you like, and shuffle and your mixes will lean toward your music.")
                        .font(.footnote)
                        .foregroundStyle(DromeTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button {
                    dismissTunePrompt()
                } label: {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(DromeTheme.muted)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Not now")
            }
            Button {
                showTuneSheet = true
            } label: {
                Text("Get started")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(DromeTheme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.leading, 40)
        }
        .padding(14)
        .background(DromeTheme.elevated, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, DromeTheme.Space.screen)
        .accessibilityIdentifier("drome.home.tune-prompt")
    }

    private func loadHome(force: Bool) async {
        error = nil
        let userKey = session.account.userKey
        let serverKey = session.account.serverKey
        let db = AppEnvironment.shared.database

        // Paint Continue + cached playlists/newest before any network wait.
        let recent = await Task.detached(priority: .utility) {
            (try? db.recentPlayEntries(userKey: userKey, limit: 40)) ?? []
        }.value
        let listen = NonMusicCatalog.shared
        recentEntries = recent.filter { entry in
            switch entry {
            case .playlist(let id, let name, _):
                return !PlaylistOrderStore.isHidden(id, userKey: userKey)
                    && !PlaylistOrderStore.isHiddenName(name, userKey: userKey)
            // Meditations / books live on the Listen tab.
            case .song(let song):
                return !listen.contains(song)
            case .album(let id, _, _):
                return !listen.contains(albumID: id)
            default:
                return true
            }
        }

        if let cachedLists = LibraryListCatalog.playlists(serverKey: serverKey),
           !cachedLists.isEmpty {
            let visible = cachedLists.filter {
                !PlaylistOrderStore.isHidden($0, userKey: userKey)
            }
            homePlaylists = Self.rankedHomePlaylists(visible, recent: recent)
        }
        var newestSavedAt: Date?
        if let cachedNewest = HomeRailCache.newest(serverKey: serverKey),
           !cachedNewest.albums.isEmpty {
            newest = cachedNewest.albums
            newestSavedAt = cachedNewest.savedAt
        }

        let paintedFromCache = !homePlaylists.isEmpty || !newest.isEmpty || !recent.isEmpty
        isLoading = !paintedFromCache
        defer { isLoading = false }

        // Aura `applyCache`: warm art as soon as rails exist so cards aren't grey.
        if paintedFromCache {
            warmHomeCovers(recent: recent, albums: newest, playlists: homePlaylists)
        }

        // Aura 60s throttle — keep the snapshot unless the user pulled.
        if !force, paintedFromCache, let savedAt = newestSavedAt,
           HomeRailCache.isFresh(savedAt) {
            DromeDiagnostics.logNetwork(
                "home newest: kept (\(Int(Date().timeIntervalSince(savedAt)))s old)")
            return
        }

        do {
            // Short timeouts — session defaults are 180s for streaming and would
            // leave Home hung forever on a wedged host.
            async let n = session.client.albumList(type: .newest, size: 20, timeout: 12)
            async let p = session.client.playlists(timeout: 12)
            let (fetched, lists) = try await (n, p)
            var neu = fetched
            // Songs from your wishlist join albums you may already have, and
            // Navidrome only dates an album by when it first appeared — put
            // the albums they just landed in up front.
            if let wishlist = session.wishlist {
                let arrived = await WishlistArrivals.albums(
                    wishlist: wishlist, library: session.client, serverKey: serverKey)
                if !arrived.isEmpty {
                    neu = NewInLibrary.merge(
                        arrived: arrived,
                        newest: fetched.map { (item: $0, at: NewInLibrary.date($0.created)) },
                        id: \.id)
                }
            }
            DromeDiagnostics.logNetwork(
                "home newest: fetched \(fetched.count), showing \(neu.count), first “\(neu.first?.name ?? "-")”\(force ? " (forced)" : "")")
            newest = neu
            HomeRailCache.storeNewest(neu, serverKey: serverKey)
            LibraryListCatalog.storePlaylists(lists, serverKey: serverKey)
            let visible = lists.filter {
                !PlaylistOrderStore.isHidden($0, userKey: userKey)
            }
            homePlaylists = Self.rankedHomePlaylists(visible, recent: recent)
            warmHomeCovers(recent: recent, albums: neu, playlists: homePlaylists)
        } catch is CancellationError {
            return
        } catch {
            // Keep cached rails; only surface an error when nothing painted.
            if newest.isEmpty && homePlaylists.isEmpty && recentEntries.isEmpty {
                self.error = error.localizedDescription
            }
        }
    }

    private func loadMixes(force: Bool) async {
        let userKey = session.account.userKey

        // Instant paint from on-device shelf / Home disk rail.
        if dailyMixes.isEmpty {
            let local = MadeForYouStore.cached(userKey: userKey)
            let disk = HomeRailCache.mixes(userKey: userKey)
            // Prefer current shelf ids; skip legacy vibe/genre/Nonstop cards.
            let usable: ([DailyMix]) -> [DailyMix] = { mixes in
                mixes.filter { MadeForYouStore.isShelfCard($0.id) }
            }
            let seedLocal = usable(local)
            let seedDisk = usable(disk?.mixes ?? [])
            // Meditation / book tracks never paint, even from an old shelf;
            // one saved in an older card order paints in today's.
            let seed = MadeForYouStore.shelfOrder(
                NonMusicCatalog.shared.music(!seedLocal.isEmpty ? seedLocal : seedDisk))
            if !seed.isEmpty {
                // Paint the cached shelf as-is — OOR filtering must not drop cards.
                dailyMixes = seed
                dailyMixesDate = disk?.date
                    ?? MadeForYouStore.Daypart.current.rawValue
                mixesLoading = false
                mixesError = nil
                warmMixCovers(seed)
            } else {
                mixesLoading = true
            }
        }
        defer { mixesLoading = false }

        // Stick with the painted shelf unless pull-to-refresh or the MFY cache is stale.
        if !force, !dailyMixes.isEmpty,
           dailyMixes.contains(where: {
               MadeForYouStore.isShelfCard($0.id) && $0.id != "mfy.newpicks"
           }),
           MadeForYouStore.generatedAt(userKey: userKey) != nil,
           !(MadeForYouStore.cached(userKey: userKey).isEmpty) {
            // Still allow a quiet time-of-day / season / weather / New Picks patch
            // without reshuffling packs.
            let built = await MadeForYouStore.refreshIfNeeded(session: session)
            applyMixesIfStable(built)
            return
        }

        if session.rotation.songIDs.isEmpty {
            Task { await session.rotation.refresh() }
        }

        let built = force
            ? await MadeForYouStore.regenerate(session: session)
            : await MadeForYouStore.refreshIfNeeded(session: session)
        if !built.isEmpty {
            applyMixesIfStable(built)
            return
        }

        guard dailyMixes.isEmpty else { return }
        mixesError = MadeForYouPreferences.anyShelfEnabled
            ? "No mixes yet"
            : "Turn on mixes in Settings → Made for you"
    }

    /// Update the rail only when the shelf identity is meaningfully better — never
    /// flash away Daily Mix packs because OOR / network flake shrunk the list.
    private func applyMixesIfStable(_ built: [DailyMix]) {
        let next = built.filter { MadeForYouStore.isShelfCard($0.id) }
        guard !next.isEmpty else { return }

        let previousPacks = dailyMixes.filter { $0.id.hasPrefix("daily-") }.count
        let nextPacks = next.filter { $0.id.hasPrefix("daily-") }.count
        // Don't replace a healthy pack rail with a thinner one mid-session
        // (unless the old packs carried meditations / books).
        let listen = NonMusicCatalog.shared
        let oldHadListen = dailyMixes.contains { $0.songs.contains(where: listen.contains) }
        if !dailyMixes.isEmpty, nextPacks < previousPacks, previousPacks > 0, !oldHadListen {
            // Take the new time-of-day / season / weather / New Picks cards
            // while keeping the existing packs.
            let merged = MadeForYouStore.shelfOrder(
                dailyMixes.filter { $0.id.hasPrefix("daily-") }
                    + next.filter { !$0.id.hasPrefix("daily-") })
            if merged.map(\.id) != dailyMixes.map(\.id)
                || merged.map(\.contentSignature) != dailyMixes.map(\.contentSignature) {
                dailyMixes = merged
                dailyMixesDate = MadeForYouStore.Daypart.current.rawValue
                warmMixCovers(merged)
            }
            mixesError = nil
            return
        }

        if next.map(\.id) == dailyMixes.map(\.id),
           next.map(\.contentSignature) == dailyMixes.map(\.contentSignature) {
            mixesError = nil
            return
        }

        dailyMixes = next
        dailyMixesDate = MadeForYouStore.Daypart.current.rawValue
        mixesError = nil
        warmMixCovers(next)
    }

    /// A shelf rebuilt for a settings change. A failed rebuild hands back the
    /// old shelf, so an empty one means every card is off.
    private func applySettingsShelf(_ built: [DailyMix]) {
        let next = built.filter { MadeForYouStore.isShelfCard($0.id) }
        guard next.map(\.id) != dailyMixes.map(\.id)
            || next.map(\.contentSignature) != dailyMixes.map(\.contentSignature) else { return }
        dailyMixes = next
        dailyMixesDate = MadeForYouStore.Daypart.current.rawValue
        mixesError = next.isEmpty
            ? (MadeForYouPreferences.anyShelfEnabled
                ? "No mixes yet" : "Turn on mixes in Settings → Made for you")
            : nil
        warmMixCovers(next)
    }

    private func warmMixCovers(_ mixes: [DailyMix]) {
        let mixCovers = mixes.flatMap { $0.coverArtIds.prefix(4) }
        let mixURLs = mixCovers.compactMap { session.artworkURL(id: $0, size: 300) }
        ImageLoader.shared.prefetch(mixURLs, limit: 24, priority: .userInitiated)
    }

    /// Prefer recently played playlists, then frequently updated / larger ones.
    private static func rankedHomePlaylists(_ playlists: [Playlist],
                                            recent: [RecentPlayEntry]) -> [Playlist] {
        var recentIDs: [String] = []
        var seen = Set<String>()
        for entry in recent {
            if case .playlist(let id, _, _) = entry, seen.insert(id).inserted {
                recentIDs.append(id)
            }
        }
        let byID = Dictionary(uniqueKeysWithValues: playlists.map { ($0.id, $0) })
        var ordered: [Playlist] = recentIDs.compactMap { byID[$0] }
        let rest = playlists
            .filter { !seen.contains($0.id) && $0.name != RotationManager.playlistName }
            .sorted { a, b in
                let ac = a.songCount ?? 0
                let bc = b.songCount ?? 0
                if ac != bc { return ac > bc }
                return (a.changed ?? "") > (b.changed ?? "")
            }
        ordered.append(contentsOf: rest)
        return Array(ordered.prefix(20))
    }

    /// Start the covers that are about to be on screen before the rails mount.
    private func warmHomeCovers(recent: [RecentPlayEntry], albums: [Album], playlists: [Playlist]) {
        var urls: [URL] = []
        func add(_ id: String?) {
            guard let url = session.artworkURL(id: id, size: 300) else { return }
            urls.append(url)
        }
        for album in albums.prefix(14) {
            add(album.coverArt ?? album.id)
        }
        // Playlist cards ask for 400 px. Warming 300 made Navidrome resize a
        // cover the card never shows, then the card waited on a second resize.
        func addPlaylist(_ id: String?) {
            guard let url = session.artworkURL(id: id, size: PlaylistArtwork.requestSize) else { return }
            urls.append(url)
        }
        for playlist in playlists.prefix(14) {
            addPlaylist(PlaylistCoverStore.serverCoverID(
                coverArt: playlist.coverArt, playlistID: playlist.id))
        }
        for entry in recent.prefix(14) {
            switch entry {
            case .song(let song):
                add(song.coverArt ?? song.albumId ?? song.id)
            case .album(_, _, let song), .mix(_, _, let song, _):
                add(song.coverArt ?? song.albumId ?? song.id)
            case .playlist(let id, _, _):
                // Same id as the playlist card / detail hero — not the seed track.
                addPlaylist(PlaylistCoverStore.serverCoverID(coverArt: nil, playlistID: id))
            }
        }
        ImageLoader.shared.prefetch(urls, limit: 40, priority: .userInitiated)
    }

    /// Favorite-artist circles ask Navidrome for a 600 px photo, and the
    /// first request can wait on an artist-image lookup. Start those as soon
    /// as the rail knows which picture it will show.
    private func warmFavoriteArtistPhotos(_ artists: [FavoriteArtist]) {
        let pixels = FavoriteArtistPhoto.requestPixels(forSide: FavoriteArtistsRail.photoSide)
        let urls = artists.prefix(FavoriteArtists.limit).compactMap { artist -> URL? in
            if let photo = artist.photo, !photo.isEmpty {
                return session.artworkURL(id: photo, size: pixels)
            }
            guard artist.photoChecked, let cover = artist.cover, !cover.isEmpty else { return nil }
            return session.artworkURL(id: cover, size: pixels)
        }
        ImageLoader.shared.prefetch(urls, limit: FavoriteArtists.limit, priority: .utility)
    }

    /// Drop Out of Rotation tracks from mixes; keep the mix card even if short.
}

/// Horizontal rail skeleton — same footprint as album/playlist/continue cards.
struct HomeRailPlaceholder: View {
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            Text(title)
                .font(DromeTheme.headlineFont)
                .padding(.horizontal, DromeTheme.Space.screen)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: DromeTheme.Space.rail) {
                    ForEach(0..<4, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: 8) {
                            RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous)
                                .fill(DromeTheme.elevated2)
                                .aspectRatio(1, contentMode: .fit)
                            RoundedRectangle(cornerRadius: 3)
                                .fill(DromeTheme.elevated2)
                                .frame(width: 100, height: 12)
                            RoundedRectangle(cornerRadius: 3)
                                .fill(DromeTheme.elevated2)
                                .frame(width: 80, height: 10)
                        }
                        .frame(width: 148, alignment: .topLeading)
                        .redacted(reason: .placeholder)
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
            }
            .dromeIgnoreMiniPlayerScrollMargin()
        }
        .accessibilityHidden(true)
    }
}

/// Companion Discover inbox — preview first, add to wishlist when you want it.
/// Never auto-downloads into the library.
struct DiscoverPlaylistRail: View {
    @EnvironmentObject private var session: AppSession

    @State private var picks: [OutsidePick] = []
    @State private var added: Set<String> = []
    @State private var failed: Set<String> = []
    @State private var previewBusy: Set<String> = []
    @State private var isLoading = true
    @State private var didLoad = false

    var body: some View {
        Group {
            if isLoading && !didLoad {
                discoverPlaceholder
            } else if !picks.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Discover")
                            .font(DromeTheme.headlineFont)
                        Text("New for you — preview, then add if you want it in the library.")
                            .font(.caption)
                            .foregroundStyle(DromeTheme.muted)
                    }
                    .padding(.horizontal, 16)

                    VStack(spacing: 0) {
                        ForEach(Array(picks.enumerated()), id: \.element.id) { index, pick in
                            HStack(spacing: 12) {
                                RemoteImage(url: URL(string: pick.coverUrl ?? ""))
                                    .frame(width: 48, height: 48)
                                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(pick.title)
                                        .font(DromeTheme.rowTitle)
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    Text(pick.artist)
                                        .font(.caption)
                                        .foregroundStyle(DromeTheme.muted)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                Button {
                                    Task { await get(pick) }
                                } label: {
                                    Group {
                                        if added.contains(pick.id) {
                                            Image(systemName: "checkmark")
                                                .font(.subheadline.weight(.bold))
                                                .foregroundStyle(.white)
                                                .frame(width: 32, height: 32)
                                                .background(DromeTheme.accent, in: Circle())
                                        } else if failed.contains(pick.id) {
                                            Image(systemName: "arrow.clockwise")
                                                .font(.subheadline.weight(.bold))
                                                .foregroundStyle(.white)
                                                .frame(width: 32, height: 32)
                                                .background(DromeTheme.accent.opacity(0.85), in: Circle())
                                        } else {
                                            Image(systemName: "plus")
                                                .font(.subheadline.weight(.bold))
                                                .foregroundStyle(.white)
                                                .frame(width: 32, height: 32)
                                                .background(DromeTheme.accent, in: Circle())
                                        }
                                    }
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .disabled(added.contains(pick.id))
                                .accessibilityLabel(
                                    added.contains(pick.id) ? "Added to Wishlist"
                                        : (failed.contains(pick.id) ? "Retry add" : "Add to Wishlist"))
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                Task { await playDiscover(from: index) }
                            }
                            .opacity(previewBusy.contains("playlist") ? 0.55 : 1)
                        }
                    }
                }
            }
        }
        .task(id: session.id) { await load() }
    }

    private var discoverPlaceholder: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Discover")
                    .font(DromeTheme.headlineFont)
                Text("New for you — preview, then add if you want it in the library.")
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
            }
            .padding(.horizontal, 16)
            VStack(spacing: 0) {
                ForEach(0..<3, id: \.self) { _ in
                    HStack(spacing: 12) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(DromeTheme.elevated2)
                            .frame(width: 48, height: 48)
                        VStack(alignment: .leading, spacing: 6) {
                            RoundedRectangle(cornerRadius: 3)
                                .fill(DromeTheme.elevated2)
                                .frame(width: 140, height: 12)
                            RoundedRectangle(cornerRadius: 3)
                                .fill(DromeTheme.elevated2)
                                .frame(width: 90, height: 10)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
            }
            .redacted(reason: .placeholder)
        }
        .accessibilityHidden(true)
    }

    private func load() async {
        defer {
            isLoading = false
            didLoad = true
        }
        guard let client = session.wishlist else {
            picks = []
            return
        }
        isLoading = true
        if let inbox = try? await client.discoverPicks(), !inbox.isEmpty {
            picks = inbox
            return
        }
        if session.ratings.memory.topPlayedArtists(limit: 1).isEmpty {
            await session.ratings.rebuildMemory()
        }
        let artists = session.ratings.memory.topPlayedArtists(limit: 6)
        picks = (try? await client.outsidePicks(artists: artists)) ?? []
    }

    /// Resolve Deezer previews for the Discover list and queue them in order
    /// from the tapped index (playlist-style — not a lone preview).
    private func playDiscover(from startIndex: Int) async {
        guard picks.indices.contains(startIndex) else { return }
        guard !previewBusy.contains("playlist") else { return }
        previewBusy.insert("playlist")
        defer { previewBusy.remove("playlist") }

        let snapshot = picks
        var resolved: [Song?] = Array(repeating: nil, count: snapshot.count)
        await withTaskGroup(of: (Int, Song?).self) { group in
            for (i, pick) in snapshot.enumerated() {
                group.addTask {
                    let link = pick.spotifyUrl.isEmpty
                        ? "https://open.spotify.com/track/\(pick.spotifyId)"
                        : pick.spotifyUrl
                    let song = await DeezerCatalog.previewSong(
                        title: pick.title,
                        artist: pick.artist,
                        album: pick.album,
                        coverURL: pick.coverUrl,
                        spotifyURL: link,
                        spotifyId: pick.spotifyId)
                    return (i, song)
                }
            }
            for await (i, song) in group {
                resolved[i] = song
            }
        }

        let songs = resolved.compactMap { $0 }
        guard !songs.isEmpty else { return }
        // Map tapped pick → first resolvable song at or after that index.
        var startAt = 0
        if let song = resolved[startIndex] {
            startAt = songs.firstIndex(where: { $0.id == song.id }) ?? 0
        } else if startIndex + 1 < resolved.count {
            for i in (startIndex + 1)..<resolved.count {
                if let song = resolved[i],
                   let idx = songs.firstIndex(where: { $0.id == song.id }) {
                    startAt = idx
                    break
                }
            }
        }
        session.player.play(
            songs, startAt: startAt,
            context: PlaybackContext(label: "Discover", kind: .search))
        NowPlayingPresenter.open()
    }

    private func get(_ pick: OutsidePick) async {
        guard let client = session.wishlist else { return }
        let link = pick.spotifyUrl.isEmpty
            ? "https://open.spotify.com/track/\(pick.spotifyId)"
            : pick.spotifyUrl
        do {
            _ = try await client.add(spotifyLink: link)
            added.insert(pick.id)
            failed.remove(pick.id)
        } catch {
            failed.insert(pick.id)
        }
    }
}
