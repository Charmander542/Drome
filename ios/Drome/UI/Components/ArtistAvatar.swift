import SwiftUI

/// Resolves and caches Spotify artist photos for list/detail UIs.
@MainActor
final class ArtistImageStore: ObservableObject {
    private let database: AppDatabase
    private let serverKey: String
    private var memory: [String: URL] = [:]
    private var inflight: [String: Task<URL?, Never>] = [:]
    /// Negative cache so we don’t re-hit the companion for the same miss.
    private var misses = Set<String>()

    init(database: AppDatabase, serverKey: String) {
        self.database = database
        self.serverKey = serverKey
    }

    /// Memory-only — never hits SQLite on the main/render path.
    func memoryURL(artistId: String) -> URL? {
        memory[artistId]
    }

    /// Warm SQLite → memory for visible ids (list scroll / related rail).
    func warmFromDisk(artistIds: [String]) {
        let key = serverKey
        let db = database
        let ids = artistIds.filter { memory[$0] == nil && !misses.contains($0) }
        guard !ids.isEmpty else { return }
        Task.detached(priority: .userInitiated) {
            let found: [(String, URL)] = ids.compactMap { id in
                guard let raw = try? db.artistImageURL(serverKey: key, artistId: id),
                      let url = URL(string: raw) else { return nil }
                return (id, url)
            }
            guard !found.isEmpty else { return }
            await MainActor.run {
                for (id, url) in found {
                    if self.memory[id] == nil {
                        self.memory[id] = url
                    }
                }
            }
        }
    }

    func resolve(artistId: String, name: String, wishlist: DromeWishlistClient?) async -> URL? {
        if let cached = memory[artistId] { return cached }
        if misses.contains(artistId) { return nil }

        let key = serverKey
        let db = database
        let diskURL = await Task.detached(priority: .userInitiated) { () -> URL? in
            guard let raw = try? db.artistImageURL(serverKey: key, artistId: artistId)
            else { return nil }
            return URL(string: raw)
        }.value
        if let diskURL {
            memory[artistId] = diskURL
            return diskURL
        }

        guard let wishlist, !name.isEmpty else { return nil }

        if let existing = inflight[artistId] {
            return await existing.value
        }
        let task = Task<URL?, Never> { [weak self] in
            guard let self else { return nil }
            do {
                let raw = try await wishlist.artistImageURL(name: name)
                guard let url = URL(string: raw) else {
                    self.misses.insert(artistId)
                    return nil
                }
                let key = self.serverKey
                let db = self.database
                Task.detached(priority: .utility) {
                    try? db.storeArtistImage(
                        serverKey: key, artistId: artistId, artistName: name, imageURL: raw)
                }
                // First write wins — never overwrite a URL already painted.
                if self.memory[artistId] == nil {
                    self.memory[artistId] = url
                }
                return self.memory[artistId]
            } catch {
                self.misses.insert(artistId)
                return nil
            }
        }
        inflight[artistId] = task
        let url = await task.value
        inflight[artistId] = nil
        return url
    }
}

struct ArtistAvatar: View {
    let artistId: String
    let name: String
    var size: CGFloat = 48
    var navidromeCoverArt: String?
    /// Prefer a stored Spotify portrait when nothing is painted yet.
    /// Once a URL is shown, it never swaps (avoids cover → face flicker).
    var allowsSpotifyLookup: Bool = false

    @EnvironmentObject private var session: AppSession
    @State private var displayURL: URL?
    @State private var locked = false

    private var coverURL: URL? {
        // Only use a real coverArt id — never invent one from artistId
        // (that often 404s / flashes before a Spotify portrait arrives).
        guard let navidromeCoverArt, !navidromeCoverArt.isEmpty else { return nil }
        return session.artworkURL(id: navidromeCoverArt, size: Int(max(size * 2, 96)))
    }

    var body: some View {
        RemoteImage(url: displayURL, placeholderSymbol: "person.crop.circle", holdImageWhileLoading: true)
            .frame(width: size, height: size)
            .clipShape(Circle())
            .task(id: artistId) {
                locked = false
                displayURL = nil
                await resolveDisplayURL()
            }
    }

    private func resolveDisplayURL() async {
        // 1) Cached portrait — paint and lock.
        if let cached = session.artistImages.memoryURL(artistId: artistId) {
            paint(cached)
            return
        }

        // 2) Navidrome cover — paint and lock. Warm Spotify for *next* visit only.
        if let cover = coverURL {
            paint(cover)
            if allowsSpotifyLookup {
                Task {
                    _ = await session.artistImages.resolve(
                        artistId: artistId, name: name, wishlist: session.wishlist)
                }
            }
            return
        }

        // 3) No cover at all — Spotify is the only option.
        guard allowsSpotifyLookup else { return }
        if let portrait = await session.artistImages.resolve(
            artistId: artistId, name: name, wishlist: session.wishlist)
        {
            paint(portrait)
        }
    }

    private func paint(_ url: URL) {
        guard !locked else { return }
        displayURL = url
        locked = true
        ImageLoader.shared.prefetch([url], limit: 1, priority: .userInitiated)
    }
}
