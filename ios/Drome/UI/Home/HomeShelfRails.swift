import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Loads Home's "Your favorite artists" and "Random albums".
///
/// Favorites paint from the last ranking, then re-rank from this phone's
/// play history and the server's play counts (at most every ten minutes
/// unless the listener pulls to refresh). Random albums are dealt once each
/// time the app starts and again on pull to refresh: the rail doesn't
/// reshuffle while someone is looking at it, even when re-tapping the Home
/// tab rebuilds Home, and a fully closed and reopened app shows a new set.
@MainActor
final class HomeShelves: ObservableObject {
    @Published private(set) var favoriteArtists: [FavoriteArtist] = []
    @Published private(set) var randomAlbums: [Album] = []
    /// True until the first deal for this login lands (or fails).
    @Published private(set) var dealingRandom = true

    private var userKey: String?
    /// When favorites last ranked with the server's counts in hand.
    private var favoritesCheckedAt: Date?
    private var rankingFavorites = false
    /// The login the albums on screen were dealt for in this run of the app.
    private var dealtForSession: UUID?

    private static let favoritesTTL: TimeInterval = 10 * 60

    /// What a rebuilt Home picks up from the one before it. Memory only, on
    /// purpose: a fully closed app deals new random albums when it opens again.
    private struct Kept {
        var userKey: String
        var dealtFor: UUID?
        var albums: [Album]
        var favoritesCheckedAt: Date?
    }

    private static var kept: Kept?

    func load(_ session: AppSession, force: Bool) async {
        switchUser(to: session.account.userKey)
        async let favorites: Void = loadFavorites(session, force: force)
        async let random: Void = dealRandom(session, force: force)
        _ = await (favorites, random)
    }

    /// Home came back into view: favorites may have moved; the albums stay as dealt.
    func refreshFavorites(_ session: AppSession) async {
        switchUser(to: session.account.userKey)
        await loadFavorites(session, force: false)
    }

    /// New meditation packs or books were found: drop them from what's on screen.
    func dropListen() {
        let listen = NonMusicCatalog.shared
        let albums = RandomAlbums.pick(randomAlbums, listen: listen)
        if albums != randomAlbums { randomAlbums = albums }
        let artists = favoriteArtists.filter { !listen.isListenArtistName($0.name) }
        if artists != favoriteArtists { favoriteArtists = artists }
        keep()
    }

    private func switchUser(to key: String) {
        guard userKey != key else { return }
        userKey = key
        let listen = NonMusicCatalog.shared
        favoriteArtists = Self.cachedFavorites(userKey: key)
            .filter { !listen.isListenArtistName($0.name) }
        if let kept = Self.kept, kept.userKey == key {
            // Home was rebuilt (the Home tab re-tapped): carry on where it was.
            randomAlbums = RandomAlbums.pick(kept.albums, listen: listen)
            dealtForSession = kept.dealtFor
            favoritesCheckedAt = kept.favoritesCheckedAt
            dealingRandom = kept.dealtFor == nil
        } else {
            randomAlbums = []
            dealtForSession = nil
            favoritesCheckedAt = nil
            dealingRandom = true
        }
    }

    private func keep() {
        guard let userKey else { return }
        Self.kept = Kept(userKey: userKey, dealtFor: dealtForSession, albums: randomAlbums,
                         favoritesCheckedAt: favoritesCheckedAt)
    }

    // MARK: Favorite artists

    private func loadFavorites(_ session: AppSession, force: Bool) async {
        if !force, let checked = favoritesCheckedAt,
           Date().timeIntervalSince(checked) < Self.favoritesTTL {
            return
        }
        guard !rankingFavorites else { return }
        rankingFavorites = true
        defer { rankingFavorites = false }
        let userKey = session.account.userKey
        let db = session.database
        let client = session.client
        async let frequentFetch = Self.mostPlayedAlbums(client)
        let local = await Task.detached(priority: .utility) {
            (try? db.playHistoryArtistAlbums(userKey: userKey)) ?? []
        }.value
        let answer = await frequentFetch
        let frequent = try? answer.get()
        let heard: String
        switch answer {
        case .success(let albums): heard = "\(albums.count) frequent albums"
        case .failure(let error): heard = "no server counts (\(error.localizedDescription))"
        }
        DromeDiagnostics.logNetwork(
            "home favorites: \(heard), \(local.count) history rows\(Task.isCancelled ? " (cancelled)" : "")\(force ? " (forced)" : "")")
        // Home went away mid-load (an artist page opened): it loads again on return.
        guard !Task.isCancelled, self.userKey == userKey else { return }
        // Without the server's counts, this phone's plays alone would push out
        // what someone plays everywhere else: keep what's showing and try
        // again next time. Only a first ranking settles for the phone's.
        if frequent == nil && !favoriteArtists.isEmpty { return }
        let server = (frequent ?? []).map {
            FavoriteArtists.Plays(
                artistId: $0.artistId, artist: $0.artist, albumId: $0.id, album: $0.name,
                genre: $0.genre, cover: $0.coverArt, count: $0.playCount ?? 0)
        }
        let ranked = FavoriteArtists.rank(local: local, server: server, listen: .shared)
        guard !ranked.isEmpty || frequent != nil else { return }
        let finished = await withPhotos(ranked, session: session)
        guard !Task.isCancelled, self.userKey == userKey else { return }
        if frequent != nil { favoritesCheckedAt = Date() }
        if finished != favoriteArtists { favoriteArtists = finished }
        Self.storeFavorites(finished, userKey: userKey)
        keep()
    }

    /// The listener's most played albums with their play counts, or why not.
    private static func mostPlayedAlbums(_ client: SubsonicClient) async -> Result<[Album], Error> {
        do {
            return .success(try await client.albumList(type: .frequent, size: 100, timeout: 12))
        } catch {
            return .failure(error)
        }
    }

    /// Each artist's name as the server spells it, and their photo if they
    /// have one. Artists already shown keep what was found; new ones are read
    /// from the phone's library index, else asked of the server.
    private func withPhotos(_ ranked: [FavoriteArtist], session: AppSession) async -> [FavoriteArtist] {
        var known: [String: FavoriteArtist] = [:]
        for artist in favoriteArtists where artist.photoChecked {
            known[artist.id] = artist
        }
        var out = ranked.map { artist -> FavoriteArtist in
            guard let old = known[artist.id] else { return artist }
            var artist = artist
            artist.name = old.name
            artist.photo = old.photo
            artist.photoChecked = true
            return artist
        }
        let wanted = out.filter { !$0.photoChecked }.map(\.id)
        guard !wanted.isEmpty else { return out }

        let library = session.library
        let serverKey = session.account.serverKey
        let client = session.client
        let found = await withTaskGroup(of: (String, String, String?)?.self) { group in
            for id in wanted {
                group.addTask {
                    if let indexed = try? library.artist(serverKey: serverKey, id: id) {
                        return (id, indexed.name, indexed.coverArt)
                    }
                    let fetched = await PlaybackResilience.withDeadline(seconds: 8) {
                        try? await client.artist(id: id)
                    } ?? nil
                    // Their page then opens with its albums already drawn.
                    if let fetched { LibraryDetailCache.seed(artist: fetched) }
                    return fetched.map { (id, $0.name, $0.coverArt) }
                }
            }
            var found: [String: (name: String, photo: String?)] = [:]
            for await answer in group {
                if let (id, name, photo) = answer { found[id] = (name, photo) }
            }
            return found
        }
        for index in out.indices {
            guard let answer = found[out[index].id] else { continue }
            if !answer.name.isEmpty { out[index].name = answer.name }
            out[index].photo = answer.photo?.isEmpty == false ? answer.photo : nil
            out[index].photoChecked = true
        }
        return out
    }

    private static func cacheKey(_ userKey: String) -> String {
        "home.favoriteArtists.v1.\(userKey)"
    }

    private static func cachedFavorites(userKey: String) -> [FavoriteArtist] {
        guard let data = UserDefaults.standard.data(forKey: cacheKey(userKey)) else { return [] }
        return (try? JSONDecoder().decode([FavoriteArtist].self, from: data)) ?? []
    }

    private static func storeFavorites(_ artists: [FavoriteArtist], userKey: String) {
        guard let data = try? JSONEncoder().encode(artists) else { return }
        UserDefaults.standard.set(data, forKey: cacheKey(userKey))
    }

    // MARK: Random albums

    private func dealRandom(_ session: AppSession, force: Bool) async {
        guard force || dealtForSession != session.id else { return }
        let userKey = session.account.userKey
        do {
            let fetched = try await session.client.albumList(
                type: .random, size: RandomAlbums.fetchSize, timeout: 12)
            guard !Task.isCancelled, self.userKey == userKey else { return }
            let dealt = RandomAlbums.deal(fetched, listen: .shared)
            DromeDiagnostics.logNetwork(
                "home random: dealt \(dealt.count) of \(fetched.count)\(force ? " (forced)" : "")")
            randomAlbums = dealt
            dealtForSession = session.id
            dealingRandom = false
            keep()
            let covers = dealt.prefix(6).compactMap {
                session.artworkURL(id: $0.coverArt ?? $0.id, size: 300)
            }
            ImageLoader.shared.prefetch(covers, limit: 6, priority: .utility)
        } catch {
            // Cancelled (Home went away): it deals again on return. Failed:
            // keep what's showing; the next pull to refresh deals again.
            DromeDiagnostics.logNetwork(
                "home random: \(Task.isCancelled ? "cancelled" : error.localizedDescription)")
            if !Task.isCancelled, self.userKey == userKey { dealingRandom = false }
        }
    }
}

// MARK: - Views

/// "Your favorite artists": a row of circles, most played first.
struct FavoriteArtistsRail: View {
    let title: String
    let artists: [FavoriteArtist]

    /// As wide as the covers on the other Home shelves.
    static let photoSide: CGFloat = 150

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HomeSectionHeader(title: title, showsChevron: false)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(artists) { artist in
                        NavigationLink {
                            ArtistDetailView(artistID: artist.id, placeholderName: artist.name)
                        } label: {
                            VStack(spacing: 8) {
                                FavoriteArtistPhoto(artist: artist, size: Self.photoSide)
                                Text(artist.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.center)
                                    .frame(width: Self.photoSide)
                            }
                            // The whole cell answers: a plain-style link only
                            // takes taps on what's drawn, so the gap under the
                            // circle, its corners and around a short name missed.
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .hoverEffectDisabled()
                        .accessibilityHint("Opens the artist")
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
            }
            .dromeIgnoreMiniPlayerScrollMargin()
        }
        .accessibilityIdentifier("drome.home.favorite-artists")
    }
}

/// An artist in a circle: their photo on the server, else a catalogue photo
/// of them, else the cover of the album they're played most from.
struct FavoriteArtistPhoto: View {
    let artist: FavoriteArtist
    let size: CGFloat

    @EnvironmentObject private var session: AppSession
    @State private var url: URL?
    @State private var picture: UIImage?

    private struct Lookup: Equatable {
        let id: String
        let photo: String?
        let checked: Bool
    }

    var body: some View {
        ZStack {
            Circle().fill(DromeTheme.elevated)
            if let picture {
                Image(uiImage: picture)
                    .resizable()
                    .scaledToFill()
            } else if let url {
                RemoteImage(url: url, placeholderSymbol: "person.fill")
            } else {
                Image(systemName: "person.fill")
                    .font(.system(size: size * 0.32))
                    .foregroundStyle(DromeTheme.muted.opacity(0.6))
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
        .task(id: Lookup(id: artist.id, photo: artist.photo, checked: artist.photoChecked)) {
            await resolve()
        }
    }

    /// Server pixels for a circle this wide. Home warms the same size.
    static func requestPixels(forSide side: CGFloat) -> Int {
        Int(side * 3)
    }

    private func resolve() async {
        let pixels = Self.requestPixels(forSide: size)
        if let portrait = session.artistImages.memoryURL(artistId: artist.id) {
            show(portrait)
            return
        }
        if let photo = artist.photo, let photoURL = session.artworkURL(id: photo, size: pixels) {
            show(photoURL)
            return
        }
        // Wait for the server's answer before reaching for a stand-in, so a
        // photo never replaces a cover a moment later.
        guard artist.photoChecked else { return }
        if let found = await ArtistPhotos.image(for: artist.name) {
            guard !Task.isCancelled else { return }
            url = nil
            picture = found
            return
        }
        guard !Task.isCancelled, let cover = artist.cover,
              let coverURL = session.artworkURL(id: cover, size: pixels) else { return }
        show(coverURL)
    }

    private func show(_ newURL: URL) {
        picture = nil
        url = newURL
    }
}
