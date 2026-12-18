import SwiftUI

struct ArtistDetailView: View {
    let artistID: String
    var placeholderName: String

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var downloads: DownloadManager
    @Environment(\.dromeAccent) private var dromeAccent

    @State private var artist: ArtistWithAlbums?
    @State private var topSongs: [Song] = []
    /// Broader set of library tracks for this artist (for Spotify missing filter + download).
    @State private var ownedSongs: [Song] = []
    @State private var relatedArtists: [Artist] = []
    @State private var biography: String?
    @State private var heroImageURL: URL?
    @State private var showFullBio = false
    @State private var mixBusy = false
    @State private var error: String?
    /// When the page last finished loading. Coming back to it soon after
    /// (from an album, another tab) doesn't ask the server again.
    @State private var loadedAt: Date?

    private static let freshFor: TimeInterval = 10 * 60
    /// Seconds a stalled request may hang before the page gives up on it.
    private static let artistTimeout: TimeInterval = 10
    private static let sectionTimeout: TimeInterval = 8

    private var playPool: [Song] {
        topSongs.isEmpty ? ownedSongs : topSongs
    }

    private var downloadPool: [Song] {
        ownedSongs.isEmpty ? topSongs : ownedSongs
    }

    private var isFullyDownloaded: Bool {
        guard !downloadPool.isEmpty else { return false }
        return downloadPool.allSatisfy { downloads.isDownloaded($0.id) }
    }

    /// Library tracks that aren’t already in the Top Songs preview.
    private var allSongsPreview: [Song] {
        let topIDs = Set(topSongs.prefix(5).map(\.id))
        let rest = ownedSongs.filter { !topIDs.contains($0.id) }
        return rest.isEmpty ? ownedSongs : rest
    }

    /// Status / Dynamic Island + inline nav bar — List content starts below both.
    private var heroTopBleed: CGFloat {
        #if os(macOS)
        // No status bar to draw under, and the Mac's list ignores a negative
        // row inset: the bleed only clipped the name off the hero's foot.
        return 0
        #else
        return Self.windowSafeAreaInsets.top + 44
        #endif
    }

    /// What the page knows before the server answers: the name it was opened
    /// with. The page draws from this at once instead of a loading spinner.
    private var stub: ArtistWithAlbums {
        ArtistWithAlbums(
            id: artistID, name: placeholderName, coverArt: nil,
            artistImageUrl: nil, albumCount: nil, album: nil)
    }

    var body: some View {
        Group {
            if let error, artist == nil {
                ErrorStateView(message: error) { Task { await load() } }
            } else {
                content(artist ?? stub)
            }
        }
        // Name lives on the full-bleed hero; navigationTitle still labels the back
        // button when pushing discography / related artists.
        .navigationTitle(artist?.name ?? placeholderName)
        .navigationBarTitleDisplayMode(.inline)
        .dromeDetailNavigationBackdrop()
        // Undo Search's opaque nav chrome so the hero bleeds under the status bar
        // (otherwise a black strip sits above the art).
        .background(ArtistHeroNavChrome())
        .task { await load() }
    }

    private func content(_ artist: ArtistWithAlbums) -> some View {
        List {
            Section {
                hero(artist)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }

            Section {
                actionRow(artist)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(
                        top: 10, leading: DromeTheme.Space.screen,
                        bottom: DromeTheme.Space.sm, trailing: DromeTheme.Space.screen))
                    .listRowSeparator(.hidden)
            }

            if !artist.albums.isEmpty {
                Section {
                    HorizontalAlbumRail(
                        title: nil,
                        albums: sortedAlbums(artist.albums),
                        showsReleaseMeta: false,
                        cardWidth: 140)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 12, trailing: 0))
                        .listRowSeparator(.hidden)
                }
            } else if self.artist == nil {
                // Holds the albums' place until the server answers.
                Section {
                    AlbumRailPlaceholder(cardWidth: 140)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 12, trailing: 0))
                        .listRowSeparator(.hidden)
                }
            }

            if !topSongs.isEmpty {
                songSection(
                    title: "Top Songs",
                    songs: topSongs,
                    artist: artist)
            }

            if allSongsPreview.count > 1 || (topSongs.isEmpty && !ownedSongs.isEmpty) {
                songSection(
                    title: "All Songs",
                    songs: ownedSongs.isEmpty ? allSongsPreview : ownedSongs,
                    artist: artist)
            }

            if !relatedArtists.isEmpty {
                Section {
                    HorizontalArtistRail(title: "Fans also like", artists: relatedArtists)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                }
            }

            if let biography, !biography.isEmpty {
                Section {
                    aboutSection(biography)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(
                            top: DromeTheme.Space.sm, leading: DromeTheme.Space.screen,
                            bottom: DromeTheme.Space.md, trailing: DromeTheme.Space.screen))
                }
            }

            SpotifyMissingTracksSection(
                buttonTitle: "Find popular songs you don’t have",
                query: "artist:\"\(artist.name)\"",
                ownedSongs: ownedSongs
            )
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 0, for: .scrollContent)
        // Let the hero draw under the Dynamic Island / status bar.
        .ignoresSafeArea(edges: .top)
        .toolbar {
            ToolbarItem(placement: .principal) {
                // Suppress the centered nav title over the hero art.
                Color.clear.frame(width: 1, height: 1)
            }
        }
        .toolbarColorScheme(.dark, for: .navigationBar)
    }

    @ViewBuilder
    private func songSection(
        title: String,
        songs: [Song],
        artist: ArtistWithAlbums
    ) -> some View {
        Section {
            songSectionHeader(title: title, songs: songs, artistName: artist.name)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(
                    top: DromeTheme.Space.lg, leading: DromeTheme.Space.screen,
                    bottom: 6, trailing: DromeTheme.Space.screen))
                .listRowSeparator(.hidden)

            // YouTube Music / Qobuz-style: swipe sideways through pages of song rows.
            ArtistSongPagesRail(
                songs: songs,
                pageSize: 4,
                artistName: artist.name,
                artistID: artist.id)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 8, trailing: 0))
                .listRowSeparator(.hidden)
        }
    }

    private func songSectionHeader(title: String, songs: [Song], artistName: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(DromeTheme.headlineFont)
                .foregroundStyle(.white)
            Spacer(minLength: 8)
            if songs.count > 4 {
                NavigationLink {
                    ArtistSongsListView(
                        title: title,
                        artistName: artistName,
                        artistID: artistID,
                        songs: songs)
                } label: {
                    HStack(spacing: 2) {
                        Text("See All")
                            .font(.subheadline.weight(.medium))
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(DromeTheme.muted)
                }
            }
        }
    }

    // MARK: - Hero

    private func hero(_ artist: ArtistWithAlbums) -> some View {
        let bleed = heroTopBleed
        // Taller frame + slight downward bias so faces / subjects aren’t cropped off the top.
        let heroBody: CGFloat = 400
        return ZStack(alignment: .bottomLeading) {
            // Face-aware framing keeps heads below the island; falls back to a
            // mild top bias when Vision finds no face.
            ArtistHeroArt(url: heroImageURL, topInset: bleed, waiting: self.artist == nil)

            LinearGradient(
                colors: [
                    .clear,
                    DromeTheme.background.opacity(0.55),
                    DromeTheme.background,
                ],
                startPoint: .top,
                endPoint: .bottom)

            Text(artist.name)
                .font(.system(size: 34, weight: .bold, design: .default))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.45), radius: 8, y: 2)
                .lineLimit(3)
                .minimumScaleFactor(0.75)
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.bottom, 18)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity)
        .frame(height: heroBody + bleed)
        // Negative inset pulls art under the transparent nav + Dynamic Island.
        .listRowInsets(EdgeInsets(top: -bleed, leading: 0, bottom: 0, trailing: 0))
        .accessibilityIdentifier("drome.artist.screen")
    }

    // MARK: - Actions

    /// Qobuz-style chrome: outline icons on the left, large accent Play on the right.
    private func actionRow(_ artist: ArtistWithAlbums) -> some View {
        HStack(spacing: 20) {
            actionIconButton(
                systemImage: isFullyDownloaded ? "checkmark.circle" : "arrow.down.circle",
                label: isFullyDownloaded ? "Downloaded" : "Download artist",
                disabled: downloadPool.isEmpty,
                accent: isFullyDownloaded
            ) {
                downloadArtist()
            }

            actionIconButton(
                systemImage: "shuffle",
                label: "Shuffle",
                disabled: downloadPool.isEmpty
            ) {
                // Prefer the full owned catalog over Top Songs when shuffling.
                guard !downloadPool.isEmpty else { return }
                player.playShuffled(
                    downloadPool,
                    context: PlaybackContext(label: artist.name, kind: .artist(id: artist.id)))
            }

            actionIconButton(
                systemImage: "antenna.radiowaves.left.and.right",
                label: mixBusy ? "Starting radio" : "Radio",
                disabled: mixBusy
            ) {
                Task { await startArtistRadio(artist) }
            }

            actionIconButton(
                systemImage: "square.and.arrow.up",
                label: "Share artist"
            ) {
                BoopShare.present(.artist(
                    id: artist.id, name: artist.name, coverArt: artist.coverArt,
                    photo: heroImageURL))
            }

            Spacer(minLength: 8)

            Button {
                guard !playPool.isEmpty else { return }
                player.play(
                    playPool, startAt: 0,
                    context: PlaybackContext(label: artist.name, kind: .artist(id: artist.id)))
            } label: {
                Image(systemName: "play.fill")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.black)
                    .offset(x: 1)
                    .frame(width: 56, height: 56)
                    .background(dromeAccent, in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(playPool.isEmpty)
            .accessibilityLabel("Play")
        }
        .padding(.vertical, 2)
    }

    private func actionIconButton(
        systemImage: String,
        label: String,
        disabled: Bool = false,
        accent: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.title2.weight(.regular))
                .foregroundStyle(accent ? dromeAccent : Color.white.opacity(disabled ? 0.35 : 0.92))
                .frame(width: 36, height: 36)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(label)
    }

    private func aboutSection(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("About")
                .font(DromeTheme.headlineFont)
                .foregroundStyle(.white)

            Text(text)
                .font(.subheadline)
                .foregroundStyle(DromeTheme.muted)
                .lineLimit(showFullBio ? nil : 4)
                .frame(maxWidth: .infinity, alignment: .leading)

            if text.count > 180 || text.contains("\n") {
                Button(showFullBio ? "Show less" : "Show more") {
                    withAnimation(DromeTheme.Motion.expand) {
                        showFullBio.toggle()
                    }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(DromeTheme.accent)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Actions helpers

    private func downloadArtist() {
        guard !downloadPool.isEmpty else { return }
        let name = artist?.name ?? placeholderName
        downloads.download(downloadPool, artist: name)
    }

    /// Artist radio: a few of their tracks, then similar / nearby, with Keep Playing on.
    private func startArtistRadio(_ artist: ArtistWithAlbums) async {
        guard !mixBusy else { return }
        mixBusy = true
        defer { mixBusy = false }

        var songs = await InstantMix.songs(fromArtistId: artist.id, client: session.client)
        if songs.isEmpty, let seed = playPool.first {
            songs = await InstantMix.songs(from: seed, client: session.client)
        }

        // Anchor the station on this artist so Radio doesn't open on a stranger.
        let seeds = Array(playPool.shuffled().prefix(4))
        if !seeds.isEmpty {
            var seen = Set(seeds.map(\.id))
            songs = seeds + songs.filter { seen.insert($0.id).inserted }
        }
        guard !songs.isEmpty else { return }

        if !player.autoplayEnabled { player.autoplayEnabled = true }
        player.play(
            songs, startAt: 0,
            context: PlaybackContext(label: "Radio · \(artist.name)", kind: .mix))
    }

    private func sortedAlbums(_ albums: [Album]) -> [Album] {
        albums.sorted { lhs, rhs in
            let ly = lhs.year ?? 0
            let ry = rhs.year ?? 0
            if ly != ry { return ly > ry }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    /// First available hero URL — cached portrait, then Navidrome. Never upgraded later.
    private func provisionalHeroURL(_ artist: ArtistWithAlbums) -> URL? {
        if let cached = session.artistImages.memoryURL(artistId: artist.id) {
            return cached
        }
        if let raw = artist.artistImageUrl, let url = URL(string: raw), !raw.isEmpty {
            return url
        }
        return session.artworkURL(id: artist.coverArt ?? artist.id, size: 800)
    }

    // MARK: - Load

    /// One answer from the lookups an artist page makes at once.
    private enum Piece {
        /// The page as saved on the phone at an earlier visit.
        case saved(ArtistPageSnapshot?)
        case artist(ArtistWithAlbums)
        case artistFailed(String)
        /// `nil` songs: no answer (failed, timed out or left), not "none".
        case top([Song]?, name: String)
        case info(ArtistInfo2?)
        case similar([Song]?)
        case onPhone([Song], indexComplete: Bool, name: String)
        case missing([Song])
        case related([Artist])
    }

    /// Every lookup starts together and each section paints the moment its
    /// answer lands: albums from `getArtist`, Top Songs, the bio and "Fans also
    /// like" from `getArtistInfo2`, All Songs from the phone's library copy
    /// (plus whatever the copy lacks). A lookup that fails keeps what's shown.
    private func load() async {
        if artist != nil, let loadedAt, Date().timeIntervalSince(loadedAt) < Self.freshFor {
            return
        }
        error = nil

        let id = artistID
        let client = session.client
        let library = session.library
        let serverKey = session.account.serverKey

        // Paint what's already known: a page held in memory, the portrait.
        let firstLoad = artist == nil
        let held = firstLoad ? LibraryDetailCache.artistPage(id) : nil
        if let held { paint(held) }
        if heroImageURL == nil {
            heroImageURL = session.artistImages.memoryURL(artistId: id) ?? held?.hero
        }

        let openedAs = artist?.name ?? placeholderName
        var topName = openedAs
        var ownedName = openedAs
        var loaded: ArtistWithAlbums?
        var onPhone: (songs: [Song], indexComplete: Bool)?
        var extra: [Song] = []
        var top: [Song]?
        var related: [Artist]?
        var bio: String??
        var artistFailed = false

        func refreshOwned() {
            guard let onPhone else { return }
            var byID: [String: Song] = [:]
            for song in onPhone.songs + extra { byID[song.id] = song }
            // Top Songs stay in the set so download / missing-track filters
            // agree with the Top Songs rail.
            for song in top ?? topSongs { byID[song.id] = song }
            let owned = ArtistCatalog.sortedForAllSongs(Array(byID.values))
            ownedSongs = owned
            session.ratings.ingest(owned)
        }

        await withTaskGroup(of: Piece.self) { group in
            // Nothing held, or only the albums Home fetched: the copy saved
            // at an earlier visit has the rest.
            if firstLoad, held?.topSongs == nil {
                group.addTask { .saved(await ArtistPageDisk.load(id, serverKey: serverKey)) }
            }
            group.addTask { await Self.fetchArtist(id, client: client) }
            group.addTask { await Self.fetchTop(openedAs, client: client) }
            group.addTask {
                .info(try? await client.artistInfo2(id: id, count: 12, timeout: Self.sectionTimeout))
            }
            group.addTask { await Self.findOnPhone(id, openedAs, library: library, serverKey: serverKey) }

            func findMissing(_ artist: ArtistWithAlbums, _ found: (songs: [Song], indexComplete: Bool)) {
                group.addTask {
                    .missing(await ArtistCatalog.missingOwned(
                        artist: artist, onPhone: found.songs,
                        indexComplete: found.indexComplete, client: client,
                        library: library, serverKey: serverKey))
                }
            }

            @MainActor func showRelated(_ artists: [Artist]) {
                let picked = Array(artists.prefix(12))
                session.artistImages.warmFromDisk(artistIds: picked.map(\.id))
                // Give the photos a moment so each circle paints once; any
                // still out show the server's art and arrive for next time.
                group.addTask { @MainActor in
                    _ = await PlaybackResilience.withDeadline(seconds: 0.3) {
                        await warmRelatedPortraits(picked)
                    }
                    return .related(picked)
                }
            }

            while let piece = await group.next() {
                switch piece {
                case .saved(let page):
                    // Fills only what this visit hasn't heard yet.
                    guard let page else { break }
                    if loaded == nil, artist == nil { artist = page.artist }
                    if top == nil, let saved = page.topSongs { topSongs = saved }
                    if related == nil, let saved = page.related { relatedArtists = saved }
                    if bio == nil { biography = page.biography }
                    if heroImageURL == nil, let hero = provisionalHeroURL(page.artist) {
                        heroImageURL = hero
                        ImageLoader.shared.prefetch([hero], limit: 1, priority: .userInitiated)
                    }
                    warmImages(artist: page.artist, songs: page.topSongs ?? [])

                case .artist(let fetched):
                    loaded = fetched
                    artist = fetched
                    if heroImageURL == nil, let hero = provisionalHeroURL(fetched) {
                        heroImageURL = hero
                        ImageLoader.shared.prefetch([hero], limit: 1, priority: .userInitiated)
                    }
                    // Warm the portrait for the *next* visit; this hero stays.
                    Task {
                        _ = await session.artistImages.resolve(
                            artistId: fetched.id, name: fetched.name, wishlist: session.wishlist)
                    }
                    warmImages(artist: fetched, songs: top ?? [])
                    // The page was opened with another spelling: ask again.
                    if !Self.sameName(fetched.name, topName) {
                        topName = fetched.name
                        group.addTask { await Self.fetchTop(fetched.name, client: client) }
                    }
                    if !Self.sameName(fetched.name, ownedName) {
                        ownedName = fetched.name
                        onPhone = nil
                        group.addTask {
                            await Self.findOnPhone(id, fetched.name, library: library, serverKey: serverKey)
                        }
                    } else if let onPhone {
                        findMissing(fetched, onPhone)
                    }

                case .artistFailed(let message):
                    artistFailed = true
                    if artist == nil, !Task.isCancelled { error = message }

                case .top(let songs, let name):
                    guard Self.sameName(name, topName), let songs else { break }
                    top = songs
                    topSongs = songs
                    session.ratings.ingest(songs)
                    if let shown = loaded ?? artist { warmImages(artist: shown, songs: songs) }
                    refreshOwned()

                case .info(let info):
                    if let info {
                        let text = info.plainBiography.flatMap { $0.isEmpty ? nil : $0 }
                        bio = .some(text)
                        biography = text
                    }
                    let similar = (info?.similarArtists ?? []).filter { $0.id != id && !$0.id.isEmpty }
                    if !similar.isEmpty {
                        showRelated(similar)
                    } else if !Task.isCancelled {
                        // No Last.fm agent: build the row from similar songs.
                        group.addTask {
                            .similar(try? await client.similarSongs(
                                artistId: id, count: 24, timeout: Self.sectionTimeout))
                        }
                    }

                case .similar(let songs):
                    guard let songs else { break }
                    showRelated(Self.relatedArtists(from: songs, excluding: id))

                case .related(let artists):
                    related = artists
                    relatedArtists = artists

                case .onPhone(let songs, let indexComplete, let name):
                    guard Self.sameName(name, ownedName) else { break }
                    onPhone = (songs, indexComplete)
                    refreshOwned()
                    if let loaded { findMissing(loaded, (songs, indexComplete)) }

                case .missing(let songs):
                    extra = songs
                    refreshOwned()
                }
            }
        }

        // Keep what this visit learned, never a failure as "nothing".
        if let loaded {
            var page = LibraryDetailCache.artistPage(id) ?? ArtistPageSnapshot(artist: loaded)
            page.artist = loaded
            if let top { page.topSongs = top }
            if onPhone != nil { page.owned = ownedSongs }
            if let related { page.related = related }
            if let bio { page.biography = bio }
            page.hero = heroImageURL ?? page.hero
            LibraryDetailCache.store(artistPage: page)
            ArtistPageDisk.save(page, serverKey: serverKey)
        }
        // Left for an album mid-load: finish the job on return.
        if !Task.isCancelled, !artistFailed { loadedAt = Date() }
    }

    nonisolated private static func fetchArtist(_ id: String, client: SubsonicClient) async -> Piece {
        do {
            return .artist(try await client.artist(id: id, timeout: artistTimeout))
        } catch {
            return .artistFailed(error.localizedDescription)
        }
    }

    nonisolated private static func fetchTop(_ name: String, client: SubsonicClient) async -> Piece {
        .top(try? await client.topSongs(artistName: name, count: 10, timeout: sectionTimeout), name: name)
    }

    nonisolated private static func findOnPhone(
        _ id: String, _ name: String, library: LibraryIndex, serverKey: String
    ) async -> Piece {
        let found = await ArtistCatalog.localOwned(
            artistId: id, name: name, library: library, serverKey: serverKey)
        return .onPhone(found.songs, indexComplete: found.indexComplete, name: name)
    }

    nonisolated private static func sameName(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespacesAndNewlines)
            .localizedCaseInsensitiveCompare(b.trimmingCharacters(in: .whitespacesAndNewlines))
            == .orderedSame
    }

    /// Prefetch Spotify/wishlist portraits for the related rail so each avatar
    /// paints once instead of cover → face.
    private func warmRelatedPortraits(_ artists: [Artist]) async {
        guard !artists.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for artist in artists.prefix(12) {
                group.addTask { @MainActor in
                    var url = session.artistImages.memoryURL(artistId: artist.id)
                    if url == nil {
                        url = await session.artistImages.resolve(
                            artistId: artist.id,
                            name: artist.name,
                            wishlist: session.wishlist)
                    }
                    if let url {
                        ImageLoader.shared.prefetch([url], limit: 1, priority: .utility)
                    }
                }
            }
        }
    }

    /// Start album/song cover fetches before the song lists return so rails aren't blank.
    private func warmImages(artist: ArtistWithAlbums, songs: [Song]) {
        var urls: [URL] = []
        for album in artist.albums.prefix(16) {
            if let url = session.artworkURL(id: album.coverArt ?? album.id, size: 300) {
                urls.append(url)
            }
        }
        for song in songs.prefix(12) {
            if let url = session.artworkURL(for: song, size: 96) {
                urls.append(url)
            }
        }
        ImageLoader.shared.prefetch(urls, limit: 28, priority: .userInitiated)
    }

    /// Everything a held page knows, at once.
    private func paint(_ page: ArtistPageSnapshot) {
        artist = page.artist
        if let saved = page.topSongs { topSongs = saved }
        if let saved = page.owned { ownedSongs = saved }
        if let saved = page.related { relatedArtists = saved }
        biography = page.biography
        warmImages(artist: page.artist, songs: page.topSongs ?? [])
    }

    /// Fallback “Fans also like” when Last.fm / agents aren’t configured.
    private static func relatedArtists(from songs: [Song], excluding artistId: String) -> [Artist] {
        var seen = Set<String>()
        var out: [Artist] = []
        for song in songs {
            guard let id = song.artistId, !id.isEmpty, id != artistId else { continue }
            guard seen.insert(id).inserted else { continue }
            out.append(Artist(
                id: id,
                name: song.artist ?? song.displayArtist,
                albumCount: nil,
                coverArt: song.coverArt,
                artistImageUrl: nil))
            if out.count >= 12 { break }
        }
        return out
    }

    private static var windowSafeAreaInsets: UIEdgeInsets {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .safeAreaInsets ?? .zero
    }
}

/// Grey album cards standing in for the discography while it loads.
private struct AlbumRailPlaceholder: View {
    let cardWidth: CGFloat

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ForEach(0..<3, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 8) {
                    RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous)
                        .fill(DromeTheme.elevated2)
                        .frame(width: cardWidth, height: cardWidth)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(DromeTheme.elevated2)
                        .frame(width: cardWidth * 0.7, height: 12)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(DromeTheme.elevated2)
                        .frame(width: cardWidth * 0.45, height: 10)
                }
            }
        }
        .padding(.horizontal, DromeTheme.Space.screen)
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .accessibilityHidden(true)
    }
}

// MARK: - Horizontal song pages

/// Columns of song rows you swipe sideways through (next page peeks on the right).
private struct ArtistSongPagesRail: View {
    let songs: [Song]
    var pageSize: Int = 4
    let artistName: String
    let artistID: String

    @EnvironmentObject private var player: PlayerEngine
    @Environment(\.isWideLayout) private var isWideLayout

    private var pages: [[(offset: Int, song: Song)]] {
        let indexed = Array(songs.enumerated()).map { (offset: $0.offset, song: $0.element) }
        guard pageSize > 0 else { return [indexed] }
        return stride(from: 0, to: indexed.count, by: pageSize).map { start in
            Array(indexed[start..<min(start + pageSize, indexed.count)])
        }
    }

    /// One page across a phone; on an iPad or Mac page, as many columns of
    /// at least 340pt as fit (up to three), the way Music lays out Top Songs.
    private static func pageWidth(available: CGFloat, spacing: CGFloat, wide: Bool) -> CGFloat {
        guard wide else { return max(available, 280) }
        let fit: CGFloat = ((available + spacing) / (340 + spacing)).rounded(.down)
        let columns: CGFloat = min(max(fit, 1), 3)
        return max((available - spacing * (columns - 1)) / columns, 280)
    }

    /// ~4 rows × (cover 56 + padding) ≈ page height.
    private var pageHeight: CGFloat {
        let rows = CGFloat(min(pageSize, max(songs.count, 1)))
        return rows * 68
    }

    var body: some View {
        GeometryReader { geo in
            // Match section titles (Space.screen). Peek on the trailing edge only —
            // never pad the HStack itself or viewAligned snaps later pages off-left.
            let leadingInset = DromeTheme.Space.screen
            let peek: CGFloat = 24
            let pageSpacing: CGFloat = 12
            let pageWidth = Self.pageWidth(
                available: geo.size.width - leadingInset - peek,
                spacing: pageSpacing,
                wide: isWideLayout)
            ScrollView(.horizontal, showsIndicators: false) {
                // Lazy: All Songs can run to hundreds of rows, and an eager
                // stack built every page and fetched every cover on open.
                LazyHStack(alignment: .top, spacing: pageSpacing) {
                    ForEach(Array(pages.enumerated()), id: \.offset) { _, page in
                        VStack(spacing: 0) {
                            ForEach(page, id: \.song.id) { item in
                                SongRow(
                                    song: item.song,
                                    showAlbum: true,
                                    // Nested horizontal paging owns the swipe.
                                    enablesSwipeActions: false
                                ) {
                                    player.play(
                                        songs, startAt: item.offset,
                                        context: PlaybackContext(
                                            label: artistName,
                                            kind: .artist(id: artistID)))
                                }
                                .padding(.vertical, 6)
                            }
                            Spacer(minLength: 0)
                        }
                        // Keep titles clear of the next-page peek; pad inside
                        // the fixed width so viewAligned targets stay equal.
                        .padding(.trailing, 8)
                        .frame(width: pageWidth, alignment: .topLeading)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .contentMargins(.leading, leadingInset, for: .scrollContent)
            .contentMargins(.trailing, peek, for: .scrollContent)
            .dromeIgnoreMiniPlayerScrollMargin()
        }
        .frame(height: pageHeight)
    }
}

// MARK: - See All songs

private struct ArtistSongsListView: View {
    let title: String
    let artistName: String
    let artistID: String
    let songs: [Song]

    @EnvironmentObject private var player: PlayerEngine

    var body: some View {
        List {
            ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                SongRow(song: song, showAlbum: true) {
                    player.play(
                        songs, startAt: index,
                        context: PlaybackContext(label: artistName, kind: .artist(id: artistID)))
                }
                .listRowBackground(DromeTheme.background)
                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(DromeTheme.background.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Clears opaque Search nav chrome so the artist hero can draw under the status bar.
#if os(macOS)
/// The Mac toolbar needs no clearing for the hero.
private struct ArtistHeroNavChrome: View {
    var body: some View { Color.clear.allowsHitTesting(false) }
}
#else
private struct ArtistHeroNavChrome: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async {
            Self.apply(from: uiView)
        }
    }

    @discardableResult
    private static func apply(from seed: UIView) -> Bool {
        var responder: UIView? = seed
        var host: UIViewController?
        while let current = responder {
            if let vc = current.next as? UIViewController {
                host = vc
                break
            }
            responder = current.superview
        }
        guard let host else { return false }
        let nav = host.navigationController
        let item = host.navigationItem

        let title: [NSAttributedString.Key: Any] = [.foregroundColor: UIColor.white]
        let edge = UINavigationBarAppearance()
        edge.configureWithTransparentBackground()
        edge.backgroundColor = .clear
        edge.shadowColor = .clear
        edge.titleTextAttributes = title

        let ax = host.traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        if ax {
            // Large text scrolls under the back button unless the bar is solid.
            let bar = UINavigationBarAppearance()
            bar.configureWithOpaqueBackground()
            bar.backgroundColor = UIColor(DromeTheme.background)
            bar.shadowColor = .clear
            bar.titleTextAttributes = title
            item.standardAppearance = bar
            item.scrollEdgeAppearance = bar
            item.compactAppearance = bar
        } else {
            // Hero bleeds under the status bar at the default size.
            item.standardAppearance = edge
            item.scrollEdgeAppearance = edge
            item.compactAppearance = edge
        }
        nav?.navigationBar.isTranslucent = true
        return true
    }
}
#endif
