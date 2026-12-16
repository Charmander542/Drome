import SwiftUI

/// Playlist-style detail for an on-device Made for you mix —
/// browse tracks, then Play / Shuffle.
struct DailyMixDetailView: View {
    var mix: DailyMix?
    var title: String?
    /// When set, the page offers "Save as Playlist" under this name
    /// (replacing a playlist that already has it). Used by mixtapes.
    var savesAs: String? = nil

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var player: PlayerEngine

    @State private var resolved: DailyMix?
    @State private var isLoading = false
    @State private var error: String?
    @State private var visibleSongCount = ProgressiveSongReveal.initial
    @State private var wishlistAdded: Set<String> = []
    @State private var wishlistFailed: Set<String> = []
    @State private var wishlistBusy: Set<String> = []
    /// Preview rows that resolved to a real library track after wishlist add —
    /// trailing chrome shows Play instead of a check.
    @State private var wishlistPlayable: [String: Song] = [:]
    @State private var isSavingPlaylist = false
    @State private var savedPlaylist = false
    @State private var saveError: String?

    private var display: DailyMix? { resolved ?? mix }
    private var isNonstop: Bool { display?.id == "mfy.nonstop" }
    private var isNewPicks: Bool {
        display?.id == "mfy.newpicks" || display?.id == "mfy.discovery"
    }

    var body: some View {
        Group {
            if let display {
                content(display)
            } else if isLoading {
                LoadingStateView(message: "Loading mix…")
            } else if let error {
                ErrorStateView(message: error) { Task { await loadIfNeeded() } }
            } else {
                LoadingStateView()
            }
        }
        .navigationTitle(display?.title ?? title ?? "Daily Mix")
        .navigationBarTitleDisplayMode(.inline)
        .dromeDetailNavigationBackdrop()
        .toolbarColorScheme(.dark, for: .navigationBar)
        .task { await loadIfNeeded() }
        .task(id: display?.id) {
            guard isNewPicks, let songs = display?.songs else { return }
            await resolveNewPicksLibraryMatches(songs)
        }
    }

    private func content(_ mix: DailyMix) -> some View {
        let allSongs = mix.songs
        let visible = Array(allSongs.prefix(visibleSongCount))

        return List {
            Section {
                header(mix)
                    .listRowBackground(Color.clear)
                    .listRowInsets(DromeTheme.DetailInsets.header)
                    .dromeHideListSeparators()

                LibraryPlayShuffleRow(
                    canPlay: !allSongs.isEmpty,
                    playTitle: isNonstop ? "Start" : "Play",
                    playSystemImage: isNonstop ? "infinity" : "play.fill",
                    showsShuffle: !isNonstop,
                    usesCapsule: true,
                    onPlay: { play(mix, shuffled: false) },
                    onShuffle: { play(mix, shuffled: true) }
                )
                .listRowBackground(Color.clear)
                .listRowInsets(DromeTheme.DetailInsets.actions)
                .dromeHideListSeparators()

                if !mix.subtitle.isEmpty {
                    Text(mix.subtitle)
                        .font(.caption)
                        .foregroundStyle(DromeTheme.muted)
                        .listRowBackground(Color.clear)
                        .dromeHideListSeparators()
                }

                if MixMoment.shelf(of: mix.id) == .weather {
                    WeatherAttributionView()
                        .listRowBackground(Color.clear)
                        .dromeHideListSeparators()
                }

                if let savesAs, !allSongs.isEmpty {
                    saveRow(mix, name: savesAs)
                        .listRowBackground(Color.clear)
                        .dromeHideListSeparators()
                }
            }
            .listSectionSeparator(.hidden)

            Section {
                if allSongs.isEmpty {
                    Text("No songs in this mix yet.")
                        .foregroundStyle(DromeTheme.muted)
                        .listRowBackground(Color.clear)
                        .dromeHideListSeparators()
                }

                ForEach(Array(visible.enumerated()), id: \.element.id) { index, song in
                    SongRow(
                        song: song,
                        showAlbum: true,
                        trailing: isNewPicks ? AnyView(wishlistTrailing(for: song)) : nil
                    ) {
                        play(mix, shuffled: false, startAt: index)
                    }
                    // Force refresh when wishlist chrome flips (SongRow equatable
                    // only compares trailing nil vs non-nil).
                    .id("\(song.id)-\(wishlistAdded.contains(song.id))-\(wishlistFailed.contains(song.id))-\(wishlistBusy.contains(song.id))-\(wishlistPlayable[song.id]?.id ?? "")")
                    .listRowBackground(Color.clear)
                    .listRowInsets(DromeTheme.DetailInsets.songRow)
                    .dromeHideListSeparators()
                }

                if visibleSongCount < allSongs.count {
                    HStack {
                        Spacer()
                        ProgressView()
                            .padding(.vertical, 8)
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                    .dromeHideListSeparators()
                    .onAppear {
                        ProgressiveSongReveal.expand(
                            visibleCount: &visibleSongCount, total: allSongs.count)
                    }
                }
            }
            .listSectionSeparator(.hidden)
        }
        .listStyle(.plain)
        .listSectionSpacing(0)
        .scrollContentBackground(.hidden)
        .scrollIndicators(.hidden)
        .background(mixCanvas(for: mix))
        .accessibilityIdentifier("drome.dailymix.screen")
    }

    private func mixCanvas(for mix: DailyMix) -> some View {
        let spec = MixCoverSpec(mix, artworkURL: { session.artworkURL(id: $0, size: 300) })
        let coverId = mix.coverArtIds.first
            ?? mix.songs.first.flatMap({ $0.coverArt ?? $0.albumId })
        return MixCanvas(
            spec: spec,
            coverKey: coverId,
            coverURL: coverId.flatMap { session.artworkURL(id: $0, size: 300) })
    }

    private func header(_ mix: DailyMix) -> some View {
        VStack(spacing: DromeTheme.Space.rail) {
            DailyMixCard(mix: mix, coverSize: 180)
                .allowsHitTesting(false)

            Text("\(mix.songs.count) songs")
                .font(.subheadline)
                .foregroundStyle(DromeTheme.muted)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
    }

    private func saveRow(_ mix: DailyMix, name: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                Task { await saveAsPlaylist(mix, name: name) }
            } label: {
                HStack(spacing: 8) {
                    if isSavingPlaylist {
                        ProgressView()
                    } else {
                        Image(systemName: savedPlaylist ? "checkmark" : "text.badge.plus")
                    }
                    Text(savedPlaylist ? "Saved to Playlists" : "Save as Playlist")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(savedPlaylist ? DromeTheme.muted : DromeTheme.accent)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(isSavingPlaylist || savedPlaylist)
            .accessibilityIdentifier("drome.dailymix.save")
            .accessibilityHint(savedPlaylist ? "" : "Saves as “\(name)”")

            if let saveError {
                Text(saveError)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if savedPlaylist {
                Text("“\(name)”")
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
            }
        }
    }

    private func saveAsPlaylist(_ mix: DailyMix, name: String) async {
        guard !isSavingPlaylist else { return }
        isSavingPlaylist = true
        saveError = nil
        defer { isSavingPlaylist = false }
        let ids = mix.songs.filter { !$0.isPreview }.map(\.id)
        guard !ids.isEmpty else { return }
        do {
            // Same day's tape saved again updates that playlist instead of duplicating it.
            if let match = try await session.client.playlists().first(where: { $0.name == name }) {
                try await session.client.replacePlaylist(id: match.id, name: name, songIds: ids)
            } else {
                _ = try await session.client.createPlaylist(name: name, songIds: ids)
            }
            savedPlaylist = true
        } catch {
            saveError = error.localizedDescription
        }
    }

    @ViewBuilder
    private func wishlistTrailing(for song: Song) -> some View {
        let playable = wishlistPlayable[song.id]
        let added = wishlistAdded.contains(song.id) || playable != nil
        Button {
            if let playable {
                playLibraryMatch(playable)
            } else if wishlistFailed.contains(song.id) || !added {
                Task { await addPreviewToWishlist(song) }
            }
        } label: {
            Group {
                if wishlistBusy.contains(song.id) {
                    ProgressView()
                } else if let _ = playable {
                    Image(systemName: "play.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(DromeTheme.accent, in: Circle())
                } else if added {
                    // Queued on the wishlist companion — not in the library yet.
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(DromeTheme.accent, in: Circle())
                } else if wishlistFailed.contains(song.id) {
                    Image(systemName: "arrow.clockwise")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(DromeTheme.accent.opacity(0.85), in: Circle())
                } else {
                    Image(systemName: "plus")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(DromeTheme.accent, in: Circle())
                }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(
            (added && playable == nil)
                || wishlistBusy.contains(song.id)
                || (!added && (song.wishlistSpotifyURL == nil || session.wishlist == nil)))
        .accessibilityLabel(
            playable != nil ? "Play"
                : (added ? "Added to Wishlist"
                    : (wishlistFailed.contains(song.id) ? "Retry add" : "Add to Wishlist")))
    }

    private func playLibraryMatch(_ song: Song) {
        player.play(
            [song], startAt: 0,
            context: PlaybackContext(label: song.title, kind: .search))
        NowPlayingPresenter.open()
    }

    private func addPreviewToWishlist(_ song: Song) async {
        guard let link = song.wishlistSpotifyURL, let client = session.wishlist else { return }
        wishlistBusy.insert(song.id)
        defer { wishlistBusy.remove(song.id) }
        do {
            _ = try await client.add(spotifyLink: link)
            wishlistAdded.insert(song.id)
            wishlistFailed.remove(song.id)
            if let matched = await matchLibrarySong(for: song) {
                wishlistPlayable[song.id] = matched
            }
        } catch {
            wishlistFailed.insert(song.id)
        }
    }

    /// Resolve New Picks previews that already exist in the library (or just landed
    /// after a wishlist import) so the trailing control can offer Play.
    private func resolveNewPicksLibraryMatches(_ songs: [Song]) async {
        for song in songs where wishlistPlayable[song.id] == nil {
            if Task.isCancelled { return }
            if let matched = await matchLibrarySong(for: song) {
                wishlistPlayable[song.id] = matched
                wishlistAdded.insert(song.id)
            }
        }
    }

    private func matchLibrarySong(for song: Song) async -> Song? {
        let hit = SpotifySearchHit(
            kind: "track",
            spotifyId: spotifyId(from: song.wishlistSpotifyURL) ?? "",
            spotifyUrl: song.wishlistSpotifyURL ?? "",
            title: song.title,
            artist: song.displayArtist,
            album: song.album ?? "",
            coverUrl: song.coverArt ?? "",
            trackCount: nil)
        return await LibraryMatcher.matchedSong(for: hit, client: session.client)
    }

    private func spotifyId(from url: String?) -> String? {
        guard let url, let parsed = URL(string: url) else { return nil }
        let parts = parsed.path.split(separator: "/").map(String.init)
        guard let trackIdx = parts.firstIndex(of: "track"), trackIdx + 1 < parts.count else {
            return nil
        }
        return parts[trackIdx + 1]
            .split(separator: "?")
            .first
            .map(String.init)
    }

    private func play(_ mix: DailyMix, shuffled: Bool, startAt: Int = 0) {
        let songs = mix.songs.filter { !session.rotation.excludedIDs.contains($0.id) }
        guard !songs.isEmpty else { return }
        if isNonstop {
            // Real Nonstop station: liked/near/random refill + session skip bans.
            if startAt > 0, startAt < songs.count {
                let rotated = Array(songs[startAt...]) + Array(songs[..<startAt])
                player.startNonstop(seeds: rotated)
            } else {
                player.startNonstop(seeds: songs)
            }
            return
        }
        // Prefer library copies over Deezer previews when New Picks already matched them.
        let preferLibrary = withLibraryMatches(songs)
        // New Picks caches Deezer CDN links that expire ~15m — refresh remaining previews.
        if isNewPicks || preferLibrary.contains(where: \.isPreview) {
            Task {
                let fresh = await DeezerCatalog.refreshPreviews(in: preferLibrary)
                // Keep resolved list as original previews for UI; only the play queue swaps.
                let queue = withLibraryMatches(fresh)
                if shuffled {
                    player.playShuffled(
                        queue, context: PlaybackContext(label: mix.title, kind: .mix))
                } else {
                    player.play(
                        queue,
                        startAt: min(startAt, queue.count - 1),
                        context: PlaybackContext(label: mix.title, kind: .mix))
                }
            }
            return
        }
        if shuffled {
            player.playShuffled(
                preferLibrary, context: PlaybackContext(label: mix.title, kind: .mix))
        } else {
            player.play(
                preferLibrary,
                startAt: min(startAt, preferLibrary.count - 1),
                context: PlaybackContext(label: mix.title, kind: .mix))
        }
    }

    /// Swap New Picks preview rows for their library matches when we have them.
    private func withLibraryMatches(_ songs: [Song]) -> [Song] {
        guard isNewPicks, !wishlistPlayable.isEmpty else { return songs }
        return songs.map { wishlistPlayable[$0.id] ?? $0 }
    }

    private func loadIfNeeded() async {
        if let mix, !mix.songs.isEmpty {
            resolved = Self.cleaned(mix, excluded: session.rotation.excludedIDs)
            return
        }
        let want = title ?? mix?.title
        let wantId = mix?.id
        guard let want, !want.isEmpty else { return }
        isLoading = true
        error = nil
        defer { isLoading = false }
        do {
            if session.rotation.songIDs.isEmpty {
                await session.rotation.refresh()
            }
            let excluded = session.rotation.excludedIDs
            var local = MadeForYouStore.cached(userKey: session.account.userKey)
            if local.isEmpty {
                local = await MadeForYouStore.refreshIfNeeded(session: session)
            }
            if let found = local.first(where: { $0.id == wantId || $0.title == want }) {
                if let cleaned = Self.cleaned(found, excluded: excluded) {
                    resolved = cleaned
                } else {
                    error = "This mix is all Out of Rotation right now."
                }
            } else {
                error = "Couldn’t find \(want)."
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private static func cleaned(_ mix: DailyMix, excluded: Set<String>) -> DailyMix? {
        guard !excluded.isEmpty else { return mix }
        let songs = mix.songs.filter { !excluded.contains($0.id) }
        guard !songs.isEmpty else { return nil }
        var copy = mix
        copy.songs = songs
        return copy
    }
}

/// The wash behind a mix page. Always paints a colour straight away (the
/// mix's own seed colour), then moves to the cover's colour once the cover
/// photo or album art has loaded, so the page is never left plain black
/// when a cover is slow or fails.
private struct MixCanvas: View {
    let spec: MixCoverSpec
    let coverKey: String?
    let coverURL: URL?

    @State private var tint: UIColor?

    /// Seed colour, or anything already known without waiting.
    private var immediateTint: UIColor {
        if let art = MixCoverArt.cached(spec) { return PageTint.tone(spec.accent(art)) }
        if case .mix = spec.template, let coverKey, let hit = PageTint.cached(for: coverKey) {
            return hit
        }
        return PageTint.tone(spec.accent(nil))
    }

    var body: some View {
        TintedCanvas(tint: tint ?? immediateTint, height: 440)
            .animation(.easeOut(duration: 0.45), value: tint)
            .task(id: spec.taskKey) { await upgrade() }
    }

    private func upgrade() async {
        // Genre / year covers have a fixed colour — nothing to wait for.
        guard case .mix = spec.template else { return }
        if let art = MixCoverArt.cached(spec) {
            tint = PageTint.tone(spec.accent(art))
            return
        }
        // Album art colour first; the header's photo cover wins if it lands.
        if let coverKey, let color = await PageTint.load(url: coverURL, key: coverKey),
           !Task.isCancelled, MixCoverArt.cached(spec) == nil {
            tint = color
        }
        for _ in 0..<24 {
            if Task.isCancelled { return }
            if let art = MixCoverArt.cached(spec) {
                tint = PageTint.tone(spec.accent(art))
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }
}
