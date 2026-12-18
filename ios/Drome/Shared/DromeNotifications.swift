import Foundation

extension Notification.Name {
    static let dromeSessionChanged = Notification.Name("drome.sessionChanged")
    static let dromeOpenNowPlaying = Notification.Name("drome.openNowPlaying")
    static let dromeNetworkPathChanged = Notification.Name("drome.networkPathChanged")
    /// Posted when `ServerReachability` flips `SubsonicClient.baseURL` (home ↔ away).
    static let dromeServerBaseURLChanged = Notification.Name("drome.serverBaseURLChanged")
    static let dromeOpenPlaylist = Notification.Name("drome.openPlaylist")
    /// Dismiss full Now Playing and push album/artist on the active tab stack
    /// (so the mini player + tab bar stay). See `LibraryRouteBridge`.
    static let dromeOpenLibraryDestination = Notification.Name("drome.openLibraryDestination")
    static let dromeReplayOnboarding = Notification.Name("drome.replayOnboarding")
    static let dromeReloadGenres = Notification.Name("drome.reloadGenres")
    /// Boot / stamp corpus finished writing songs+albums+artists into SQLite.
    static let dromeLibraryIndexUpdated = Notification.Name("drome.libraryIndexUpdated")
    /// The set of meditation packs / books kept out of music changed.
    static let dromeListenCatalogChanged = Notification.Name("drome.listenCatalogChanged")
    /// Made for you was rebuilt because its settings changed (a card turned on
    /// or off, taste tuned). userInfo: "userKey", "mixes" ([DailyMix]).
    static let dromeMadeForYouRebuilt = Notification.Name("drome.madeForYouRebuilt")
    /// Posted on the main queue when artwork that failed or stalled may load
    /// now (e.g. the app switched between the home and away address).
    /// `RemoteImage` views without a picture try again.
    static let dromeImagesShouldRetry = Notification.Name("drome.imagesShouldRetry")
    /// Focus the iPhone Search field so CarPlay can mirror a real QWERTY keyboard.
    static let dromeFocusCarPlaySearch = Notification.Name("drome.focusCarPlaySearch")
    /// CarPlay observes this while mirroring; `userInfo["query"]` is a String.
    static let dromeCarPlaySearchQuery = Notification.Name("drome.carPlaySearchQuery")
}

#if !os(tvOS)
/// Album / artist destinations opened from the full player (or anywhere that
/// should land on a tab stack with the mini player still visible).
/// iOS only: `SongNavigation` is iPhone UI and isn't in the tvOS target,
/// and every consumer of this bridge is iOS UI too.
enum LibraryDestination: Equatable {
    case album(SongNavigation.AlbumRoute)
    case artist(SongNavigation.ArtistRoute)
}

@MainActor
enum LibraryRouteBridge {
    private(set) static var pending: LibraryDestination?

    static func open(_ destination: LibraryDestination) {
        pending = destination
        NotificationCenter.default.post(name: .dromeOpenLibraryDestination, object: nil)
    }

    static func consume() -> LibraryDestination? {
        defer { pending = nil }
        return pending
    }
}
#endif

enum NowPlayingPresenter {
    static func open() {
        NotificationCenter.default.post(name: .dromeOpenNowPlaying, object: nil)
    }
}

@MainActor
enum PlaylistPresenter {
    static let playlistIDKey = "playlistId"

    /// The playlist last asked for, kept until a Library page takes it. The
    /// notification alone can miss: the iPad / Mac sidebar mounts one page at
    /// a time, and the phone's Library tab may not have been opened yet.
    private(set) static var pending: String?

    static func open(playlistId: String) {
        pending = playlistId
        NotificationCenter.default.post(
            name: .dromeOpenPlaylist,
            object: nil,
            userInfo: [playlistIDKey: playlistId])
    }

    static func consume() -> String? {
        defer { pending = nil }
        return pending
    }
}

enum OnboardingPresenter {
    static func replay() {
        NotificationCenter.default.post(name: .dromeReplayOnboarding, object: nil)
    }
}
