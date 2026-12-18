import Foundation
import SwiftUI
import Combine

/// Composition root. Owns the account store and the currently active session;
/// switching accounts tears down one session and builds another, so all
/// per-user state (player, ratings, rotation, downloads) stays independent.
@MainActor
final class AppEnvironment: ObservableObject {
    static private(set) var shared: AppEnvironment!

    let accounts: AccountStore
    let database: AppDatabase
    let podcastStore: PodcastStore
    let podcastManager: PodcastManager
    let podcastPlayer: PodcastPlayer
    /// Episodes saved for offline listening (account-independent, like podcasts).
    let podcastDownloads: PodcastDownloadManager
    let sleepTimer: SleepTimerController

    @Published private(set) var session: AppSession?
    private var pendingDeepLink: URL?
    private(set) var isHandlingDeepLink = false

    init() {
        accounts = AccountStore()
        database = AppDatabase.makeShared()
        podcastStore = PodcastStore.makeDefault()
        podcastManager = PodcastManager(store: podcastStore)
        podcastPlayer = PodcastPlayer(store: podcastStore)
        let episodeDownloads = PodcastDownloadManager()
        podcastDownloads = episodeDownloads
        // A downloaded episode plays from the phone (works offline).
        podcastPlayer.localFileURL = { episode in episodeDownloads.localURL(for: episode) }
        sleepTimer = SleepTimerController()
        AppEnvironment.shared = self
        SharePlayRuntime.shared.startListening()
        // Settings, taste steering and podcasts across this Apple ID's devices.
        CloudSync.shared.start(podcasts: podcastManager)
        // Pause whichever engine is audible when the timer fires.
        sleepTimer.bind(
            pauseMusic: { [weak self] in
                guard let self, let session = self.session else { return }
                // Remember what was playing so a shake can bring it back.
                let music = session.player.isPlaying
                let book = session.audiobookPlayer.isPlaying
                let radio = session.radio.isPlaying
                let podcast = self.podcastPlayer.isPlaying
                let meditation = session.meditationPlayer.isPlaying
                self.sleepTimer.resumeAfterSleep = { [weak self, weak session] in
                    if meditation { session?.meditationPlayer.resume() }
                    else if book { session?.audiobookPlayer.resume() }
                    else if podcast { self?.podcastPlayer.resume() }
                    else if radio { session?.radio.resume() }
                    else if music { session?.player.resume() }
                }
                session.player.pause()
                session.audiobookPlayer.pause()
                session.radio.pause()
                session.meditationPlayer.pause()
            },
            pausePodcast: { [weak self] in self?.podcastPlayer.pause() })
        // Spoken audio fades out at the end of a countdown.
        sleepTimer.setFadeGain = { [weak self] gain in
            self?.session?.audiobookPlayer.setSleepFadeGain(gain)
            self?.session?.radio.setSleepFadeGain(gain)
            self?.session?.meditationPlayer.setSleepFadeGain(gain)
            self?.podcastPlayer.setSleepFadeGain(gain)
        }
        #if os(iOS) || os(macOS)
        // XCUITest: unsigned sim builds can't use the App Group keychain, so
        // activate(password from Keychain) returns early and LoginView wins.
        // Build the offline fixture session in memory — never touch Keychain.
        // (The Mac uses it for CI screenshots of the sidebar layout.)
        if Self.isUITestLaunch {
            installUITestOfflineSession()
        } else if let account = accounts.activeAccount {
            activate(account)
        }
        #if os(iOS)
        PhoneWatchSession.shared.pushFromStoredSnapshot()
        #endif
        #else
        if let account = accounts.activeAccount {
            activate(account)
        }
        #endif

        // Music ↔ podcast exclusivity on the shared audio session.
        podcastPlayer.onWillStartPlayback = { [weak self] in
            // Pause music so podcast owns audio; mini chrome swaps via
            // MiniPlayerKind (podcast episode takes priority over music current).
            // Keep the music queue — only pause — so returning from a podcast
            // (or CarPlay disconnect) can resume the same track.
            DromeDiagnostics.logPlayer("podcast will start → pause music")
            self?.session?.player.pause()
            self?.session?.audiobookPlayer.stop()
            self?.session?.radio.stop()
            self?.session?.meditationPlayer.stop()
        }
        podcastPlayer.onEpisodeEnded = { [weak self] in
            _ = self?.sleepTimer.consumeNaturalTrackEnd()
        }
        // Stale Podtrac/Art19 enclosure URLs → refresh feed and retry once.
        podcastPlayer.onRefreshEpisode = { [weak self] episode in
            guard let self else { return nil }
            await self.podcastManager.refreshFeed(feedURL: episode.showID)
            let episodes = (try? self.podcastManager.episodes(for: episode.showID)) ?? []
            return episodes.first(where: { $0.id == episode.id })
                ?? episodes.first(where: {
                    $0.title == episode.title && $0.pubDate == episode.pubDate
                })
        }

        // Quiet RSS refresh after first paint (account-independent).
        let podcasts = podcastManager
        Task { @MainActor in
            await Task.yield()
            PodcastFeedSync.refreshIfNeeded(manager: podcasts)
        }

        NotificationCenter.default.addObserver(
            forName: .podcastPlayerSeek, object: nil, queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                if let time = note.userInfo?["time"] as? TimeInterval {
                    self?.podcastPlayer.seek(to: time)
                }
            }
        }
    }

    func activate(_ account: Account) {
        let reconciled = accounts.reconcileUsernameAliases(active: account)
        guard let password = accounts.password(for: reconciled) else { return }
        bindSession(account: reconciled, password: password)
    }

    func signIn(account: Account, password: String) {
        accounts.add(account, password: password)
        // `add` may have merged into an existing same-username account (new UUID
        // discarded) — activate that stored identity so serverKey stays stable.
        let stored = accounts.storedAccount(matchingUsername: account.username) ?? account
        accounts.setActive(stored)
        activate(stored)
    }

    /// Launch arguments that request a signed-in offline fixture (no Keychain).
    /// Guarded: `installUITestOfflineSession` refuses to run without these.
    #if os(iOS) || os(macOS)
    private static let uiTestLaunchFlags = [
        "-UITestPodcastMini",
        "-UITestWalk",
        "-UITestShowOnboarding",
        "-UITestSharePlayMock",
    ]

    static var isUITestLaunch: Bool {
        let args = ProcessInfo.processInfo.arguments
        return uiTestLaunchFlags.contains { args.contains($0) }
    }

    /// In-memory `AppSession` for XCUITest / `simctl launch` with UITest flags.
    /// Works on a fresh install and when a stale saved account exists — Keychain
    /// access-group writes fail in unsigned simulator test builds, so we never
    /// round-trip the password through Keychain.
    private func installUITestOfflineSession() {
        guard Self.isUITestLaunch else {
            assertionFailure("UITest offline session requires a -UITest* launch flag")
            return
        }
        let account = Account(
            serverURL: URL(string: "http://127.0.0.1:9")!,
            username: "uitest",
            allowSelfSigned: true)
        // Best-effort metadata only — Keychain.set may fail; session does not
        // depend on a subsequent Keychain.get.
        accounts.add(account, password: "uitest")
        bindSession(account: account, password: "uitest")
        UITestLibraryFixtures.install(serverKey: account.serverKey)
    }
    #endif

    /// Binds `AppSession` with an explicit password (no Keychain read).
    private func bindSession(account: Account, password: String) {
        session?.teardown()
        session = AppSession(account: account, password: password, database: database)
        SharePlayRuntime.shared.bind(session?.player)
        session?.player.setJamDisplayName(account.username)
        accounts.setActive(account)

        // Starting / resuming music should fully yield the podcast session.
        if let session {
            session.player.onWillStartPlayback = { [weak self] in
                // Only tear down a live podcast session. stop() is now a no-op
                // when idle, but skip the log spam on every music resume/skip.
                self?.session?.audiobookPlayer.stop()
                self?.session?.radio.stop()
                self?.session?.meditationPlayer.stop()
                guard let podcast = self?.podcastPlayer,
                      podcast.currentEpisode != nil || podcast.isPlaying else { return }
                DromeDiagnostics.logPlayer("music will start → stop podcast")
                podcast.stop()
            }
            let previous = session.player.onTrackStarted
            session.player.onTrackStarted = { [weak self] song in
                AudioFocus.shared.claim(.music)
                self?.podcastPlayer.stop()
                self?.session?.audiobookPlayer.stop()
                self?.session?.radio.stop()
                self?.session?.meditationPlayer.stop()
                previous?(song)
            }
            // Books and radio pause music and unload the other spoken engines.
            session.audiobookPlayer.onWillStartPlayback = { [weak self, weak session] in
                DromeDiagnostics.logPlayer("audiobook will start → pause music")
                self?.sleepTimer.armBedtimeIfNeeded()
                session?.player.pause()
                session?.radio.stop()
                session?.meditationPlayer.stop()
                if let podcast = self?.podcastPlayer, podcast.currentEpisode != nil {
                    podcast.stop()
                }
            }
            session.audiobookPlayer.shouldPauseAtChapterEnd = { [weak self] in
                self?.sleepTimer.consumeNaturalTrackEnd() ?? false
            }
            session.radio.onWillStartPlayback = { [weak self, weak session] in
                DromeDiagnostics.logPlayer("radio will start → pause music")
                session?.player.pause()
                session?.audiobookPlayer.stop()
                session?.meditationPlayer.stop()
                if let podcast = self?.podcastPlayer, podcast.currentEpisode != nil {
                    podcast.stop()
                }
            }
            // Meditation pauses music and unloads the other spoken engines.
            session.meditationPlayer.onWillStartPlayback = { [weak self, weak session] in
                DromeDiagnostics.logPlayer("meditation will start → pause music")
                session?.player.pause()
                session?.audiobookPlayer.stop()
                session?.radio.stop()
                if let podcast = self?.podcastPlayer, podcast.currentEpisode != nil {
                    podcast.stop()
                }
            }
            session.player.shouldPauseAtNaturalTrackEnd = { [weak self] in
                self?.sleepTimer.consumeNaturalTrackEnd() ?? false
            }
            session.player.holdsNaturalTrackEnd = { [weak self] in
                self?.sleepTimer.isEndOfTrack ?? false
            }
        }

        NotificationCenter.default.post(name: .dromeSessionChanged, object: nil)
        #if os(iOS)
        PhoneWatchSession.shared.pushFromStoredSnapshot()
        #endif
        #if os(iOS) || os(macOS)
        consumePendingDeepLink()
        #endif
    }

    func signOut() {
        SharePlayRuntime.shared.bind(nil)
        session?.teardown()
        session = nil
        accounts.setActive(nil)
        NotificationCenter.default.post(name: .dromeSessionChanged, object: nil)
    }

    #if os(iOS) || os(macOS)
    func handleDeepLink(_ url: URL) {
        pendingDeepLink = url
        isHandlingDeepLink = true
        guard session != nil else { return }
        Task { await playDeepLink(url) }
    }

    func consumePendingOpen() {
        guard session != nil, !isHandlingDeepLink else { return }
        guard MessagesShareBridge.peekPendingOpen() != nil else { return }
        isHandlingDeepLink = true
        Task { await playDeepLink(nil) }
    }

    private func consumePendingDeepLink() {
        guard let url = pendingDeepLink else { return }
        pendingDeepLink = nil
        Task { await playDeepLink(url) }
    }

    private func playDeepLink(_ url: URL?) async {
        defer {
            pendingDeepLink = nil
            isHandlingDeepLink = false
        }
        guard let session else { return }

        if let url, let context = DeepLink.contextPlay(from: url) {
            await playContextDeepLink(context, session: session)
            if context.entryId.hasPrefix("playlist:") {
                let id = String(context.entryId.dropFirst("playlist:".count))
                PlaylistPresenter.open(playlistId: id)
            }
            return
        }

        if let url, let playlistId = DeepLink.playlistID(from: url) {
            await playContextDeepLink(
                DeepLink.ContextPlay(
                    resumeKey: "playlist:\(playlistId)",
                    entryId: "playlist:\(playlistId)",
                    songId: nil),
                session: session)
            PlaylistPresenter.open(playlistId: playlistId)
            return
        }

        if let url, let albumId = DeepLink.albumID(from: url) {
            await openSharedAlbum(albumId, session: session)
            return
        }

        if let url, let artistId = DeepLink.artistID(from: url) {
            await openSharedArtist(artistId, session: session)
            return
        }

        if let url, let bookId = DeepLink.bookID(from: url) {
            await openSharedBook(bookId, session: session)
            return
        }

        if let url, let feed = DeepLink.podcastFeed(from: url) {
            await openSharedPodcast(feed: feed, playing: nil)
            return
        }

        if let url, let episode = DeepLink.episode(from: url) {
            await openSharedPodcast(feed: episode.feed, playing: episode.id)
            return
        }

        if let url, let station = DeepLink.radioStation(from: url) {
            ListenRoutes.open(.radio)
            // A link can name any stream, so it plays after a yes.
            let host = URL(string: station.stream)?.host ?? station.stream
            guard await LinkPrompt.confirm(
                title: "Play “\(station.name)”?",
                message: "This station streams from \(host).",
                action: "Play") else { return }
            session.radio.play(InternetRadioStation(
                id: station.id, name: station.name, streamUrl: station.stream, homePageUrl: station.homePage))
            return
        }

        let pending = MessagesShareBridge.consumePendingOpen()
        var songId = url.flatMap { DeepLink.songID(from: $0) } ?? pending?.id
        if songId == nil, let url, DeepLink.isShareCard(url) {
            let info = await fetchShareInfo(from: url)
            // Stations, podcasts, challenges…: the page knows the app link.
            // Pages from a friend's own server work too; anything that would
            // start playing from a link asks first (see LinkPrompt).
            if let deep = info?.deep.flatMap(URL.init(string:)), deep.scheme == "drome" {
                if let challenge = GameChallenge.from(url: deep) {
                    ArcadeStore.shared.receive(challenge)
                } else {
                    await playDeepLink(deep)
                }
                return
            }
            songId = info?.songId
        }
        guard let songId, !songId.isEmpty else { return }
        do {
            let song = try await session.client.song(id: songId)
            session.player.play(
                [song], startAt: 0,
                context: PlaybackContext(label: song.title, kind: .search))
            NowPlayingPresenter.open()
        } catch {
            guard let pending, pending.id == songId else { return }
            let song = Song(
                id: pending.id,
                title: pending.title.isEmpty ? "Track" : pending.title,
                album: pending.album.isEmpty ? nil : pending.album,
                albumId: nil,
                artist: pending.artist.isEmpty ? nil : pending.artist,
                artistId: nil,
                artists: nil,
                track: nil,
                discNumber: nil,
                year: nil,
                genre: nil,
                coverArt: pending.coverArt,
                size: nil,
                suffix: nil,
                duration: nil,
                bitRate: nil,
                samplingRate: nil,
                bitDepth: nil,
                contentType: nil,
                path: nil,
                playCount: nil,
                userRating: nil,
                starred: nil,
                created: nil)
            session.player.play(
                [song], startAt: 0,
                context: PlaybackContext(label: song.title, kind: .search))
            NowPlayingPresenter.open()
        }
    }

    private func playContextDeepLink(_ context: DeepLink.ContextPlay, session: AppSession) async {
        let player = session.player
        if player.resumeSession(forKey: context.resumeKey) {
            NowPlayingPresenter.open()
            return
        }

        let entryId = context.entryId
        let startSongId = context.songId

        if entryId.hasPrefix("playlist:") {
            let id = String(entryId.dropFirst("playlist:".count))
            guard let playlist = try? await session.client.playlist(id: id),
                  !playlist.songs.isEmpty else { return }
            LibraryDetailCache.store(playlist: playlist)
            let start = startSongId.flatMap { sid in playlist.songs.firstIndex(where: { $0.id == sid }) } ?? 0
            let kind: PlaybackContext.Kind = playlist.name == RotationManager.playlistName
                ? .outOfRotation
                : .playlist(id: id)
            player.play(playlist.songs, startAt: start,
                        context: PlaybackContext(label: playlist.name, kind: kind))
            NowPlayingPresenter.open()
            return
        }

        if entryId.hasPrefix("album:") {
            let id = String(entryId.dropFirst("album:".count))
            guard let album = try? await session.client.album(id: id),
                  !album.songs.isEmpty else { return }
            let start = startSongId.flatMap { sid in album.songs.firstIndex(where: { $0.id == sid }) } ?? 0
            player.play(album.songs, startAt: start,
                        context: PlaybackContext(label: album.name, kind: .album(id: id)))
            NowPlayingPresenter.open()
            return
        }

        if entryId.hasPrefix("song:") {
            let id = String(entryId.dropFirst("song:".count))
            if let song = try? await session.client.song(id: id) {
                player.play([song], startAt: 0,
                            context: PlaybackContext(label: song.title, kind: .search))
                NowPlayingPresenter.open()
            }
            return
        }

        if entryId.hasPrefix("mix:") {
            let mixKey = String(entryId.dropFirst("mix:".count))
            if mixKey.hasPrefix("genre:") {
                let name = String(mixKey.dropFirst("genre:".count))
                let songs = (try? await session.client.songsByGenre(name, count: 200)) ?? []
                guard !songs.isEmpty else { return }
                player.play(songs, startAt: 0,
                            context: PlaybackContext(label: name, kind: .genre))
                NowPlayingPresenter.open()
                return
            }
            if mixKey.hasPrefix("artist:") {
                let artistId = String(mixKey.dropFirst("artist:".count))
                let songs = (try? await session.client.topSongs(artistName: artistId, count: 40)) ?? []
                guard !songs.isEmpty else { return }
                player.play(songs, startAt: 0,
                            context: PlaybackContext(label: artistId, kind: .artist(id: artistId)))
                NowPlayingPresenter.open()
                return
            }
            if mixKey.hasPrefix("outOfRotation"), let playlistID = session.rotation.playlist?.id {
                await playContextDeepLink(
                    DeepLink.ContextPlay(resumeKey: "outOfRotation", entryId: "playlist:\(playlistID)", songId: startSongId),
                    session: session)
                return
            }
            if player.resumeSession(forKey: context.resumeKey) {
                NowPlayingPresenter.open()
            }
        }
    }

    func playWatchContext(resumeKey: String, entryId: String, songId: String?) async {
        guard let session else { return }
        await playContextDeepLink(
            DeepLink.ContextPlay(resumeKey: resumeKey, entryId: entryId, songId: songId),
            session: session)
    }

    func playWatchPlaylist(id: String) async {
        guard let session else { return }
        await playContextDeepLink(
            DeepLink.ContextPlay(
                resumeKey: "playlist:\(id)",
                entryId: "playlist:\(id)",
                songId: nil),
            session: session)
    }

    #if os(iOS)
    /// Instant Mix / Song Radio kicked off from Apple Watch.
    func startWatchSongRadio() async {
        guard let session else { return }
        var seed = session.player.current?.song
        if seed == nil {
            seed = (try? database.recentPlays(userKey: session.account.userKey, limit: 1))?.first
        }
        guard let seed else { return }
        let songs = await InstantMix.songs(from: seed, client: session.client, count: 40)
        guard songs.count > 1 else { return }
        let context = PlaybackContext(
            label: "Song Radio · \(seed.artist ?? seed.title)",
            kind: .mix)
        if session.player.current?.song.id == seed.id {
            session.player.adoptUpcomingMix(songs, context: context)
        } else {
            session.player.play(songs, startAt: 0, context: context)
        }
        PhoneWatchSession.shared.broadcast(
            session: session, database: database, priority: .full)
    }
    #endif

    /// A shared album opens its page (when it's on this server).
    private func openSharedAlbum(_ id: String, session: AppSession) async {
        guard let album = try? await session.client.album(id: id, timeout: 10) else {
            DromeDiagnostics.logNetwork("shared album \(id) isn't on this server")
            LinkPrompt.notice(title: "Album not found", message: "That album isn’t on your server.")
            return
        }
        let route = SongNavigation.AlbumRoute(album: Album(
            id: album.id, name: album.name, artist: album.artist, artistId: album.artistId,
            coverArt: album.coverArt, songCount: album.songCount, duration: album.duration,
            playCount: nil, created: nil, year: album.year, genre: album.genre,
            userRating: album.userRating))
        LibraryRouteBridge.open(.album(route))
    }

    private func openSharedArtist(_ id: String, session: AppSession) async {
        guard let artist = try? await session.client.artist(id: id, timeout: 10) else {
            DromeDiagnostics.logNetwork("shared artist \(id) isn't on this server")
            LinkPrompt.notice(title: "Artist not found", message: "That artist isn’t on your server.")
            return
        }
        LibraryDetailCache.seed(artist: artist)
        LibraryRouteBridge.open(.artist(SongNavigation.ArtistRoute(artistId: artist.id, name: artist.name)))
    }

    /// Books are albums on the server, so a friend on the same server can open one.
    private func openSharedBook(_ id: String, session: AppSession) async {
        if let book = session.audiobooks.books.first(where: { $0.id == id }) {
            ListenRoutes.open(.book(book))
            return
        }
        guard let album = try? await session.client.album(id: id, timeout: 10) else {
            DromeDiagnostics.logNetwork("shared book \(id) isn't on this server")
            LinkPrompt.notice(title: "Book not found", message: "That book isn’t on your server.")
            return
        }
        var book = Audiobook(
            id: album.id, title: album.name, author: album.artist, coverArt: album.coverArt,
            duration: album.duration, partCount: album.songCount)
        book.year = album.year
        book.genre = album.genre
        ListenRoutes.open(.book(book))
    }

    /// Opens a shared show (subscribed or not) and, for an episode link, plays it.
    private func openSharedPodcast(feed: String, playing episodeID: String?) async {
        var show = podcastManager.subscribedShows.first { $0.feedURL == feed }
        var episodes: [PodcastEpisode] = []
        if show == nil || episodeID != nil, let url = URL(string: feed) {
            if let fetched = try? await RSSPodcastParser.fetchFeed(url: url) {
                show = show ?? fetched.0
                episodes = fetched.1
            }
        }
        guard let show else {
            DromeDiagnostics.logNetwork("shared podcast feed didn't load")
            return
        }
        ListenRoutes.open(.podcast(show))
        if let episodeID {
            if episodes.isEmpty {
                episodes = (try? await podcastManager.episodesForBrowse(feedURL: feed)) ?? []
            }
            // The show opens; the episode plays after a yes (a link can name any feed).
            if let episode = episodes.first(where: { $0.id == episodeID }),
               await LinkPrompt.confirm(title: "Play “\(episode.title)”?", message: show.title, action: "Play") {
                podcastPlayer.play(episode, resumeFromSaved: true)
            }
        }
    }

    private struct ShareInfo: Decodable {
        var songId: String?
        var deep: String?
    }

    private func fetchShareInfo(from url: URL) async -> ShareInfo? {
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        comps?.query = nil
        guard var infoURL = comps?.url else { return nil }
        // Strip /cover if a cover URL was somehow opened.
        if infoURL.lastPathComponent == "cover" {
            infoURL.deleteLastPathComponent()
        }
        var request = URLRequest(url: infoURL)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 8
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(ShareInfo.self, from: data)
    }
    #endif

    func remove(_ account: Account) {
        if session?.account.id == account.id {
            session?.teardown()
            session = nil
        }
        accounts.remove(account)
        if let next = accounts.activeAccount {
            activate(next)
        } else {
            NotificationCenter.default.post(name: .dromeSessionChanged, object: nil)
        }
    }
}

/// Everything scoped to one signed-in Navidrome user.
@MainActor
final class AppSession: ObservableObject, Identifiable {
    let account: Account
    let client: SubsonicClient
    let database: AppDatabase
    let library: LibraryIndex
    let ratings: RatingsStore
    let rotation: RotationManager
    let downloads: DownloadManager
    let player: PlayerEngine
    let lyricsService: LyricsService
    let lyricsIndexer: LyricsIndexer
    let artistImages: ArtistImageStore
    let connectivity: ConnectivityMonitor
    let connect: ConnectController?
    /// Audiobooks from the Navidrome "Audiobooks" library (or genre).
    let audiobooks: AudiobookLibrary
    let audiobookPlayer: AudiobookPlayer
    /// Navidrome internet radio stations.
    let radio: RadioPlayer
    /// Meditations from a Navidrome "Meditation" library (or genre).
    let meditations: MeditationLibrary
    let meditationPlayer: MeditationPlayer
    /// Karaoke mode (instrumentals from the companion). In memory only.
    private(set) lazy var singAlong = SingAlongController(session: self)
    /// Cached Connect HTTP client; recreating URLSession on every access leaks sessions.
    private var cachedConnectClient: DromeConnectClient?
    private var cachedConnectClientKey: String?
    private var playbackSideEffectCancellables = Set<AnyCancellable>()
    private var listenCatalogCancellable: AnyCancellable?
    private var listenAddressCancellable: AnyCancellable?
    private var reachabilityProbeTask: Task<Void, Never>?
    private var artistOwnershipCache: [String: ArtistOwnership]?
    private var artistOwnershipServerKey: String?
    /// Remote cover URLs for the current base host. Building one walks
    /// URLComponents plus the media-auth query on every row, every frame.
    private var remoteArtworkURLs: [String: URL] = [:]
    private var remoteArtworkBase: String?

    var id: UUID { account.id }

    func songsIndexComplete() async -> Bool {
        let key = account.serverKey
        let index = library
        return await Task.detached(priority: .utility) {
            (try? index.isComplete(kind: .songs, serverKey: key)) ?? false
        }.value
    }

    func artistOwnershipStats(forceRefresh: Bool = false) async -> [String: ArtistOwnership] {
        let key = account.serverKey
        if !forceRefresh, artistOwnershipServerKey == key, let artistOwnershipCache {
            return artistOwnershipCache
        }
        let index = library
        let stats = await Task.detached(priority: .utility) {
            (try? index.buildArtistOwnershipStats(serverKey: key)) ?? [:]
        }.value
        artistOwnershipCache = stats
        artistOwnershipServerKey = key
        return stats
    }

    func invalidateArtistOwnershipCache() {
        artistOwnershipCache = nil
        artistOwnershipServerKey = nil
    }

    /// Prefer locally downloaded cover art when present (offline-safe).
    /// Remote / Funnel hosts clamp `size` via `PlaybackPreferences.remoteCoverMaxSize`
    /// (floor `minimumCoverSize` so we never pull muddy thumbs).
    /// Local files are tagged with `?size=` so ImageLoader downsamples for list cells
    /// instead of painting hero-resolution bitmaps in every row.
    func artworkURL(id: String?, size: Int = 600) -> URL? {
        let clamped = PlaybackPreferences.clampedCoverSize(
            size, serverHost: account.serverURL.host)
        if let local = downloads.localCoverURL(coverId: id) {
            return ImageLoader.sizedFileURL(local, size: clamped)
        }
        guard let id, !id.isEmpty else { return nil }
        let base = client.baseURL.absoluteString
        if remoteArtworkBase != base {
            remoteArtworkURLs.removeAll(keepingCapacity: true)
            remoteArtworkBase = base
        }
        let key = "\(id)|\(clamped)"
        if let cached = remoteArtworkURLs[key] { return cached }
        guard let url = client.coverArtURL(id: id, size: clamped) else { return nil }
        if remoteArtworkURLs.count > 4000 {
            remoteArtworkURLs.removeAll(keepingCapacity: true)
        }
        remoteArtworkURLs[key] = url
        return url
    }

    func artworkURL(for song: Song, size: Int = 600) -> URL? {
        // Deezer / Spotify preview covers are absolute https URLs in `coverArt`.
        if let raw = song.coverArt?.trimmingCharacters(in: .whitespacesAndNewlines),
           let url = URL(string: raw),
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            return url
        }
        return artworkURL(id: song.coverArt ?? song.albumId ?? song.id, size: size)
    }

    var wishlist: DromeWishlistClient? {
        account.wishlistURL.map { url in
            DromeWishlistClient(baseURL: url, session: client.session,
                                authItems: { [client] in client.authQueryItems() })
        }
    }

    var connectClient: DromeConnectClient? {
        guard let url = account.wishlistURL else {
            cachedConnectClient = nil
            cachedConnectClientKey = nil
            return nil
        }
        let key = connectCacheKey(url: url)
        if cachedConnectClientKey == key, let cached = cachedConnectClient {
            return cached
        }
        let built = makeConnectClient(baseURL: url)
        cachedConnectClient = built
        cachedConnectClientKey = key
        return built
    }

    private func connectCacheKey(url: URL) -> String {
        Self.connectCacheKey(url: url, account: account)
    }

    private func makeConnectClient(baseURL: URL) -> DromeConnectClient {
        Self.makeConnectClient(account: account, client: client, baseURL: baseURL)
    }

    private static func connectCacheKey(url: URL, account: Account) -> String {
        "\(url.absoluteString)|\(account.allowSelfSigned)|\(account.username)"
    }

    private static func makeConnectClient(
        account: Account, client: SubsonicClient, baseURL: URL
    ) -> DromeConnectClient {
        // Short timeouts so a wedged companion can't stall the Connect loop for minutes.
        // Don't wait for connectivity — a refused LAN host should fail fast and backoff.
        let connectConfig = URLSessionConfiguration.default
        connectConfig.timeoutIntervalForRequest = 6
        connectConfig.timeoutIntervalForResource = 12
        connectConfig.waitsForConnectivity = false
        connectConfig.httpMaximumConnectionsPerHost = 2
        let connectSession = URLSession(
            configuration: connectConfig,
            delegate: account.allowSelfSigned
                ? ServerTrustDelegate(trustedHost: baseURL.host)
                : nil,
            delegateQueue: nil)
        return DromeConnectClient(
            baseURL: baseURL,
            session: connectSession,
            authItems: { client.authQueryItems() })
    }

    init(account: Account, password: String, database: AppDatabase) {
        self.account = account
        self.database = database
        // Before DownloadManager / ratings bind keys: fold LAN↔Tailscale aliases
        // so re-login via a different IP pathway keeps downloads & prefs.
        LibraryIdentityMigration.adoptAliases(for: account, database: database)
        library = LibraryIndex(database: database)
        let subsonicClient = SubsonicClient(account: account, password: password)
        client = subsonicClient
        ratings = RatingsStore(client: client, database: database, userKey: account.userKey)
        rotation = RotationManager(client: client, database: database, userKey: account.userKey)
        ratings.rotation = rotation
        downloads = DownloadManager(client: client, database: database, serverKey: account.serverKey)
        player = PlayerEngine(client: client, ratings: ratings, rotation: rotation, downloads: downloads)
        // Before Home's first requests: applies the saved music-library scope.
        audiobooks = AudiobookLibrary(client: client, serverKey: account.serverKey)
        // Downloaded books open and play without the server.
        audiobooks.downloadedSongs = { [downloads] bookID in downloads.downloadedSongs(albumId: bookID) }
        audiobooks.localFileURL = { [downloads] songID in downloads.localURL(songId: songID) }
        audiobookPlayer = AudiobookPlayer(
            library: audiobooks,
            client: client,
            localFileURL: { [downloads] songID in downloads.localURL(songId: songID) })
        radio = RadioPlayer(client: client, serverKey: account.serverKey)
        meditations = MeditationLibrary(client: client, serverKey: account.serverKey)
        meditationPlayer = MeditationPlayer(
            library: meditations,
            client: client,
            localFileURL: { [downloads] songID in downloads.localURL(songId: songID) })
        if let wishlistURL = account.wishlistURL {
            let built = Self.makeConnectClient(account: account, client: client, baseURL: wishlistURL)
            cachedConnectClient = built
            cachedConnectClientKey = Self.connectCacheKey(url: wishlistURL, account: account)
            let controller = ConnectController(client: built, player: player)
            connect = controller
            controller.start()
        } else {
            connect = nil
        }
        let userKey = account.userKey
        let sessionStore = PlaybackSessionStore(userKey: userKey)
        player.attachSessionStore(sessionStore)
        // Restore last queue into the mini player (paused) after first paint.
        // Hold off while a Messages deep link is in flight so we don't paint
        // an empty Now Playing or overwrite the card's track.
        Task { @MainActor [player] in
            await Task.yield()
            var spins = 0
            while AppEnvironment.shared.isHandlingDeepLink, spins < 25 {
                try? await Task.sleep(nanoseconds: 80_000_000)
                spins += 1
            }
            _ = player.restorePersistedSessionIfNeeded()
        }
        player.autoplayProvider = AutoplayProvider(
            client: client, ratings: ratings, rotation: rotation,
            database: database, userKey: userKey)
        lyricsService = LyricsService(
            database: database,
            client: subsonicClient,
            serverKey: account.serverKey,
            wishlist: account.wishlistURL.map { url in
                DromeWishlistClient(
                    baseURL: url,
                    session: subsonicClient.session,
                    authItems: { subsonicClient.authQueryItems() })
            },
            offlineLyricsURL: { [downloads] songId in
                downloads.localLyricsURL(songId: songId)
            })
        downloads.bindLyricsService(lyricsService)
        lyricsIndexer = LyricsIndexer(client: client, database: database,
                                      lyricsService: lyricsService, serverKey: account.serverKey)
        artistImages = ArtistImageStore(database: database, serverKey: account.serverKey)
        connectivity = ConnectivityMonitor()
        observeNetworkReachabilityReprobe()

        // Covers are cached per server (not per address), and a cover URL built
        // for the home address is fetched from whichever address answers.
        let imageClient = client
        ImageLoader.shared.configure(
            session: client.imageSession,
            namespace: account.serverKey,
            addresses: [account.homeURL, account.serverURL].compactMap { $0 },
            currentBase: { [weak imageClient] in imageClient?.baseURL })
        let coverClient = client
        Task {
            await CoverFinder.shared.configure(
                subjectProvider: CoverFinder.subjectProvider(client: coverClient))
        }
        Task {
            await ServerReachability.probeAndSelect(client: client, account: account)
            await rotation.refresh()
            // Starred auto-download competes with Home rails on a slow path —
            // wait until Home has had a chance to paint from cache + refresh.
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            await AutoDownloadRules.syncStarredIfNeeded(client: client, downloads: downloads)
        }
        lyricsIndexer.start()

        // Aura-style full corpus (stamp/TTL) — defer so Home's short list
        // fetches aren't starved on a 6-connection non-VPN path.
        let mirrorSession = self
        // Search genres: saved grid + covers now, on-phone rebuild in the background.
        GenreCatalog.shared.warm(session: self)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            LibraryMirrorSync.refreshIfNeeded(session: mirrorSession)
        }
        // Find meditation packs / books now (not only when Listen opens) so
        // they stay out of Home, mixes and shuffle from the first launch.
        Task { @MainActor [weak mirrorSession] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let mirrorSession else { return }
            mirrorSession.meditations.refreshIfNeeded()
            mirrorSession.audiobooks.refreshIfNeeded()
        }
        // Launch lookups may have gone to the home address before the app
        // switched to the away one: look again at the address that answers.
        listenAddressCancellable = NotificationCenter.default
            .publisher(for: .dromeServerBaseURLChanged)
            .receive(on: RunLoop.main)
            .sink { [weak mirrorSession] _ in
                guard let mirrorSession else { return }
                Task { @MainActor in
                    await mirrorSession.meditations.refresh()
                    await mirrorSession.audiobooks.refresh()
                }
            }
        // New meditation packs / books found: drop them from the library copy.
        listenCatalogCancellable = NotificationCenter.default
            .publisher(for: .dromeListenCatalogChanged)
            .debounce(for: .seconds(2), scheduler: RunLoop.main)
            .sink { [weak mirrorSession] _ in
                guard let mirrorSession else { return }
                LibraryMirrorSync.refreshIfNeeded(session: mirrorSession)
            }

        // Pause library lyrics crawling while audio is playing so indexing
        // network I/O cannot starve the stream.
        player.$isPlaying
            .removeDuplicates()
            .debounce(for: .milliseconds(800), scheduler: RunLoop.main)
            .sink { [weak lyricsIndexer] playing in
                guard let lyricsIndexer else { return }
                if playing {
                    lyricsIndexer.stop()
                } else if lyricsIndexer.isEnabled {
                    lyricsIndexer.start()
                }
            }
            .store(in: &playbackSideEffectCancellables)

        // Offline downloads fight FLAC/lossy streams on the same LAN — park
        // them while we're pulling audio over HTTP.
        Publishers.CombineLatest(player.$isPlaying, player.$current)
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak downloads] playing, current in
                let streamingRemote = playing
                    && current.map { downloads?.localURL(songId: $0.song.id) == nil } == true
                downloads?.setStreamingPriority(streamingRemote)
            }
            .store(in: &playbackSideEffectCancellables)

        startLyricsWarmup()

        // Nested ObservableObject — bubble changes so alerts / UI bound to
        // `session.connect?.…` actually refresh (e.g. switch-device prompt).
        // Only the values views read through the session are forwarded: the
        // Connect poll loop republishes devices / session every couple of
        // seconds, and forwarding all of that re-rendered every screen.
        if let connect {
            Publishers.MergeMany([
                connect.$isRemote.removeDuplicates().dropFirst()
                    .map { _ in () }.eraseToAnyPublisher(),
                connect.$showSwitchPrompt.removeDuplicates().dropFirst()
                    .map { _ in () }.eraseToAnyPublisher(),
                connect.$switchPromptDeviceName.removeDuplicates().dropFirst()
                    .map { _ in () }.eraseToAnyPublisher(),
                connect.$notice.removeDuplicates().dropFirst()
                    .map { _ in () }.eraseToAnyPublisher(),
                connect.$remoteSession.map { $0?.isPlaying }.removeDuplicates().dropFirst()
                    .map { _ in () }.eraseToAnyPublisher(),
            ])
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &playbackSideEffectCancellables)
        }

        // History writes must never contend with the audio render path.
        player.onTrackStarted = { [weak self, player] song in
            guard let self else { return }
            let context = player.context
            Task.detached(priority: .utility) {
                try? database.recordPlay(userKey: userKey, song: song, context: context)
                #if os(iOS)
                await MainActor.run {
                    self.ratings.notePlay(song)
                    WidgetRecentSync.refresh(session: self, database: database)
                    HousemateSync.shared.noteStarted(song, session: self)
                }
                #endif
            }
        }

        player.onEarlySkip = { [weak self] song in
            guard let self else { return }
            self.ratings.noteEarlySkip(song)
            // Inside a vibe mix the skip also says "not this vibe" — so the
            // song sits out of that vibe without leaving the others.
            if TastePreferences.learnsFromSkips,
               let context = self.player.context, context.kind == .mix,
               let vibe = VibeFeedbackStore.vibe(forMixLabel: context.label) {
                VibeFeedbackStore.noteSkip(song, vibe: vibe, userKey: self.account.userKey)
            }
        }

        #if os(iOS)
        WidgetRecentSync.refresh(session: self, database: database)
        WidgetRecentSync.bindPlayback(session: self, database: database)
        WidgetCommandBridge.startObserving { [weak self] command in
            self?.handleWidgetCommand(command)
        }
        #endif
    }

    #if os(iOS)
    func handleWidgetCommand(_ command: WidgetCommand) {
        let remote = connect?.isRemote == true
        switch command {
        case .togglePlay:
            if remote {
                let playing = connect?.remoteSession?.isPlaying == true
                Task {
                    await connect?.sendRemote(
                        playing ? ConnectCommandType.pause : ConnectCommandType.play)
                }
            } else {
                player.playPause()
            }
        case .next:
            if remote {
                Task { await connect?.sendRemote(ConnectCommandType.next) }
            } else {
                player.next()
            }
        case .previous:
            if remote {
                Task { await connect?.sendRemote(ConnectCommandType.previous) }
            } else {
                player.previous(preferPreviousTrack: true)
            }
        case .toggleLike:
            guard let song = player.current?.song else { return }
            let current = ratings.rating(for: song)
            ratings.setRating(current >= 5 ? 0 : 5, for: song)
            WidgetRecentSync.refresh(session: self, database: database)
        case .toggleOutOfRotation:
            guard let song = player.current?.song else { return }
            Task {
                if rotation.contains(song.id) {
                    await rotation.remove(song, manual: true)
                } else {
                    await rotation.add(song, manual: true)
                }
                WidgetRecentSync.refresh(session: self, database: database)
            }
        case .playVibe:
            guard let raw = WidgetCommandBridge.consumePlayVibeID(),
                  let vibe = MoodVibe(rawValue: raw) else { return }
            Task {
                await MoodPlayer.play(vibe, session: self)
                WidgetRecentSync.refresh(session: self, database: database)
            }
        }
    }
    #endif

    /// Fetch the full lyric sheet when the song starts, and the next song's
    /// sheet with it. Unpinned sheets expire inside `LyricsService`.
    private func startLyricsWarmup() {
        let currentIds = player.$current.map { item -> String? in
            item?.song.id
        }
        let nextIds = player.$userQueue
            .combineLatest(player.$contextQueue)
            .map { user, context -> String? in
                user.first?.song.id ?? context.first?.song.id
            }
        currentIds.combineLatest(nextIds)
            .removeDuplicates { previous, next in
                previous.0 == next.0 && previous.1 == next.1
            }
            .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
            .sink { [weak self] currentId, _ in
                guard let self, let currentId,
                      let song = self.player.current?.song, song.id == currentId else { return }
                let upcoming = self.player.userQueue.first?.song ?? self.player.contextQueue.first?.song
                let lyrics = self.lyricsService
                Task {
                    await lyrics.noteNowPlaying(current: song, upcoming: upcoming)
                }
            }
            .store(in: &playbackSideEffectCancellables)
    }

    /// Re-run home/away ping when Wi‑Fi / cellular / Tailscale flaps. Without
    /// this, a dead LAN `baseURL` sticks until force-quit even after away comes back.
    private func observeNetworkReachabilityReprobe() {
        NotificationCenter.default.publisher(for: .dromeNetworkPathChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                let regained = (note.userInfo?["regained"] as? Bool) ?? false
                self?.scheduleReachabilityReprobe(regained: regained)
            }
            .store(in: &playbackSideEffectCancellables)
    }

    private func scheduleReachabilityReprobe(regained: Bool) {
        reachabilityProbeTask?.cancel()
        reachabilityProbeTask = Task { @MainActor [weak self] in
            // Debounce dual-stack wifi↔wifi+cell flaps; regain recovers sooner.
            let delayNs: UInt64 = regained ? 400_000_000 : 1_200_000_000
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self else { return }
            var outcome = await ServerReachability.probeAndSelect(
                client: self.client, account: self.account)
            DromeDiagnostics.logNetwork(
                "reachability re-probe after path change → \(outcome.rawValue)")
            // Back on home Wi-Fi the LAN server often isn't answering yet when
            // the path flips, which strands playback on the away URL. Look
            // again a couple of times; a newer path change cancels this.
            for delay: UInt64 in [20, 90] {
                guard outcome == .away || outcome == .unreachable,
                      self.account.homeURL != nil,
                      ConnectivityMonitor.lastHasWiFi else { return }
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                guard !Task.isCancelled else { return }
                outcome = await ServerReachability.probeAndSelect(
                    client: self.client, account: self.account)
                DromeDiagnostics.logNetwork(
                    "reachability home retry after \(delay)s → \(outcome.rawValue)")
            }
        }
    }

    func teardown() {
        reachabilityProbeTask?.cancel()
        reachabilityProbeTask = nil
        playbackSideEffectCancellables.removeAll()
        #if os(iOS)
        WidgetCommandBridge.stopObserving()
        #endif
        connect?.stop()
        audiobookPlayer.shutdown()
        radio.shutdown()
        meditationPlayer.shutdown()
        player.shutdown()
        lyricsIndexer.stop()
        downloads.invalidate()
    }
}
