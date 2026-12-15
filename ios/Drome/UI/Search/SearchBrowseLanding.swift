import SwiftUI

/// Search home: color-washed genre grid. The `.searchable` field lives on `SearchView`.
///
/// Reads `GenreCatalog`, which is built on the phone from the mirrored
/// library and saved to disk — tiles paint on the first frame, with no
/// server round-trip, and never blank once shown.
struct SearchBrowseLanding: View {
    @EnvironmentObject private var session: AppSession
    @ObservedObject private var catalog = GenreCatalog.shared

    @State private var ranked: [NormalizedGenre] = []
    @State private var genreArt: [String: URL] = [:]
    @State private var genreColors: [String: Color] = [:]
    @State private var selectedGenre: NormalizedGenre?
    @State private var waitedTooLong = false

    private var serverKey: String { session.account.serverKey }
    /// Rows of tiles on screen before scrolling (a tall phone shows ~6).
    private static let firstScreenRows = 6

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
                Text("Browse Genres")
                    .font(DromeTheme.headlineFont)
                    .foregroundStyle(.white)

                if ranked.isEmpty {
                    if waitedTooLong {
                        Text("Genres from your library will show up here.")
                            .font(.subheadline)
                            .foregroundStyle(DromeTheme.muted)
                    } else {
                        ProgressView()
                            .tint(DromeTheme.muted)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, DromeTheme.Space.xl)
                    }
                } else {
                    // Eager grid (not Lazy) so tiles stay in the render tree while
                    // Search covers this landing — Cancel never flashes empty black.
                    let genres = ranked
                    let rows = stride(from: 0, to: genres.count, by: 2).map { start in
                        Array(genres[start..<min(start + 2, genres.count)])
                    }
                    VStack(spacing: DromeTheme.Space.rail) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                            HStack(spacing: DromeTheme.Space.md) {
                                ForEach(row) { genre in
                                    Button {
                                        selectedGenre = genre
                                    } label: {
                                        SearchGenreTile(
                                            title: genre.displayName,
                                            artworkURL: genreArt[genre.id],
                                            color: genreColors[genre.id]
                                                ?? SearchBrowsePalette.washes[0],
                                            // Every tile mounts at once (eager grid):
                                            // the first screenful loads first, the
                                            // rest right behind it — and any tile
                                            // scrolled to moves up on its own.
                                            artPriority: rowIndex < Self.firstScreenRows
                                                ? .userInitiated : .utility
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
        .onAppear { applyCatalog() }
        .onChange(of: catalog.snapshot?.builtAt) { _, _ in applyCatalog() }
        .task(id: serverKey) {
            applyCatalog()
            guard ranked.isEmpty else { return }
            // Nothing saved yet (first launch) — build now instead of waiting.
            catalog.rebuild(session: session)
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            waitedTooLong = ranked.isEmpty
        }
    }

    /// Paint from the saved catalog. Never clears tiles that are already up.
    private func applyCatalog() {
        guard let snapshot = catalog.snapshot(for: serverKey), !snapshot.entries.isEmpty else { return }
        let ordered = catalog.ranked(snapshot, session: session)
        let genres = ordered.map(\.genre)
        let art = catalog.tileArt(ordered, session: session)
        if genres != ranked {
            ranked = genres
            genreColors = SearchBrowsePalette.uniqueWashes(for: genres.map(\.id))
        }
        if art != genreArt { genreArt = art }
        waitedTooLong = false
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
    /// Lower for tiles below the first screen of an eager grid. Once the tile
    /// scrolls into view its art loads at on-screen priority regardless.
    var artPriority: TaskPriority = .userInitiated
    @State private var inView = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Saturated field so the title always reads, even before art arrives.
            LinearGradient(
                colors: [color, color.opacity(0.72)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing)

            if let artworkURL {
                GeometryReader { geo in
                    RemoteImage(
                        url: artworkURL, holdImageWhileLoading: true,
                        priority: inView ? .userInitiated : artPriority)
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
        .onScrollVisibilityChange(threshold: 0.2) { visible in
            if inView != visible { inView = visible }
        }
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
