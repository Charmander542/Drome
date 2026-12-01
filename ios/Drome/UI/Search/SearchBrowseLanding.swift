import SwiftUI

/// In-memory browse grid so push/pop / cancelled `.task` reloads never blank tiles.
@MainActor
enum SearchBrowseCache {
    struct Snapshot {
        var ranked: [NormalizedGenre]
        var visibleCount: Int
        var genreArt: [String: URL]
        var genreColors: [String: Color]
        var usedCoverIds: Set<String>
    }

    private static var byServer: [String: Snapshot] = [:]

    static func cached(serverKey: String) -> Snapshot? {
        byServer[serverKey]
    }

    static func store(_ snapshot: Snapshot, serverKey: String) {
        byServer[serverKey] = snapshot
    }

    static func invalidate(serverKey: String) {
        byServer.removeValue(forKey: serverKey)
    }
}

/// Search home: color-washed genre grid. The `.searchable` field lives on `SearchView`.
struct SearchBrowseLanding: View {
    @EnvironmentObject private var session: AppSession

    /// Full ranked list — every tile is shown; artwork pages in as you scroll.
    @State private var ranked: [NormalizedGenre] = []
    /// How many leading genres have had artwork requested (tiles still show without it).
    @State private var artFetchedCount = 0
    @State private var genreArt: [String: URL] = [:]
    @State private var genreColors: [String: Color] = [:]
    @State private var usedCoverIds = Set<String>()
    @State private var isLoadingGenres = true
    @State private var isLoadingMoreArt = false
    @State private var selectedGenre: NormalizedGenre?
    @State private var artworkFillTask: Task<Void, Never>?

    private let artworkPageSize = 8
    /// First paint only warms covers for ~one screen; the rest page in gently after.
    private let artworkWarmupLimit = 8

    private var serverKey: String { session.account.serverKey }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
                Text("Browse Genres")
                    .font(DromeTheme.headlineFont)
                    .foregroundStyle(.white)

                if isLoadingGenres && ranked.isEmpty {
                    ProgressView()
                        .tint(DromeTheme.muted)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, DromeTheme.Space.xl)
                } else if ranked.isEmpty {
                    Text("Genres from your library will show up here.")
                        .font(.subheadline)
                        .foregroundStyle(DromeTheme.muted)
                } else {
                    // Eager grid (not Lazy) so tiles stay in the render tree while
                    // Search covers this landing — Cancel never flashes empty black.
                    let genres = ranked
                    let rows = stride(from: 0, to: genres.count, by: 2).map { start in
                        Array(genres[start..<min(start + 2, genres.count)])
                    }
                    VStack(spacing: DromeTheme.Space.rail) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                            HStack(spacing: DromeTheme.Space.md) {
                                ForEach(row) { genre in
                                    Button {
                                        selectedGenre = genre
                                    } label: {
                                        SearchGenreTile(
                                            title: genre.displayName,
                                            artworkURL: genreArt[genre.id],
                                            color: genreColors[genre.id]
                                                ?? SearchBrowsePalette.washes[0]
                                        )
                                    }
                                    // Browse ScrollView + `.plain` dropped taps on cold tiles.
                                    .buttonStyle(.borderless)
                                    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    .accessibilityLabel(genre.displayName)
                                    .frame(maxWidth: .infinity)
                                }
                                if row.count == 1 {
                                    Color.clear
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 104)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, DromeTheme.Space.screen)
            .padding(.top, DromeTheme.Space.xs)
            .padding(.bottom, DromeTheme.Space.xl + 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(DromeTheme.background.ignoresSafeArea())
        // Don’t auto-dismiss — parent SearchView owns keyboard focus.
        .scrollDismissesKeyboard(.never)
        .navigationDestination(item: $selectedGenre) { genre in
            GenreDetailView(
                genre: genre,
                wash: genreColors[genre.id] ?? SearchBrowsePalette.wash(for: genre.id),
                artworkURL: genreArt[genre.id]
            )
        }
        .task(id: serverKey) {
            seedFromCacheIfNeeded()
            await loadInitial(forceNetwork: false)
        }
        .onDisappear {
            artworkFillTask?.cancel()
            artworkFillTask = nil
            // Persist before a remount so back-navigation never flashes empty.
            persistCache()
        }
    }

    private func seedFromCacheIfNeeded() {
        guard ranked.isEmpty else { return }
        if let cached = SearchBrowseCache.cached(serverKey: serverKey),
           !cached.ranked.isEmpty {
            apply(cached)
            isLoadingGenres = false
            return
        }
        // Library genre browser may already have the list — paint titles/washes
        // immediately while Search-specific ranking/art catch up.
        if let groups = GenreBrowserCache.cached(serverKey: serverKey), !groups.isEmpty {
            let picks = selectBrowseGenres(groups)
            ranked = picks
            genreColors = SearchBrowsePalette.uniqueWashes(for: picks.map(\.id))
            artFetchedCount = 0
            usedCoverIds = []
            genreArt = [:]
            isLoadingGenres = false
        }
    }

    private func apply(_ snapshot: SearchBrowseCache.Snapshot) {
        ranked = snapshot.ranked
        // Older caches stored a partial visibleCount — always show every ranked tile.
        artFetchedCount = min(max(snapshot.visibleCount, 0), snapshot.ranked.count)
        genreArt = snapshot.genreArt
        genreColors = snapshot.genreColors
        usedCoverIds = snapshot.usedCoverIds
    }

    private func persistCache() {
        guard !ranked.isEmpty else { return }
        SearchBrowseCache.store(
            .init(
                ranked: ranked,
                // Reuse visibleCount slot for art progress so cache shape stays stable.
                visibleCount: max(artFetchedCount, 0),
                genreArt: genreArt,
                genreColors: genreColors,
                usedCoverIds: usedCoverIds
            ),
            serverKey: serverKey
        )
    }

    private func loadInitial(forceNetwork: Bool) async {
        let hadContent = !ranked.isEmpty
        if !hadContent {
            seedFromCacheIfNeeded()
        }
        let showingCached = !ranked.isEmpty
        // Never clear a populated grid for a background refresh.
        if !showingCached { isLoadingGenres = true }
        defer { isLoadingGenres = false }

        if !forceNetwork, showingCached {
            // Warm only the first screen of covers — don't hammer albumList for every genre.
            if artFetchedCount < min(ranked.count, artworkWarmupLimit) {
                await loadNextArtworkPageIfNeeded(beyondWarmup: false)
            }
            scheduleArtworkFillIn()
            return
        }

        do {
            let raw = try await session.client.genres()
            let grouped = GenreNormalizer.shared.groupedGenres(raw)
            GenreBrowserCache.store(grouped, serverKey: serverKey)
            let picks = selectBrowseGenres(grouped)
            // Empty network must not wipe tiles that were already on screen.
            guard !picks.isEmpty || !hadContent else { return }

            ranked = picks
            genreColors = SearchBrowsePalette.uniqueWashes(for: picks.map(\.id))
            if hadContent, artFetchedCount > 0 {
                artFetchedCount = min(artFetchedCount, picks.count)
            } else {
                artFetchedCount = 0
                usedCoverIds = []
                genreArt = [:]
            }
            await loadNextArtworkPageIfNeeded(beyondWarmup: false)
            persistCache()
            scheduleArtworkFillIn()
        } catch is CancellationError {
            // Pushing a genre cancels `.task` — keep whatever we already painted.
            return
        } catch {
            if !showingCached {
                ranked = []
                artFetchedCount = 0
                genreArt = [:]
                genreColors = [:]
            }
        }
    }

    /// After the first screen of covers is warm, gently page the rest so Search
    /// doesn't stall on dozens of parallel `albumList` probes at once.
    private func scheduleArtworkFillIn() {
        artworkFillTask?.cancel()
        guard artFetchedCount < ranked.count else { return }
        artworkFillTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            while !Task.isCancelled, artFetchedCount < ranked.count {
                await loadNextArtworkPageIfNeeded(beyondWarmup: true)
                try? await Task.sleep(nanoseconds: 220_000_000)
            }
        }
    }

    private func loadNextArtworkPageIfNeeded(beyondWarmup: Bool) async {
        guard !isLoadingMoreArt else { return }
        guard artFetchedCount < ranked.count else { return }
        if !beyondWarmup, artFetchedCount >= artworkWarmupLimit { return }
        isLoadingMoreArt = true

        let start = artFetchedCount
        let softCap = beyondWarmup ? ranked.count : artworkWarmupLimit
        let end = min(ranked.count, softCap, start + artworkPageSize)
        guard end > start else {
            isLoadingMoreArt = false
            return
        }
        let page = Array(ranked[start..<end])
        artFetchedCount = end
        await loadGenreArtwork(for: page)
        persistCache()
        isLoadingMoreArt = false
    }

    /// Prefer genres you actually listen to, then strong library buckets —
    /// not alphabetical “first X”.
    private func selectBrowseGenres(_ grouped: [NormalizedGenre]) -> [NormalizedGenre] {
        guard !grouped.isEmpty else { return [] }
        let boost = preferenceBoost()
        return grouped
            .map { genre -> (NormalizedGenre, Double) in
                let library = log1p(Double(max(0, genre.songCount) + max(0, genre.albumCount) * 4))
                let pref = boost[genre.displayName] ?? 0
                return (genre, library * 0.55 + pref * 2.4)
            }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
    }

    /// Recency-weighted genre hits from recent plays + player history.
    private func preferenceBoost() -> [String: Double] {
        var boost: [String: Double] = [:]
        let recent = (try? session.database.recentPlays(
            userKey: session.account.userKey, limit: 48
        )) ?? []
        for (index, song) in recent.enumerated() {
            guard let raw = song.genre, !raw.isEmpty,
                  let name = GenreNormalizer.shared.normalize(raw) else { continue }
            boost[name, default: 0] += 1.0 / Double(index + 2)
        }
        for (index, item) in session.player.history.prefix(24).enumerated() {
            guard let raw = item.song.genre, !raw.isEmpty,
                  let name = GenreNormalizer.shared.normalize(raw) else { continue }
            boost[name, default: 0] += 0.55 / Double(index + 2)
        }
        if let raw = session.player.current?.song.genre, !raw.isEmpty,
           let name = GenreNormalizer.shared.normalize(raw) {
            boost[name, default: 0] += 1.2
        }
        return boost
    }

    private func loadGenreArtwork(for genres: [NormalizedGenre]) async {
        let client = session.client
        var candidates: [String: [String]] = [:]
        do {
            try await withThrowingTaskGroup(of: (String, [String]).self) { group in
                for genre in genres {
                    group.addTask {
                        let tag = genre.rawTags.first ?? genre.displayName
                        // One cover is enough for the tile — keep the probe tiny.
                        let albums = (try? await client.albumList(
                            type: .byGenre,
                            size: 6,
                            genre: tag
                        )) ?? []
                        var ids: [String] = []
                        var seen = Set<String>()
                        for album in albums {
                            let coverId = album.coverArt ?? album.id
                            guard !coverId.isEmpty, seen.insert(coverId).inserted else { continue }
                            ids.append(coverId)
                        }
                        return (genre.id, ids)
                    }
                }
                for try await (id, ids) in group {
                    candidates[id] = ids
                }
            }
        } catch is CancellationError {
            // Partial art is fine — titles still show.
            return
        } catch {
            return
        }

        var used = usedCoverIds
        var urls = genreArt
        for genre in genres {
            guard urls[genre.id] == nil else { continue }
            let pick = candidates[genre.id]?.first { !used.contains($0) }
            guard let coverId = pick else { continue }
            used.insert(coverId)
            if let url = session.artworkURL(id: coverId, size: 600) {
                urls[genre.id] = url
            }
        }
        usedCoverIds = used
        genreArt = urls
        ImageLoader.shared.prefetch(Array(urls.values), limit: artworkPageSize, priority: .userInitiated)
    }
}

/// Genre card — Aura / Spotify browse energy: bold title locked to the top-left,
/// tinted album art washed into a saturated field (never a bare flat chip).
/// Shared with `GenreDetailView` so the open page matches the tile.
struct SearchGenreTile: View {
    let title: String
    let artworkURL: URL?
    let color: Color
    var height: CGFloat = 112
    var cornerRadius: CGFloat = 12
    var titleSize: CGFloat = 20

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Saturated field so the title always reads, even before art arrives.
            LinearGradient(
                colors: [color, color.opacity(0.72)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing)

            if let artworkURL {
                GeometryReader { geo in
                    RemoteImage(url: artworkURL, holdImageWhileLoading: true)
                        .scaledToFill()
                        .frame(width: geo.size.width * 0.72, height: geo.size.height * 0.92)
                        .rotationEffect(.degrees(18))
                        .offset(x: geo.size.width * 0.42, y: geo.size.height * 0.18)
                        .opacity(0.55)
                        .allowsHitTesting(false)
                }
                .allowsHitTesting(false)
            }

            // Keep the title legible over the rotated cover.
            LinearGradient(
                colors: [
                    Color.black.opacity(0.55),
                    Color.black.opacity(0.12),
                    .clear,
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing)
                .allowsHitTesting(false)

            Text(title)
                .font(.system(size: titleSize, weight: .heavy))
                .foregroundStyle(.white)
                .multilineTextAlignment(.leading)
                .lineLimit(2)
                .minimumScaleFactor(0.75)
                .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                .padding(height > 160 ? 18 : 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

enum SearchBrowsePalette {
    /// Distinct washes — enough for every curated top-level genre.
    static let washes: [Color] = [
        Color(red: 0.78, green: 0.28, blue: 0.34),
        Color(red: 0.22, green: 0.48, blue: 0.92),
        Color(red: 0.92, green: 0.52, blue: 0.14),
        Color(red: 0.16, green: 0.64, blue: 0.48),
        Color(red: 0.62, green: 0.28, blue: 0.82),
        Color(red: 0.12, green: 0.62, blue: 0.74),
        Color(red: 0.86, green: 0.28, blue: 0.52),
        Color(red: 0.42, green: 0.72, blue: 0.28),
        Color(red: 0.92, green: 0.72, blue: 0.18),
        Color(red: 0.36, green: 0.32, blue: 0.78),
        Color(red: 0.78, green: 0.42, blue: 0.28),
        Color(red: 0.22, green: 0.56, blue: 0.62),
        Color(red: 0.70, green: 0.24, blue: 0.40),
        Color(red: 0.30, green: 0.38, blue: 0.58),
        Color(red: 0.55, green: 0.58, blue: 0.22),
        Color(red: 0.48, green: 0.22, blue: 0.48),
        Color(red: 0.18, green: 0.40, blue: 0.36),
        Color(red: 0.84, green: 0.36, blue: 0.22),
        Color(red: 0.28, green: 0.28, blue: 0.68),
        Color(red: 0.58, green: 0.18, blue: 0.28),
        Color(red: 0.20, green: 0.52, blue: 0.28),
        Color(red: 0.72, green: 0.48, blue: 0.16),
        Color(red: 0.40, green: 0.20, blue: 0.56),
        Color(red: 0.16, green: 0.44, blue: 0.56),
    ]

    /// One unique color per id in order — no hash collisions.
    static func uniqueWashes(for ids: [String]) -> [String: Color] {
        var map: [String: Color] = [:]
        for (index, id) in ids.enumerated() {
            map[id] = washes[index % washes.count]
        }
        return map
    }

    static func wash(for key: String) -> Color {
        gradient(for: key)[0]
    }

    static func gradient(for key: String) -> [Color] {
        var hash = 0
        for scalar in key.unicodeScalars {
            hash = (hash &* 31) &+ Int(scalar.value)
        }
        let color = washes[abs(hash) % washes.count]
        return [color, color.opacity(0.65)]
    }
}
