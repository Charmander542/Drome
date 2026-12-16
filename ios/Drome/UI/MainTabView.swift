import SwiftUI
import UIKit

struct MainTabView: View {
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var connectivity: ConnectivityMonitor
    @EnvironmentObject private var podcastManager: PodcastManager
    @EnvironmentObject private var podcastPlayer: PodcastPlayer
    @EnvironmentObject private var audiobookPlayer: AudiobookPlayer
    @EnvironmentObject private var radio: RadioPlayer
    @EnvironmentObject private var meditationPlayer: MeditationPlayer
    @ObservedObject private var accentStore = AccentStore.shared
    @ObservedObject private var identify = IdentifyCenter.shared
    @Environment(\.dromeAccent) private var dromeAccent
    @State private var router = AppNavigationRouter()
    @State private var showNowPlaying = false
    @State private var showPodcastNowPlaying = false
    @State private var showAudiobookNowPlaying = false
    @State private var showRadioNowPlaying = false
    @State private var showMeditationPlayer = false
    @State private var keyboardVisible = false
    /// Measured height of the floating mini player. Falls back to the 76pt
    /// constant until the first layout pass.
    @State private var measuredMiniPlayerHeight: CGFloat = MiniPlayerMetrics.clearanceHeight
    /// Bumped when the user re-taps an already-selected tab (pop to root).
    @State private var tabPopTriggers = [0, 0, 0, 0]
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Used only at accessibility sizes; default/XXXL keep fixed 10pt / 20pt.
    @ScaledMetric(relativeTo: .caption2) private var tabLabelSizeScaled: CGFloat = 10
    @ScaledMetric(relativeTo: .title3) private var tabIconSizeScaled: CGFloat = 20

    private var selectedTab: AppNavigationRouter.Tab {
        router.selectedTab
    }

    /// Active bottom chrome: podcast wins while an episode is loaded so it
    /// replaces the music mini (music only pauses — `current` stays set).
    private var activeMiniPlayer: MiniPlayerKind {
        MiniPlayerKind.resolve(
            hasMusicCurrent: player.current != nil,
            hasPodcastEpisode: podcastPlayer.currentEpisode != nil,
            hasAudiobook: audiobookPlayer.loaded != nil,
            hasRadio: radio.current != nil,
            hasMeditation: meditationPlayer.session != nil)
    }

    private var switchPromptBinding: Binding<Bool> {
        Binding(
            get: { session.connect?.showSwitchPrompt == true },
            set: { newValue in
                if !newValue { session.connect?.declineSwitchPrompt() }
            }
        )
    }

    private var isNowPlayingPresented: Bool {
        showNowPlaying || showPodcastNowPlaying || showAudiobookNowPlaying || showMeditationPlayer
    }

    /// Opens the full player for whichever engine owns the mini slot.
    private func openActiveNowPlaying() {
        withAnimation(.easeOut(duration: 0.32)) {
            showNowPlaying = false
            showPodcastNowPlaying = false
            showAudiobookNowPlaying = false
            showMeditationPlayer = false
            switch activeMiniPlayer {
            case .music: showNowPlaying = true
            case .podcast: showPodcastNowPlaying = true
            case .audiobook: showAudiobookNowPlaying = true
            case .radio: showRadioNowPlaying = true
            case .meditation: showMeditationPlayer = true
            case .none: break
            }
        }
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                if !connectivity.isOnline {
                    disconnectedBanner
                }

                // Tab content fills the space above the solid tab bar. The mini
                // player floats over that field; stacks reserve its measured
                // height so rows aren't trapped underneath. Custom switch (not
                // TabView) keeps iOS liquid-glass UITabBar from appearing.
                ZStack(alignment: .bottom) {
                    Group {
                        if connectivity.isOnline {
                            tabContent
                                .tint(accentStore.color)
                        } else {
                            SongNavigationStack {
                                DownloadsView(isOfflineMode: true)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    floatingMiniPlayer
                        .background {
                            GeometryReader { proxy in
                                Color.clear.preference(
                                    key: MiniPlayerHeightKey.self,
                                    value: proxy.size.height)
                            }
                        }
                        .opacity(keyboardVisible ? 0 : 1)
                        .allowsHitTesting(!keyboardVisible)
                        .accessibilityHidden(keyboardVisible)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Tab bar stays a sibling so it reserves layout height. Collapse
                // to height 0 for the keyboard; use nil height when expanded so
                // intrinsic size wins. Only clip while collapsed — clipping the
                // expanded bar shears off the home-indicator fill.
                if connectivity.isOnline {
                    solidTabBar
                        .opacity(keyboardVisible ? 0 : 1)
                        .frame(height: keyboardVisible ? 0 : nil, alignment: .top)
                        .modifier(ClipWhenCollapsed(collapsed: keyboardVisible))
                        .allowsHitTesting(!keyboardVisible)
                        .accessibilityHidden(keyboardVisible)
                }
            }
            // Hide Home / tabs from the accessibility tree while NP is up.
            .accessibilityHidden(isNowPlayingPresented)
            .allowsHitTesting(!isNowPlayingPresented)
            // The mini player's spring stays on the tabs. On the outer stack it
            // also caught a full player that was closing as its book stopped,
            // and animated that player's emptied cover and titles on the way out.
            // No keyboard-driven layout animation — height collapse is instant above.
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: activeMiniPlayer)

            if showNowPlaying {
                // Offset lives on the stack inside NowPlayingView so the whole
                // sheet (not just content over a black nav chrome) slides away.
                // compositingGroup = one bitmap so children don’t fan in from the side.
                NowPlayingView {
                    var txn = Transaction()
                    txn.disablesAnimations = true
                    withTransaction(txn) { showNowPlaying = false }
                }
                .compositingGroup()
                .ignoresSafeArea()
                .accessibilityAddTraits(.isModal)
                .transition(.asymmetric(
                    insertion: .move(edge: .bottom),
                    removal: .identity))
            } else if showPodcastNowPlaying {
                PodcastNowPlayingView {
                    var txn = Transaction()
                    txn.disablesAnimations = true
                    withTransaction(txn) { showPodcastNowPlaying = false }
                }
                // Shadow music's PlaybackClock with the podcast clock in this subtree.
                .environmentObject(podcastPlayer.clock)
                .compositingGroup()
                .ignoresSafeArea()
                .accessibilityAddTraits(.isModal)
                .transition(.asymmetric(
                    insertion: .move(edge: .bottom),
                    removal: .identity))
            } else if showAudiobookNowPlaying {
                AudiobookNowPlayingView {
                    var txn = Transaction()
                    txn.disablesAnimations = true
                    withTransaction(txn) { showAudiobookNowPlaying = false }
                }
                // Shadow music's PlaybackClock with the book clock in this subtree.
                .environmentObject(audiobookPlayer.clock)
                .compositingGroup()
                .ignoresSafeArea()
                .accessibilityAddTraits(.isModal)
                .transition(.asymmetric(
                    insertion: .move(edge: .bottom),
                    removal: .identity))
            } else if showMeditationPlayer {
                // An overlay like the other players (not a full-screen cover)
                // so it can be dragged down with the app showing behind it.
                MeditationPlayerView {
                    var txn = Transaction()
                    txn.disablesAnimations = true
                    withTransaction(txn) { showMeditationPlayer = false }
                }
                .accessibilityAddTraits(.isModal)
                .transition(.asymmetric(
                    insertion: .move(edge: .bottom),
                    removal: .identity))
            }
        }
        .onChange(of: meditationPlayer.session?.id) { old, new in
            // Starting a session opens its player, like tapping play in Headspace.
            if new == nil {
                showMeditationPlayer = false
            } else if new != old {
                withAnimation(.easeOut(duration: 0.32)) {
                    showNowPlaying = false
                    showPodcastNowPlaying = false
                    showAudiobookNowPlaying = false
                    showMeditationPlayer = true
                }
            }
        }
        .sheet(isPresented: $showRadioNowPlaying) {
            RadioNowPlayingView()
                .presentationDragIndicator(.hidden)
        }
        .sheet(isPresented: $identify.isPresented) {
            IdentifySongView { song in
                router.openLibraryDestination(.album(SongNavigation.AlbumRoute(song: song)))
            }
        }
        .onAppear { identify.consumePendingRequest() }
        .alert(
            "Switch playback?",
            isPresented: switchPromptBinding
        ) {
            Button("Play here") {
                session.connect?.confirmSwitchToThisDevice()
            }
            Button("Cancel", role: .cancel) {
                session.connect?.declineSwitchPrompt()
            }
        } message: {
            Text("\(session.connect?.switchPromptDeviceName ?? "Another device") is the current player. Switch playback to this device?")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            // Instant collapse — animating chrome height left a black slab above
            // the keyboard while Search results sat mid-screen.
            var txn = Transaction()
            txn.disablesAnimations = true
            withTransaction(txn) { keyboardVisible = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            var txn = Transaction()
            txn.disablesAnimations = true
            withTransaction(txn) { keyboardVisible = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dromeOpenNowPlaying)) { _ in
            if activeMiniPlayer == .music || activeMiniPlayer == .podcast {
                if player.current != nil {
                    withAnimation(.easeOut(duration: 0.32)) {
                        showPodcastNowPlaying = false
                        showNowPlaying = true
                    }
                } else if podcastPlayer.currentEpisode != nil {
                    withAnimation(.easeOut(duration: 0.32)) {
                        showNowPlaying = false
                        showPodcastNowPlaying = true
                    }
                }
            } else {
                openActiveNowPlaying()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dromeOpenLibraryDestination)) { _ in
            // Collapse the full player first so album/artist land on a tab with
            // mini player + menu still visible.
            var txn = Transaction()
            txn.disablesAnimations = true
            withTransaction(txn) {
                showNowPlaying = false
                showPodcastNowPlaying = false
                showAudiobookNowPlaying = false
            }
            if let destination = LibraryRouteBridge.consume() {
                router.openLibraryDestination(destination)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dromeFocusCarPlaySearch)) { _ in
            router.selectTab(.search)
        }
        .onReceive(NotificationCenter.default.publisher(for: .dromeOpenPlaylist)) { _ in
            router.selectTab(.library)
        }
        // A challenge link was opened: show the Arcade, which starts it.
        .onReceive(ArcadeStore.shared.$pendingOpen.compactMap { $0 }) { _ in
            var txn = Transaction()
            txn.disablesAnimations = true
            withTransaction(txn) {
                showNowPlaying = false
                showPodcastNowPlaying = false
                showAudiobookNowPlaying = false
            }
            UserDefaults.standard.set(ListenView.Section.arcade.rawValue, forKey: "listen.section")
            NotificationCenter.default.post(name: .dromeOpenListenSection, object: ListenView.Section.arcade.rawValue)
            router.selectTab(.podcasts)
        }
        .task(id: session.account.userKey) {
            ArcadeStore.shared.bind(userKey: session.account.userKey)
        }
        // A shared show, book or station was opened.
        .onReceive(NotificationCenter.default.publisher(for: .dromeOpenListenItem)) { _ in
            var txn = Transaction()
            txn.disablesAnimations = true
            withTransaction(txn) {
                showNowPlaying = false
                showPodcastNowPlaying = false
                showAudiobookNowPlaying = false
            }
            router.selectTab(.podcasts)
        }
        // Do not auto-present Now Playing on foreground — `isPlaying` races with
        // AVPlayer restore, so the sheet either never appeared or slid in after
        // the tabs were already visible. Leave the mini player; tap to open.
        .onChange(of: podcastPlayer.currentEpisode?.id) { _, newID in
            if newID == nil { showPodcastNowPlaying = false }
        }
        .onChange(of: audiobookPlayer.loaded?.book.id) { _, newID in
            if newID == nil { showAudiobookNowPlaying = false }
        }
        .onChange(of: player.current?.id) { _, newID in
            if newID == nil { showNowPlaying = false }
        }
        .onAppear {
            Self.applyUITestHooksIfNeeded(player: player, podcastPlayer: podcastPlayer)
            if ProcessInfo.processInfo.arguments.contains("-UITestSharePlayMock") {
                showNowPlaying = true
            }
        }
        .overlay(alignment: .topLeading) {
            uiTestChromeSwitchers
        }
        .environment(router)
        .onPreferenceChange(MiniPlayerHeightKey.self) { height in
            guard height > 1, abs(height - measuredMiniPlayerHeight) > 1 else { return }
            measuredMiniPlayerHeight = height
        }
        .environment(
            \.miniPlayerClearance,
            (!keyboardVisible && activeMiniPlayer != .none)
                ? max(measuredMiniPlayerHeight, MiniPlayerMetrics.clearanceHeight)
                : 0
        )
    }

    /// Invisible controls so XCUITest can flip music ↔ podcast mini chrome.
    @ViewBuilder
    private var uiTestChromeSwitchers: some View {
        let args = ProcessInfo.processInfo.arguments
        let enabled = args.contains("-UITestWalk") || args.contains("-UITestPodcastMini") || args.contains("-UITestSharePlayMock")
        if enabled {
            VStack(alignment: .leading, spacing: 2) {
                Button("Music chrome") {
                    podcastPlayer.clearChromeEpisode()
                    showPodcastNowPlaying = false
                    if player.current == nil {
                        Self.adoptUITestMusic(player: player)
                    }
                }
                .accessibilityIdentifier("drome.uitest.show-music")

                Button("Podcast chrome") {
                    Self.adoptUITestPodcast(podcastPlayer: podcastPlayer)
                    showNowPlaying = false
                }
                .accessibilityIdentifier("drome.uitest.show-podcast")
            }
            .font(.caption2)
            // Near-invisible but large enough for XCUITest hit testing.
            .opacity(0.02)
            .padding(6)
            .allowsHitTesting(true)
        }
    }

    /// Keeps each tab's NavigationStack alive so push state survives tab switches.
    @ViewBuilder
    private var tabContent: some View {
        ZStack {
            SongNavigationStack(
                popToRootTrigger: tabPopTriggers[AppNavigationRouter.Tab.home.rawValue],
                isSelected: selectedTab == .home
            ) {
                HomeView(isSelected: selectedTab == .home)
            }
            .opacity(selectedTab == .home ? 1 : 0)
            .allowsHitTesting(selectedTab == .home)

            SongNavigationStack(
                popToRootTrigger: tabPopTriggers[AppNavigationRouter.Tab.search.rawValue],
                isSelected: selectedTab == .search
            ) {
                SearchView()
                    .environmentObject(podcastManager)
                    .environmentObject(podcastPlayer)
            }
            .opacity(selectedTab == .search ? 1 : 0)
            .allowsHitTesting(selectedTab == .search)

            SongNavigationStack(
                popToRootTrigger: tabPopTriggers[AppNavigationRouter.Tab.library.rawValue],
                isSelected: selectedTab == .library
            ) {
                LibraryView()
            }
            .opacity(selectedTab == .library ? 1 : 0)
            .allowsHitTesting(selectedTab == .library)

            SongNavigationStack(
                popToRootTrigger: tabPopTriggers[AppNavigationRouter.Tab.podcasts.rawValue],
                isSelected: selectedTab == .podcasts
            ) {
                ListenView()
                    .environmentObject(podcastManager)
                    .environmentObject(podcastPlayer)
            }
            .opacity(selectedTab == .podcasts ? 1 : 0)
            .allowsHitTesting(selectedTab == .podcasts)
        }
    }

    /// Pill-only chrome over tab content; tab bar is laid out separately below.
    @ViewBuilder
    private var floatingMiniPlayer: some View {
        switch activeMiniPlayer {
        case .music:
            MiniPlayerBar {
                withAnimation(.easeOut(duration: 0.32)) {
                    showPodcastNowPlaying = false
                    showNowPlaying = true
                }
            }
            .accessibilityIdentifier("music-mini-player")
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: player.current?.id)
        case .podcast:
            PodcastMiniPlayerBar {
                withAnimation(.easeOut(duration: 0.32)) {
                    showNowPlaying = false
                    showPodcastNowPlaying = true
                }
            }
            .accessibilityIdentifier("podcast-mini-player")
            .animation(.spring(response: 0.35, dampingFraction: 0.85),
                       value: podcastPlayer.currentEpisode?.id)
        case .audiobook:
            AudiobookMiniPlayerBar { openActiveNowPlaying() }
                .animation(.spring(response: 0.35, dampingFraction: 0.85),
                           value: audiobookPlayer.loaded?.book.id)
        case .meditation:
            MeditationMiniPlayerBar { openActiveNowPlaying() }
                .animation(.spring(response: 0.35, dampingFraction: 0.85),
                           value: meditationPlayer.session?.id)
        case .radio:
            RadioMiniPlayerBar { openActiveNowPlaying() }
                .animation(.spring(response: 0.35, dampingFraction: 0.85),
                           value: radio.current?.id)
        case .none:
            EmptyView()
        }
    }

    /// Simulator / XCUITest hooks for verifying mini-player chrome.
    private static func applyUITestHooksIfNeeded(player: PlayerEngine, podcastPlayer: PodcastPlayer) {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-UITestSharePlayMock") {
            podcastPlayer.clearChromeEpisode()
            adoptUITestMusic(player: player)
            player.installSharePlayUITestMock()
            return
        }
        guard args.contains("-UITestPodcastMini") || args.contains("-UITestWalk") else { return }

        adoptUITestMusic(player: player)
        adoptUITestPodcast(podcastPlayer: podcastPlayer)

        // After first layout settle; pulled via simctl get_app_container.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) {
            Self.writeUITestScreenshot(named: "uitest-mini-player.png")
        }
    }

    fileprivate static func adoptUITestMusic(player: PlayerEngine) {
        var song = Song(id: "uitest-song", title: "UITest Track — Now Playing")
        song.album = "UITest Album"
        song.artist = "UITest Artist"
        song.duration = 240
        song.bitRate = 320
        song.suffix = "mp3"
        player.adoptSongForChrome(song, elapsed: 42, playing: true)
    }

    fileprivate static func adoptUITestPodcast(podcastPlayer: PodcastPlayer) {
        let feed = "https://example.com/uitest-feed.xml"
        let episode = PodcastEpisode(
            id: "uitest-episode",
            showID: feed,
            title: "UITest Episode — Mini Player",
            description: nil,
            pubDate: Date(),
            duration: 3600,
            audioURL: URL(string: "https://example.com/uitest.mp3")!,
            imageURL: URL(string: "https://is1-ssl.mzstatic.com/image/thumb/Podcasts126/v4/f1/5a/2c/f15a2c0e-0d5e-0e5e-5e0e-0e5e0e5e0e5e/mza_default.png/200x200bb.jpg"),
            episodeNumber: 1,
            seasonNumber: 1,
            episodeType: "full",
            explicit: false,
            fileSize: nil,
            mimeType: "audio/mpeg",
            playbackPosition: 900
        )
        podcastPlayer.adoptEpisodeForChrome(episode, elapsed: 900, duration: 3600, playing: true)
    }

    private static func writeUITestScreenshot(named name: String) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
                ?? scenes.flatMap(\.windows).first else { return }
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        let image = renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        guard let data = image.pngData() else { return }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? data.write(to: docs.appendingPathComponent(name), options: .atomic)
    }

    private var solidTabBar: some View {
        HStack(spacing: 0) {
            solidTabItem(tab: .home, title: "Home", systemImage: "house.fill")
            solidTabItem(tab: .search, title: "Search", systemImage: "magnifyingglass")
            solidTabItem(tab: .library, title: "Your Library", systemImage: "rectangle.stack.fill")
            solidTabItem(tab: .podcasts, title: "Other", systemImage: "headphones")
        }
        .padding(.top, 8)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
        .background {
            // Extends elevated into the home-indicator region. Parent must not
            // clip while expanded (see ClipWhenCollapsed on bottomChrome).
            DromeTheme.elevated
                .ignoresSafeArea(edges: .bottom)
        }
        .overlay(alignment: .top) {
            Rectangle()
                .fill(DromeTheme.divider)
                .frame(height: 1)
        }
        .accessibilityElement(children: .contain)
    }

    private func solidTabItem(tab: AppNavigationRouter.Tab, title: String, systemImage: String) -> some View {
        let selected = selectedTab == tab
        let ax = dynamicTypeSize.isAccessibilitySize
        return Button {
            selectTab(tab)
        } label: {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: ax ? min(tabIconSizeScaled, 34) : 20, weight: .semibold))
                if ax {
                    Text(title)
                        .font(.system(size: min(tabLabelSizeScaled, 18), weight: .medium))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .minimumScaleFactor(0.85)
                } else {
                    Text(title)
                        .font(.system(size: 10, weight: .medium))
                        // Match main exactly at default/XXXL (no multilineTextAlignment).
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .foregroundStyle(selected ? dromeAccent : DromeTheme.muted)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier(tab.accessibilityIdentifier)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func selectTab(_ tab: AppNavigationRouter.Tab) {
        if selectedTab == tab {
            let tag = tab.rawValue
            guard tabPopTriggers.indices.contains(tag) else { return }
            var triggers = tabPopTriggers
            triggers[tag] += 1
            tabPopTriggers = triggers
        } else {
            router.selectTab(tab)
        }
    }

    private var disconnectedBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.slash")
                .font(.subheadline.weight(.semibold))
            Text("Disconnected")
                .font(.subheadline.weight(.semibold))
            Spacer(minLength: 0)
            Text("Showing downloads")
                .font(.caption)
                .opacity(0.9)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(dromeAccent.ignoresSafeArea(edges: .top))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Disconnected. Showing downloaded music.")
    }
}

/// Which bottom mini player owns chrome when both engines have state.
enum MiniPlayerKind: Equatable {
    case none
    case music
    case podcast
    case audiobook
    case radio
    case meditation

    static func resolve(
        hasMusicCurrent: Bool,
        hasPodcastEpisode: Bool,
        hasAudiobook: Bool = false,
        hasRadio: Bool = false,
        hasMeditation: Bool = false
    ) -> MiniPlayerKind {
        // Spoken / live sessions replace music chrome while loaded. Starting
        // any of them unloads the others, so at most one is set at a time.
        if hasMeditation { return .meditation }
        if hasRadio { return .radio }
        if hasAudiobook { return .audiobook }
        if hasPodcastEpisode { return .podcast }
        if hasMusicCurrent { return .music }
        return .none
    }
}

/// Clips only while the bottom chrome is height-collapsed for the keyboard.
private struct ClipWhenCollapsed: ViewModifier {
    let collapsed: Bool

    func body(content: Content) -> some View {
        if collapsed {
            content.clipped()
        } else {
            content
        }
    }
}
