import SwiftUI
#if os(macOS)
import AppKit
#endif

/// The signed-in window on iPad (regular width) and Mac: Boop's sidebar, the
/// page, Up Next on the right when open, and the player bar across the foot.
/// The pages are the phone's own; this only rearranges what holds them.
/// Window layout after Aura's `MacRootView` (adrbn/aura, GPL-3.0).
struct WideRootView: View {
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
    @State private var router = AppNavigationRouter()
    @AppStorage("boop.wide.section") private var storedSection = WideSection.home.rawValue
    @AppStorage("boop.wide.queueShown") private var queueShown = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    /// Bumped when the showing row is clicked again: back to the section's top.
    @State private var popTrigger = 0
    @State private var fullPlayer: FullPlayer?
    @State private var nowPlayingPanel: WideNowPlayingView.Panel = .lyrics
    @State private var showRadioNowPlaying = false

    /// The full-window players, one at a time, over the pages (the bar stays).
    enum FullPlayer: Equatable {
        case music, podcast, audiobook, meditation
    }

    private var section: WideSection {
        WideSection(rawValue: storedSection) ?? .home
    }

    private var activeMiniPlayer: MiniPlayerKind {
        MiniPlayerKind.resolve(
            hasMusicCurrent: player.current != nil,
            hasPodcastEpisode: podcastPlayer.currentEpisode != nil,
            hasAudiobook: audiobookPlayer.loaded != nil,
            hasRadio: radio.current != nil,
            hasMeditation: meditationPlayer.session != nil)
    }

    // The body is split in parts the compiler checks one at a time: as one
    // expression it ran past the type checker's time limit on the Mac.
    var body: some View {
        followPlayers(menuRouting(tabRouting(window)))
    }

    /// The offline banner, the split view with Up Next beside it, the
    /// full-window players over both, and the player bar along the foot.
    private var window: some View {
        VStack(spacing: 0) {
            if !connectivity.isOnline {
                offlineBanner
            }
            HStack(spacing: 0) {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    WideSidebar(selected: section, select: select)
                } detail: {
                    detail
                }
                .navigationSplitViewStyle(.balanced)
                // The page's toolbar buttons and the sidebar toggle would float
                // over a full-window player on the Mac.
                .macWindowToolbarHidden(fullPlayer != nil)
                if queueShown && fullPlayer != .music && player.current != nil {
                    WideQueuePanel { withAnimation(.smooth(duration: 0.3)) { queueShown = false } }
                        .frame(width: 340)
                        .transition(.move(edge: .trailing))
                }
            }
            .overlay { fullPlayerOverlay }
            .animation(.smooth(duration: 0.3), value: queueShown)
            .animation(.easeInOut(duration: 0.28), value: fullPlayer)
            playerBar
        }
        .background(DromeTheme.background.ignoresSafeArea())
        .tint(accentStore.color)
        .environment(router)
        .environment(\.miniPlayerClearance, 0)
        .environment(\.isWideLayout, true)
        .modifier(WideKeyboardShortcuts(select: select, toggleQueue: toggleQueue,
                                         openNowPlaying: openNowPlaying))
        .sheet(isPresented: $showRadioNowPlaying) {
            RadioNowPlayingView()
        }
        .sheet(isPresented: $identify.isPresented) {
            IdentifySongView { song in
                router.openLibraryDestination(.album(SongNavigation.AlbumRoute(song: song)))
            }
        }
        .onAppear {
            identify.consumePendingRequest()
            applyUITestLaunchFlags()
        }
        .alert("Switch playback?", isPresented: switchPromptBinding) {
            Button("Play here") { session.connect?.confirmSwitchToThisDevice() }
            Button("Cancel", role: .cancel) { session.connect?.declineSwitchPrompt() }
        } message: {
            Text("\(session.connect?.switchPromptDeviceName ?? "Another device") is the current player. Switch playback to this device?")
        }
    }

    /// The shared router still speaks in phone tabs (deep links, Siri,
    /// CarPlay): land each tab change on its row, and keep the router's tab
    /// in step. Also Now Playing, album / artist opens and Settings.
    private func tabRouting(_ content: some View) -> some View {
        content
            .onChange(of: router.selectedTab) { _, tab in landOnRow(for: tab) }
            .onChange(of: storedSection) { _, _ in
                if router.selectedTab != section.phoneTab { router.selectTab(section.phoneTab) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .dromeOpenNowPlaying)) { _ in
                openNowPlaying()
            }
            .onReceive(NotificationCenter.default.publisher(for: .dromeOpenLibraryDestination)) { _ in
                openPendingLibraryDestination()
            }
            .onReceive(NotificationCenter.default.publisher(for: .dromeFocusCarPlaySearch)) { _ in
                select(.search)
            }
            .onReceive(NotificationCenter.default.publisher(for: .boopOpenSettings)) { _ in
                fullPlayer = nil
                select(.settings)
            }
    }

    /// The Mac's View menu (sidebar rows, Up Next), playlist and Listen
    /// links, and Arcade challenge links.
    private func menuRouting(_ content: some View) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .boopOpenSection)) { note in
                openSection(named: note.object as? String)
            }
            .onReceive(NotificationCenter.default.publisher(for: .boopToggleUpNext)) { _ in
                toggleQueue()
            }
            .onReceive(NotificationCenter.default.publisher(for: .dromeOpenPlaylist)) { _ in
                showPlaylistsForLink()
            }
            .onReceive(NotificationCenter.default.publisher(for: .dromeOpenListenSection)) { note in
                openListenSection(named: note.object as? String)
            }
            .onReceive(NotificationCenter.default.publisher(for: .dromeOpenListenItem)) { _ in
                fullPlayer = nil
                select(storedListenSection)
            }
            // A challenge link was opened: show the Arcade, which starts it.
            .onReceive(ArcadeStore.shared.$pendingOpen.compactMap { $0 }) { _ in
                openArcadeForChallenge()
            }
            .task(id: session.account.userKey) {
                ArcadeStore.shared.bind(userKey: session.account.userKey)
            }
    }

    /// Full-window players open with what starts and close when it stops.
    private func followPlayers(_ content: some View) -> some View {
        content
            .onChange(of: meditationPlayer.session?.id) { old, new in
                meditationSessionChanged(from: old, to: new)
            }
            .onChange(of: podcastPlayer.currentEpisode?.id) { _, id in
                if id == nil, fullPlayer == .podcast { fullPlayer = nil }
            }
            .onChange(of: audiobookPlayer.loaded?.book.id) { _, id in
                if id == nil, fullPlayer == .audiobook { fullPlayer = nil }
            }
            .onChange(of: player.current?.id) { _, id in
                if id == nil, fullPlayer == .music { fullPlayer = nil }
            }
    }

    private func landOnRow(for tab: AppNavigationRouter.Tab) {
        guard tab != section.phoneTab else { return }
        switch tab {
        case .home: storedSection = WideSection.home.rawValue
        case .search: storedSection = WideSection.search.rawValue
        case .library: storedSection = WideSection.playlists.rawValue
        case .podcasts: storedSection = storedListenSection.rawValue
        }
    }

    private func openPendingLibraryDestination() {
        fullPlayer = nil
        if let destination = LibraryRouteBridge.consume() {
            router.openLibraryDestination(destination)
        }
    }

    private func openSection(named raw: String?) {
        if let raw, let row = WideSection(rawValue: raw) {
            select(row)
        }
    }

    private func openListenSection(named raw: String?) {
        if let raw, let listen = ListenView.Section(rawValue: raw),
           let row = WideSection(listen: listen) {
            select(row)
        }
    }

    private func openArcadeForChallenge() {
        fullPlayer = nil
        UserDefaults.standard.set(ListenView.Section.arcade.rawValue, forKey: "listen.section")
        select(.arcade)
    }

    /// Starting a session opens its player, as on the phone.
    private func meditationSessionChanged(from old: String?, to new: String?) {
        if new == nil {
            if fullPlayer == .meditation { fullPlayer = nil }
        } else if new != old {
            fullPlayer = .meditation
        }
    }

    /// UI tests and CI screenshots (`-UITestWalk`, no server): a song in the
    /// bar, and optionally Now Playing or the fixture album / artist open.
    private func applyUITestLaunchFlags() {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("-UITestWalk"), player.current == nil else { return }
        player.adoptSongForChrome(UITestLibraryFixtures.song, elapsed: 72)
        if arguments.contains("-UITestOpenNowPlaying") {
            fullPlayer = .music
        }
        if arguments.contains("-UITestOpenPlaylist") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                PlaylistPresenter.open(playlistId: UITestLibraryFixtures.playlistID)
            }
        }
        var opened: LibraryDestination?
        if arguments.contains("-UITestOpenAlbum") {
            opened = .album(SongNavigation.AlbumRoute(song: UITestLibraryFixtures.song))
        } else if arguments.contains("-UITestOpenArtist") {
            opened = .artist(SongNavigation.ArtistRoute(
                artistId: UITestLibraryFixtures.artistID, name: "UITest Artist"))
        }
        guard let opened else { return }
        // Once the detail stack is up to take it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            router.openLibraryDestination(opened)
        }
    }

    // MARK: - Navigation

    private var storedListenSection: WideSection {
        let raw = UserDefaults.standard.string(forKey: "listen.section") ?? ListenView.Section.podcasts.rawValue
        return ListenView.Section(rawValue: raw).flatMap { WideSection(listen: $0) } ?? .podcasts
    }

    private func select(_ picked: WideSection) {
        if fullPlayer != nil { fullPlayer = nil }
        if picked == section {
            popTrigger += 1
        } else {
            storedSection = picked.rawValue
        }
    }

    /// A playlist link: show the Playlists page, which opens it. Not
    /// select(), which pops the row you're on to its root and would drop the
    /// playlist the page is opening.
    private func showPlaylistsForLink() {
        if fullPlayer != nil { fullPlayer = nil }
        if section != .playlists { storedSection = WideSection.playlists.rawValue }
    }

    private func toggleQueue() {
        if fullPlayer == .music {
            nowPlayingPanel = nowPlayingPanel == .queue ? .lyrics : .queue
        } else {
            queueShown.toggle()
        }
    }

    private func openNowPlaying() {
        switch activeMiniPlayer {
        case .music: fullPlayer = .music
        case .podcast: fullPlayer = .podcast
        case .audiobook: fullPlayer = .audiobook
        case .meditation: fullPlayer = .meditation
        case .radio: showRadioNowPlaying = true
        case .none: break
        }
    }

    private var switchPromptBinding: Binding<Bool> {
        Binding(
            get: { session.connect?.showSwitchPrompt == true },
            set: { if !$0 { session.connect?.declineSwitchPrompt() } })
    }

    // MARK: - Pages

    @ViewBuilder
    private var detail: some View {
        if section == .settings {
            // Settings brings its own navigation stack. Its rows read as a
            // column, not a strip the width of the window.
            SettingsView()
                .frame(maxWidth: 820)
                .frame(maxWidth: .infinity)
                // Settings' own lists sit on black.
                .background(Color.black)
                .id(popTrigger)
        } else {
            SongNavigationStack(popToRootTrigger: popTrigger, isSelected: true) {
                page(for: section)
                    .macPageTitle(connectivity.isOnline ? section.macPageTitle : nil)
            }
            .id(section)
        }
    }

    @ViewBuilder
    private func page(for section: WideSection) -> some View {
        if !connectivity.isOnline {
            DownloadsView(isOfflineMode: true)
        } else {
            switch section {
            case .home:
                HomeView(isSelected: true)
            case .search:
                SearchView()
                    .environmentObject(podcastManager)
                    .environmentObject(podcastPlayer)
            case .playlists, .artists, .albums, .songs, .genres:
                LibraryView(fixedFilter: section.libraryFilter)
            case .topRated:
                RatedLibraryView()
                    .navigationTitle("Top Rated")
            case .downloads:
                DownloadsView()
            case .wishlist:
                WishlistView()
            case .podcasts, .books, .meditate, .radio, .concerts, .arcade:
                ListenView(fixedSection: section.listenSection)
                    .environmentObject(podcastManager)
                    .environmentObject(podcastPlayer)
            case .settings:
                EmptyView()
            }
        }
    }

    // MARK: - Players

    @ViewBuilder
    private var fullPlayerOverlay: some View {
        switch fullPlayer {
        case .music:
            WideNowPlayingView(panel: $nowPlayingPanel) { fullPlayer = nil }
                .transition(.move(edge: .bottom).combined(with: .opacity))
        case .podcast:
            PodcastNowPlayingView { fullPlayer = nil }
                .environmentObject(podcastPlayer.clock)
                .transition(.move(edge: .bottom))
        case .audiobook:
            AudiobookNowPlayingView { fullPlayer = nil }
                .environmentObject(audiobookPlayer.clock)
                .transition(.move(edge: .bottom))
        case .meditation:
            MeditationPlayerView { fullPlayer = nil }
                .transition(.move(edge: .bottom))
        case nil:
            EmptyView()
        }
    }

    @ViewBuilder
    private var playerBar: some View {
        switch activeMiniPlayer {
        case .podcast:
            otherBar { PodcastMiniPlayerBar { fullPlayer = .podcast } }
        case .audiobook:
            otherBar { AudiobookMiniPlayerBar { fullPlayer = .audiobook } }
        case .meditation:
            otherBar { MeditationMiniPlayerBar { fullPlayer = .meditation } }
        case .radio:
            otherBar { RadioMiniPlayerBar { showRadioNowPlaying = true } }
        case .music, .none:
            WidePlayerBar(
                nowPlayingShown: fullPlayer == .music,
                queueShown: queueShown || (fullPlayer == .music && nowPlayingPanel == .queue),
                openNowPlaying: {
                    fullPlayer = fullPlayer == .music ? nil : .music
                },
                openLyrics: {
                    if fullPlayer == .music && nowPlayingPanel == .lyrics {
                        fullPlayer = nil
                    } else {
                        nowPlayingPanel = .lyrics
                        fullPlayer = .music
                    }
                },
                toggleQueue: toggleQueue)
        }
    }

    /// Podcasts, books, meditation and radio keep their own mini player,
    /// centred in the bar's place.
    private func otherBar<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(DromeTheme.elevated.ignoresSafeArea(edges: .bottom))
            .overlay(alignment: .top) {
                Rectangle().fill(DromeTheme.divider).frame(height: 1)
            }
    }

    private var offlineBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.slash")
            Text("You're offline. Showing your downloads.")
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(DromeTheme.ink)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(DromeTheme.elevated2)
    }
}

/// ⌘1 … ⌘9 for the first sidebar rows, ⌘L Now Playing, ⌥⌘U Up Next and
/// ⌘← / ⌘→ for tracks — on a Mac and on an iPad with a keyboard.
private struct WideKeyboardShortcuts: ViewModifier {
    @EnvironmentObject private var player: PlayerEngine
    var select: (WideSection) -> Void
    var toggleQueue: () -> Void
    var openNowPlaying: () -> Void

    func body(content: Content) -> some View {
        content.background {
            ZStack {
                #if !os(macOS)
                // The Mac has these in its View and Playback menus.
                ForEach(WideSection.allCases.filter { $0.shortcutDigit != nil }) { section in
                    Button(section.title) { select(section) }
                        .keyboardShortcut(KeyEquivalent(section.shortcutDigit!), modifiers: .command)
                }
                Button("Up Next") { toggleQueue() }
                    .keyboardShortcut("u", modifiers: [.command, .option])
                Button("Now Playing") { openNowPlaying() }
                    .keyboardShortcut("l", modifiers: .command)
                Button("Next") { player.next() }
                    .keyboardShortcut(.rightArrow, modifiers: .command)
                Button("Previous") { player.previous() }
                    .keyboardShortcut(.leftArrow, modifiers: .command)
                #endif
            }
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
    }
}

extension View {
    /// Hides the Mac's window toolbar (a no-op on iPad).
    @ViewBuilder
    func macWindowToolbarHidden(_ hidden: Bool) -> some View {
        #if os(macOS)
        // AppKit's toolbar visibility, not SwiftUI's `.toolbar(.hidden, for:
        // .windowToolbar)`: that hides the whole title bar, traffic lights
        // included, so the full player left no way to close the window.
        background(MacToolbarVisibility(hidden: hidden))
        #else
        self
        #endif
    }

    /// A page heading above the content, on the Mac only: its window shows no
    /// title, so `navigationTitle` draws nothing there. The iPad keeps the
    /// title in its navigation bar. Same weight as Settings' heading.
    @ViewBuilder
    func macPageTitle(_ title: String?) -> some View {
        #if os(macOS)
        if let title {
            safeAreaInset(edge: .top, spacing: 0) {
                Text(title)
                    .font(.largeTitle.weight(.bold))
                    .foregroundStyle(DromeTheme.ink)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.top, 4)
                    .padding(.bottom, 10)
                    .background(DromeTheme.background)
                    .accessibilityAddTraits(.isHeader)
            }
        } else {
            self
        }
        #else
        self
        #endif
    }
}

extension EnvironmentValues {
    /// True inside the iPad / Mac sidebar layout, for pages that lay out wider.
    @Entry var isWideLayout: Bool = false
}

extension Notification.Name {
    /// Settings… (⌘,) in the Mac menu: the sidebar's Settings page.
    static let boopOpenSettings = Notification.Name("boop.openSettings")
    /// A sidebar row from the Mac's View menu; object is its `WideSection` raw value.
    static let boopOpenSection = Notification.Name("boop.openSection")
    /// Up Next (⌥⌘U) from the Mac's View menu.
    static let boopToggleUpNext = Notification.Name("boop.toggleUpNext")
}

#if os(macOS)
/// Hides the window's toolbar items (the page's back button and menus) under
/// the full player while keeping the title bar and its window buttons.
private struct MacToolbarVisibility: NSViewRepresentable {
    var hidden: Bool

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let hidden = hidden
        // The view joins its window after the first update.
        DispatchQueue.main.async {
            guard let window = view.window, let toolbar = window.toolbar,
                  toolbar.isVisible == hidden else { return }
            toolbar.isVisible = !hidden
        }
    }
}
#endif
