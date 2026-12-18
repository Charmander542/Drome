#if os(iOS) || os(macOS)
import SwiftUI

/// Tune Your Taste — tell Drome up front which genres and artists you want
/// more or less of. Built for shared libraries: a new listener can steer
/// shuffle, autoplay and mixes away from the rest of the household's music
/// on day one, without hiding anything. Tap once for more, twice for less,
/// a third time to clear.
struct TuneTasteView: View {
    /// Shown as a sheet from Home (adds a Done button) or pushed from Settings.
    var presentedAsSheet = false

    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss

    @State private var genres: [GenreCatalogEntry] = []
    @State private var artists: [TasteArtistCandidate] = []
    @State private var genrePicks: [String: Int] = [:]
    @State private var artistPicks: [String: Int] = [:]
    /// Names for picked artists that may not be in the candidate list.
    @State private var artistNames: [String: String] = [:]
    @State private var loaded = false
    @State private var dirty = false
    @State private var showAllGenres = false
    @State private var query = ""
    @State private var tapTick = 0

    private static let genrePreviewCount = 18
    private let columns = [GridItem(.adaptive(minimum: 96, maximum: 130), spacing: 14, alignment: .top)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DromeTheme.Space.xl) {
                intro
                if !loaded {
                    ProgressView()
                        .tint(DromeTheme.muted)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                } else {
                    if !genres.isEmpty, query.isEmpty { genreSection }
                    artistSection
                }
            }
            .padding(.horizontal, DromeTheme.Space.screen)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .background(Color.black)
        .dromeMiniPlayerClearance()
        .navigationTitle("Tune your taste")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Artists")
        .sensoryFeedback(.selection, trigger: tapTick)
        .toolbar {
            if presentedAsSheet {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        save()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            ToolbarItem(placement: .secondaryAction) {
                Button("Clear all", role: .destructive) {
                    genrePicks = [:]
                    artistPicks = [:]
                    dirty = true
                }
                .disabled(genrePicks.isEmpty && artistPicks.isEmpty)
            }
        }
        .task { await load() }
        .onDisappear { save() }
    }

    // MARK: Sections

    private var intro: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Tap what you'd like more of. Tap twice for less.")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
            Text("Shuffle, autoplay and your mixes lean this way. Nothing is hidden, and what you actually play and rate always counts for more.")
                .font(.footnote)
                .foregroundStyle(DromeTheme.muted)
        }
        .padding(.top, DromeTheme.Space.md)
    }

    private var genreSection: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            sectionHeader("Genres")
            ChipFlowLayout(spacing: 8) {
                ForEach(visibleGenres, id: \.displayName) { entry in
                    genreChip(entry.displayName)
                }
            }
            if genres.count > Self.genrePreviewCount {
                Button(showAllGenres ? "Fewer genres" : "All \(genres.count) genres") {
                    withAnimation(.snappy) { showAllGenres.toggle() }
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(DromeTheme.accent)
            }
        }
    }

    private var artistSection: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            sectionHeader("Artists")
            if orderedArtists.isEmpty {
                Text(artists.isEmpty
                     ? "Artists show up here once Boop has finished copying your library."
                     : "No artists match “\(query)”.")
                    .font(.footnote)
                    .foregroundStyle(DromeTheme.muted)
            } else {
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(orderedArtists) { artist in
                        artistTile(artist)
                    }
                }
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(DromeTheme.sectionFont)
            .foregroundStyle(.white)
    }

    // MARK: Pieces

    private func genreChip(_ name: String) -> some View {
        let pick = genrePicks[name] ?? 0
        return Button {
            genrePicks[name] = Self.cycled(pick)
            dirty = true
            tapTick &+= 1
        } label: {
            HStack(spacing: 5) {
                if pick != 0 {
                    Image(systemName: pick > 0 ? "plus" : "minus")
                        .font(.caption.weight(.heavy))
                }
                Text(name)
                    .font(.subheadline.weight(.semibold))
                    .strikethrough(pick < 0, color: DromeTheme.muted)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .foregroundStyle(pick > 0 ? Color.black : (pick < 0 ? DromeTheme.muted : .white))
            .background(
                Capsule().fill(pick > 0 ? DromeTheme.accent : DromeTheme.elevated2))
            .overlay(
                Capsule().strokeBorder(pick < 0 ? DromeTheme.divider : .clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityValue(Self.stateLabel(pick) ?? "No preference")
        .accessibilityHint("Tap to change")
    }

    private func artistTile(_ artist: TasteArtistCandidate) -> some View {
        let pick = artistPicks[artist.id] ?? 0
        return Button {
            artistPicks[artist.id] = Self.cycled(pick)
            artistNames[artist.id] = artist.name
            dirty = true
            tapTick &+= 1
        } label: {
            VStack(spacing: 6) {
                ZStack(alignment: .bottomTrailing) {
                    ArtistAvatar(
                        artistId: artist.id, name: artist.name, size: 84,
                        navidromeCoverArt: artist.coverArt)
                        .saturation(pick < 0 ? 0 : 1)
                        .opacity(pick < 0 ? 0.45 : 1)
                        .overlay(
                            Circle().strokeBorder(
                                pick > 0 ? DromeTheme.accent : .clear, lineWidth: 3))
                    if pick != 0 {
                        Image(systemName: pick > 0 ? "plus" : "minus")
                            .font(.caption.weight(.heavy))
                            .foregroundStyle(pick > 0 ? Color.black : .white)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(pick > 0 ? DromeTheme.accent : DromeTheme.elevated2))
                            .overlay(Circle().strokeBorder(Color.black, lineWidth: 2))
                            .offset(x: 2, y: 2)
                    }
                }
                Text(artist.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(pick < 0 ? DromeTheme.muted : .white)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text(Self.stateLabel(pick) ?? artist.genre ?? " ")
                    .font(.caption2.weight(pick != 0 ? .bold : .regular))
                    .foregroundStyle(pick > 0 ? DromeTheme.accent : DromeTheme.muted)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(artist.name)
        .accessibilityValue(Self.stateLabel(pick) ?? "No preference")
        .accessibilityHint("Tap to change")
    }

    // MARK: Ordering

    private var visibleGenres: [GenreCatalogEntry] {
        guard !showAllGenres, genres.count > Self.genrePreviewCount else { return genres }
        // Keep any genre already picked visible even when it's past the cut.
        let head = Array(genres.prefix(Self.genrePreviewCount))
        let picked = genres.dropFirst(Self.genrePreviewCount).filter { (genrePicks[$0.displayName] ?? 0) != 0 }
        return head + picked
    }

    /// Artists in genres picked "more" float up; "less" genres sink. Search
    /// filters by name.
    private var orderedArtists: [TasteArtistCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return artists.filter { $0.name.localizedCaseInsensitiveContains(trimmed) }
        }
        guard genrePicks.values.contains(where: { $0 != 0 }) else { return artists }
        func lean(_ artist: TasteArtistCandidate) -> Int {
            guard let genre = artist.genre else { return 0 }
            return genrePicks[genre] ?? 0
        }
        // Stable: keep library order inside each band.
        return artists.filter { lean($0) > 0 }
            + artists.filter { lean($0) == 0 }
            + artists.filter { lean($0) < 0 }
    }

    // MARK: Load / save

    private func load() async {
        guard !loaded else { return }
        let key = session.account.serverKey
        let library = session.library
        let saved = await session.ratings.tuning()
        let candidates = await Task.detached(priority: .userInitiated) {
            (try? library.tasteArtistCandidates(serverKey: key)) ?? []
        }.value
        let catalog = GenreCatalog.shared.snapshot(for: key)?.entries ?? []

        var gPicks: [String: Int] = [:]
        var aPicks: [String: Int] = [:]
        var names: [String: String] = [:]
        for row in saved {
            switch row.kind {
            case .genre: gPicks[row.key] = row.value
            case .artist:
                aPicks[row.key] = row.value
                if let name = row.name { names[row.key] = name }
            }
        }
        genres = catalog.sorted {
            $0.songCount != $1.songCount ? $0.songCount > $1.songCount : $0.displayName < $1.displayName
        }
        // Picked artists the list no longer surfaces stay visible at the top.
        let known = Set(candidates.map(\.id))
        let missing = aPicks.keys.filter { !known.contains($0) }.compactMap { id -> TasteArtistCandidate? in
            guard let name = names[id] else { return nil }
            return TasteArtistCandidate(id: id, name: name, genre: nil, songCount: 0, coverArt: nil)
        }
        artists = missing + candidates
        genrePicks = gPicks
        artistPicks = aPicks
        artistNames = names
        loaded = true
    }

    private func save() {
        guard dirty else { return }
        dirty = false
        let now = Date().timeIntervalSince1970
        var rows: [TasteTuningRow] = []
        for (name, value) in genrePicks where value != 0 {
            rows.append(TasteTuningRow(kind: .genre, key: name, name: name, value: value, updatedAt: now))
        }
        for (id, value) in artistPicks where value != 0 {
            rows.append(TasteTuningRow(
                kind: .artist, key: id, name: artistNames[id], value: value, updatedAt: now))
        }
        UserDefaults.standard.set(
            true, forKey: TastePreferences.tunePromptDismissedKey(userKey: session.account.userKey))
        let session = session
        Task {
            await session.ratings.saveTuning(rows)
            await MadeForYouStore.rebuildForSettings(session: session)
        }
    }

    // MARK: Helpers

    /// none → more → less → none
    private static func cycled(_ value: Int) -> Int {
        switch value {
        case 0: return 1
        case 1: return -1
        default: return 0
        }
    }

    private static func stateLabel(_ value: Int) -> String? {
        switch value {
        case 1: return "More"
        case -1: return "Less"
        default: return nil
        }
    }
}
#endif
