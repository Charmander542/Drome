import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Shared “View Album” / “View Artist” destinations for song context menus.
enum SongNavigation {
    struct AlbumRoute: Hashable, Identifiable {
        var id: String { albumId }
        let albumId: String
        let name: String
        let artist: String?
        let artistId: String?
        let coverArt: String?

        init(song: Song) {
            albumId = song.albumId ?? ""
            name = song.album ?? song.title
            artist = song.artist
            artistId = song.artistId
            coverArt = song.coverArt
        }

        init(album: Album) {
            albumId = album.id
            name = album.name
            artist = album.artist
            artistId = album.artistId
            coverArt = album.coverArt
        }

        var album: Album {
            Album(
                id: albumId,
                name: name,
                artist: artist,
                artistId: artistId,
                coverArt: coverArt,
                songCount: nil, duration: nil, playCount: nil,
                created: nil, year: nil, genre: nil, userRating: nil
            )
        }
    }

    struct ArtistRoute: Hashable, Identifiable {
        var id: String { artistId }
        let artistId: String
        let name: String

        init(artistId: String, name: String) {
            self.artistId = artistId
            self.name = name
        }

        init(song: Song) {
            if let credit = ArtistCredits.credits(for: song).first(where: { $0.artistId != nil }),
               let id = credit.artistId {
                artistId = id
                name = credit.name
            } else {
                artistId = song.artistId ?? ""
                name = song.artist ?? song.displayArtist
            }
        }
    }

    static func albumRoute(for song: Song) -> AlbumRoute? {
        guard let id = song.albumId, !id.isEmpty else { return nil }
        return AlbumRoute(song: song)
    }

    static func artistRoute(for song: Song) -> ArtistRoute? {
        if let credit = ArtistCredits.credits(for: song).first(where: { ($0.artistId ?? "").isEmpty == false }),
           let id = credit.artistId {
            return ArtistRoute(artistId: id, name: credit.name)
        }
        guard let id = song.artistId, !id.isEmpty else { return nil }
        return ArtistRoute(artistId: id, name: song.artist ?? song.displayArtist)
    }

    static func artistRoutes(for song: Song) -> [ArtistRoute] {
        ArtistCredits.credits(for: song).compactMap { credit in
            guard let id = credit.artistId, !id.isEmpty else { return nil }
            return ArtistRoute(artistId: id, name: credit.name)
        }
    }
}

/// Owns album/artist push routes for a single `NavigationStack`.
/// Destinations must be registered on the stack root — never inside a `List` row.
///
/// Uses a `NavigationPath` so artist → album (and similar) **stack** instead of
/// replacing a single `navigationDestination(item:)` slot (which made Back skip
/// the artist and land on Now Playing / the tab root).
@MainActor
final class SongNavigator: ObservableObject {
    @Published var path = NavigationPath()

    /// Legacy single-slot mirrors for callers/tests that still peek at these.
    /// Prefer `path` for presentation; these stay in sync for `isDeep` checks.
    @Published private(set) var albumRoute: SongNavigation.AlbumRoute?
    @Published private(set) var artistRoute: SongNavigation.ArtistRoute?

    /// When set (full Now Playing), album/artist opens dismiss the player and
    /// land on the active tab stack instead of pushing under the modal.
    var externalHandler: ((LibraryDestination) -> Void)?

    func viewAlbum(for song: Song) {
        guard let route = SongNavigation.albumRoute(for: song) else { return }
        presentAlbum(route)
    }

    func viewAlbum(_ album: Album) {
        guard !album.id.isEmpty else { return }
        presentAlbum(SongNavigation.AlbumRoute(album: album))
    }

    func viewAlbum(_ route: SongNavigation.AlbumRoute) {
        guard !route.albumId.isEmpty else { return }
        presentAlbum(route)
    }

    private func presentAlbum(_ route: SongNavigation.AlbumRoute) {
        if let externalHandler {
            externalHandler(.album(route))
            return
        }
        albumRoute = route
        path.append(route)
    }

    func viewArtist(for song: Song) {
        guard let route = SongNavigation.artistRoute(for: song) else { return }
        presentArtist(route)
    }

    func viewArtist(id: String, name: String) {
        guard !id.isEmpty else { return }
        presentArtist(SongNavigation.ArtistRoute(artistId: id, name: name))
    }

    func viewArtist(_ route: SongNavigation.ArtistRoute) {
        guard !route.artistId.isEmpty else { return }
        presentArtist(route)
    }

    private func presentArtist(_ route: SongNavigation.ArtistRoute) {
        if let externalHandler {
            externalHandler(.artist(route))
            return
        }
        artistRoute = route
        path.append(route)
    }

    func popToRoot() {
        path = NavigationPath()
        albumRoute = nil
        artistRoute = nil
    }
}

private struct SongNavigatorKey: EnvironmentKey {
    static let defaultValue: SongNavigator? = nil
}

private struct TabPopToRootTriggerKey: EnvironmentKey {
    static let defaultValue: Int = 0
}

private struct TabScrollToTopTriggerKey: EnvironmentKey {
    static let defaultValue: Int = 0
}

extension EnvironmentValues {
    /// Optional accessor so artist taps never hard-crash if a stack forgot to inject.
    var songNavigator: SongNavigator? {
        get { self[SongNavigatorKey.self] }
        set { self[SongNavigatorKey.self] = newValue }
    }

    /// Bumped when the user re-taps the selected tab (used to reset root chrome).
    var tabPopToRootTrigger: Int {
        get { self[TabPopToRootTriggerKey.self] }
        set { self[TabPopToRootTriggerKey.self] = newValue }
    }

    /// Bumped only when the selected tab is already at its root — scroll to top.
    var tabScrollToTopTrigger: Int {
        get { self[TabScrollToTopTriggerKey.self] }
        set { self[TabScrollToTopTriggerKey.self] = newValue }
    }
}

extension View {
    /// Register once on the `NavigationStack` root (outside any lazy container).
    /// Apply to the `NavigationStack` itself (not only its root content) so pushed
    /// album/playlist pages inherit `SongNavigator`.
    func songNavigationDestinations(navigator: SongNavigator) -> some View {
        self
            .environmentObject(navigator)
            .environment(\.songNavigator, navigator)
            .navigationDestination(for: SongNavigation.AlbumRoute.self) { route in
                AlbumDetailView(albumID: route.albumId, placeholder: route.album)
            }
            .navigationDestination(for: SongNavigation.ArtistRoute.self) { route in
                ArtistDetailView(artistID: route.artistId, placeholderName: route.name)
            }
    }

    /// Convenience when the caller already holds `@State` / `@StateObject` bindings.
    func songNavigationDestinations(
        album: Binding<SongNavigation.AlbumRoute?>,
        artist: Binding<SongNavigation.ArtistRoute?>
    ) -> some View {
        self
            .navigationDestination(item: album) { route in
                AlbumDetailView(albumID: route.albumId, placeholder: route.album)
            }
            .navigationDestination(item: artist) { route in
                ArtistDetailView(artistID: route.artistId, placeholderName: route.name)
            }
    }
}

/// Wraps tab/root content so song Go-to destinations live outside Lists.
struct SongNavigationStack<Content: View>: View {
    /// Bumped by the tab bar when the user re-taps the selected tab.
    var popToRootTrigger: Int = 0
    /// Only the visible tab should consume `pendingLibraryDestination`.
    var isSelected: Bool = true
    /// When set, album/artist opens leave this stack (used by full Now Playing).
    var externalLibraryHandler: ((LibraryDestination) -> Void)? = nil
    @StateObject private var navigator = SongNavigator()
    /// Remount clears destination `NavigationLink` pushes (playlists, etc.) that
    /// are not reflected in `path`.
    @State private var stackID = UUID()
    @State private var navigationDepth = 0
    @State private var scrollToTopTrigger = 0
    @State private var uiKitPopToRoot: (() -> Void)?
    @Environment(AppNavigationRouter.self) private var router
    @ViewBuilder var content: () -> Content

    init(
        popToRootTrigger: Int = 0,
        isSelected: Bool = true,
        externalLibraryHandler: ((LibraryDestination) -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.popToRootTrigger = popToRootTrigger
        self.isSelected = isSelected
        self.externalLibraryHandler = externalLibraryHandler
        self.content = content
    }

    private var isDeep: Bool {
        navigationDepth > 0
            || !navigator.path.isEmpty
            || navigator.albumRoute != nil
            || navigator.artistRoute != nil
    }

    var body: some View {
        NavigationStack(path: $navigator.path) {
            content()
                // Inside the stack so additionalSafeAreaInsets land on the real
                // UINavigationController — clearance outside never found it.
                .dromeMiniPlayerClearance()
                .background {
                    NavigationDepthReader(
                        depth: $navigationDepth,
                        popToRoot: $uiKitPopToRoot)
                        .frame(width: 0, height: 0)
                        .accessibilityHidden(true)
                }
                .navigationDestination(for: SongNavigation.AlbumRoute.self) { route in
                    AlbumDetailView(albumID: route.albumId, placeholder: route.album)
                }
                .navigationDestination(for: SongNavigation.ArtistRoute.self) { route in
                    ArtistDetailView(artistID: route.artistId, placeholderName: route.name)
                }
        }
        .id(stackID)
        // Critical: inject on the stack, not only the root page, so pushed
        // Album/Playlist/Artist detail views still see SongNavigator.
        .environmentObject(navigator)
        .environment(\.songNavigator, navigator)
        .environment(\.tabPopToRootTrigger, popToRootTrigger)
        .environment(\.tabScrollToTopTrigger, scrollToTopTrigger)
        .onAppear { syncExternalHandler() }
        .onChange(of: isSelected) { _, _ in consumePendingLibraryRouteIfNeeded() }
        .onChange(of: router.pendingLibraryDestination) { _, _ in
            consumePendingLibraryRouteIfNeeded()
        }
        .onChange(of: popToRootTrigger) { _, trigger in
            guard trigger > 0 else { return }
            // Always return to the tab root. NavigationLink pushes (Daily Mix,
            // playlists, podcast shows, …) often never land in `path`, and UIKit
            // depth probing can lag — remounting is the reliable clear.
            let wasDeep = isDeep
            navigator.popToRoot()
            uiKitPopToRoot?()
            stackID = UUID()
            navigationDepth = 0
            // When already at root, also nudge scroll-to-top listeners.
            if !wasDeep {
                scrollToTopTrigger += 1
            }
        }
    }

    private func syncExternalHandler() {
        navigator.externalHandler = externalLibraryHandler
    }

    private func consumePendingLibraryRouteIfNeeded() {
        guard isSelected, let destination = router.pendingLibraryDestination else { return }
        router.pendingLibraryDestination = nil
        switch destination {
        case .album(let route):
            navigator.viewAlbum(route)
        case .artist(let route):
            navigator.viewArtist(route)
        }
    }
}

/// Reports how many pages are pushed on the hosting `UINavigationController`.
#if os(macOS)
/// The Mac has no UINavigationController to probe: depth comes from the
/// stack's path, and a re-selected section remounts the stack to pop it.
private struct NavigationDepthReader: View {
    @Binding var depth: Int
    @Binding var popToRoot: (() -> Void)?

    var body: some View { Color.clear.allowsHitTesting(false) }
}
#else
private struct NavigationDepthReader: UIViewControllerRepresentable {
    @Binding var depth: Int
    @Binding var popToRoot: (() -> Void)?

    func makeUIViewController(context: Context) -> ProbeController {
        let controller = ProbeController(depth: $depth)
        DispatchQueue.main.async {
            popToRoot = { [weak controller] in controller?.popToRoot() }
        }
        return controller
    }

    func updateUIViewController(_ controller: ProbeController, context: Context) {
        controller.depth = $depth
        popToRoot = { [weak controller] in controller?.popToRoot() }
        DispatchQueue.main.async { controller.publish() }
    }

    final class ProbeController: UIViewController {
        var depth: Binding<Int>
        private var observation: NSKeyValueObservation?

        init(depth: Binding<Int>) {
            self.depth = depth
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            publish()
            startObserving()
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            publish()
            startObserving()
        }

        func publish() {
            let count = navigationController?.viewControllers.count ?? 1
            let next = max(0, count - 1)
            if depth.wrappedValue != next {
                depth.wrappedValue = next
            }
        }

        func popToRoot() {
            guard let navigationController,
                  navigationController.viewControllers.count > 1 else {
                publish()
                return
            }
            navigationController.popToRootViewController(animated: true)
            publish()
        }

        private func startObserving() {
            observation?.invalidate()
            observation = navigationController?.observe(\.viewControllers, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { self?.publish() }
            }
        }

        deinit {
            observation?.invalidate()
        }
    }
}
#endif
