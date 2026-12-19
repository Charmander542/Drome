import SwiftUI

struct AlbumDetailView: View {
    let albumID: String
    var placeholder: Album?

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var ratings: RatingsStore
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var rotation: RotationManager
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.isWideLayout) private var isWideLayout
    @Environment(\.miniPlayerClearance) private var miniPlayerClearance

    @State private var album: AlbumWithSongs?
    @State private var error: String?
    @State private var isLoading = true
    @State private var artistDestination: ArtistNav?
    @State private var visibleSongCount = ProgressiveSongReveal.initial
    @State private var mixBusy = false
    /// "Add Missing Songs to Wishlist" (companion wishlist) state.
    @State private var finishBusy = false
    @State private var finishChoices: [AlbumCompletion.AlbumCandidate] = []
    @State private var finishPending: FinishPlan?
    @State private var finishMessage: String?
    /// True once the library copy is known to have every song on the
    /// Spotify album; hides "Add Missing Songs to Wishlist". Nil while unknown.
    @State private var albumComplete: Bool?
    /// Apple Music-style stars: this album's songs among the artist's most played.
    @State private var popularIDs: Set<String> = []
    /// Wishlist songs for this album the library doesn't have yet.
    @State private var pendingWishes: [WishlistEntry] = []
    /// Bumped after "Add Missing Songs to Wishlist" adds songs, so the rows show at once.
    @State private var wishRefreshToken = 0

    /// Missing songs waiting on "Add N Songs?" before they go to the wishlist.
    private struct FinishPlan: Identifiable {
        let id = UUID()
        var albumName: String
        var tracks: [AlbumCompletion.RemoteTrack]
        var alreadyWished: Int
    }

    private struct ArtistNav: Hashable, Identifiable {
        let id: String
        let name: String
    }

    var body: some View {
        Group {
            if let album {
                content(album)
            } else if let placeholder, isLoading {
                content(Self.shell(from: placeholder), songsReady: false)
            } else if isLoading {
                LoadingStateView()
            } else if let error {
                ErrorStateView(message: error) { Task { await load() } }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .dromeDetailNavigationBackdrop()
        .toolbarColorScheme(.dark, for: .navigationBar)
        .navigationDestination(item: $artistDestination) { dest in
            ArtistDetailView(artistID: dest.id, placeholderName: dest.name)
        }
        .overlay(alignment: .top) { finishToast }
        .task(id: finishMessage) {
            guard let message = finishMessage else { return }
            AccessibilityNotification.Announcement(message).post()
            try? await Task.sleep(for: .seconds(4))
            if finishMessage == message { finishMessage = nil }
        }
        .confirmationDialog(
            "Which version of this album?",
            isPresented: Binding(
                get: { !finishChoices.isEmpty },
                set: { if !$0 { finishChoices = [] } }),
            titleVisibility: .visible
        ) {
            ForEach(finishChoices) { choice in
                Button(Self.choiceLabel(choice)) {
                    guard let album else { return }
                    Task { await finishAlbum(album, spotifyAlbumId: choice.id) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Spotify has more than one version. Missing songs from the one you pick go to your wishlist.")
        }
        .confirmationDialog(
            "Add \(finishPending?.tracks.count ?? 0) songs to your wishlist?",
            isPresented: Binding(
                get: { finishPending != nil },
                set: { if !$0 { finishPending = nil } }),
            titleVisibility: .visible,
            presenting: finishPending
        ) { plan in
            Button("Add \(plan.tracks.count) Songs") {
                Task { await addToWishlist(plan) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { plan in
            Text("These songs from “\(plan.albumName)” aren’t in your library yet.")
        }
        .task { await load() }
        .task(id: completionCheckKey) {
            guard let album, !album.songs.isEmpty else { return }
            await checkAlbumComplete(album)
        }
        .task(id: completionCheckKey) {
            guard let album, !album.songs.isEmpty else { return }
            await loadPopular(album)
        }
        .task(id: "\(album?.id ?? "")|\(wishRefreshToken)") {
            await watchWishlist()
        }
    }

    // MARK: - Popular songs

    /// Star the album's songs that rank among the artist's most played.
    private func loadPopular(_ album: AlbumWithSongs) async {
        guard let artist = album.artist, !PopularTracks.isCompilationArtist(artist) else {
            popularIDs = []
            return
        }
        let top = await ArtistTopSongsCache.songs(artist: artist, client: session.client)
        guard !Task.isCancelled else { return }
        let picks = PopularTracks.pick(
            album: album.songs.map { PopularTracks.Track(id: $0.id, title: $0.title) },
            top: top.map { PopularTracks.Track(id: $0.id, title: $0.title) })
        popularIDs = Set(picks)
    }

    // MARK: - Wishlist songs for this album

    /// While the page is open, wished songs for this album show as "On your
    /// wishlist" rows; when one leaves the list the album reloads so the real
    /// song appears if it's in the library now.
    private func watchWishlist() async {
        guard let wishlist = session.wishlist else { return }
        var previous = Set<Int64>()
        while !Task.isCancelled {
            guard let current = album, !current.songs.isEmpty else {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            guard let entries = try? await wishlist.list() else {
                // Companion unreachable: keep what's shown, look again later.
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                continue
            }
            guard !Task.isCancelled else { return }
            let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let wishes = entries.map {
                WishlistPending.Wish(
                    id: $0.id, kind: $0.kind, title: $0.title, artist: $0.artist,
                    album: $0.album)
            }
            let pending = WishlistPending.forAlbum(
                wishes, albumName: current.name, albumArtist: current.artist,
                ownedTitles: current.songs.map(\.title))
                .compactMap { byID[$0.id] }
            let ids = Set(pending.map(\.id))
            pendingWishes = pending
            // One left the list since the last look: reload so its real row shows.
            if !previous.isSubset(of: ids) {
                await load()
            }
            previous = ids
            let seconds: UInt64 = ids.isEmpty ? 60 : 20
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
        }
    }

    /// Re-run the completeness check when the album's songs arrive or change.
    private var completionCheckKey: String {
        guard let album else { return "" }
        return "\(album.id)|\(album.songs.count)"
    }

    private static func shell(from placeholder: Album) -> AlbumWithSongs {
        AlbumWithSongs(
            id: placeholder.id,
            name: placeholder.name,
            artist: placeholder.artist,
            artistId: placeholder.artistId,
            coverArt: placeholder.coverArt,
            songCount: placeholder.songCount,
            duration: placeholder.duration,
            year: placeholder.year,
            genre: placeholder.genre,
            userRating: placeholder.userRating,
            song: [])
    }

    private func content(_ album: AlbumWithSongs, songsReady: Bool = true) -> some View {
        let allSongs = album.songs
        let visible = Array(allSongs.prefix(visibleSongCount))
        let canPlay = songsReady && !allSongs.isEmpty

        return List {
            Section {
                header(album, canPlay: canPlay, songsReady: songsReady)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    .dromeHideListSeparators()
            }
            .listSectionSeparator(.hidden)

            if !songsReady {
                Section {
                    HStack {
                        Spacer()
                        ProgressView()
                        Text("Loading tracks…")
                            .font(.subheadline)
                            .foregroundStyle(DromeTheme.muted)
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                    .dromeHideListSeparators()
                }
                .listSectionSeparator(.hidden)
            } else {
                songColumnsHeader
                ForEach(discSections(for: visible, allSongs: allSongs), id: \.id) { section in
                    Section {
                        ForEach(section.rows, id: \.song.id) { row in
                            SongRow(
                                song: row.song,
                                index: row.displayTrack,
                                isPopular: popularIDs.contains(row.song.id)
                            ) {
                                player.play(
                                    allSongs,
                                    startAt: row.albumIndex,
                                    context: PlaybackContext(
                                        label: album.name, kind: .album(id: album.id)))
                            }
                            .listRowBackground(Color.clear)
                            .listRowInsets(DromeTheme.DetailInsets.songRow)
                            .dromeHideListSeparators()
                        }
                    } header: {
                        if let title = section.header {
                            Text(title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(DromeTheme.muted)
                                .textCase(nil)
                        }
                    }
                    .listSectionSeparator(.hidden)
                }

                if visibleSongCount < allSongs.count {
                    Section {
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
                    .listSectionSeparator(.hidden)
                }
            }

            if songsReady, !pendingWishes.isEmpty {
                Section {
                    ForEach(pendingWishes) { wish in
                        WishlistPendingRow(entry: wish)
                            .listRowBackground(Color.clear)
                            .listRowInsets(DromeTheme.DetailInsets.songRow)
                            .dromeHideListSeparators()
                    }
                } header: {
                    Text("Not in your library yet")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DromeTheme.muted)
                        .textCase(nil)
                }
                .listSectionSeparator(.hidden)
            }

            if songsReady, !allSongs.isEmpty {
                Section {
                    ListSummaryRow(text: ListSummaryRow.text(
                        year: album.year,
                        songCount: allSongs.count,
                        seconds: album.duration ?? allSongs.compactMap(\.duration).reduce(0, +)))
                }
                .listSectionSeparator(.hidden)
            }

            if songsReady {
                SpotifyMissingTracksSection(
                    buttonTitle: "Find songs on this album you’re missing",
                    query: spotifyAlbumQuery(album),
                    ownedSongs: allSongs
                )
            }
        }
        .listStyle(.plain)
        .wideSongColumns(showsAlbum: false)
        .listSectionSpacing(0)
        .scrollContentBackground(.hidden)
        .scrollIndicators(.hidden)
        // Extra room at the end of the list so the last row can scroll above
        // the mini player. Not a safe-area inset: shrinking the viewport can
        // leave one header row taller than the list, and then it will not scroll.
        .modifier(AlbumMiniPlayerScrollMargin(height: albumBottomScrollMargin))
        .background(
            ArtworkCanvas(
                coverURL: session.artworkURL(id: album.coverArt ?? album.id, size: 800),
                cacheKey: album.coverArt ?? album.id)
        )
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                // Aura QueueAllMenu + useful album actions; chrome stays Drome.
                Menu {
                    Button {
                        player.playNext(allSongs)
                    } label: {
                        Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
                    }
                    .disabled(!canPlay)

                    Button {
                        player.addToQueue(allSongs)
                    } label: {
                        Label("Add to Queue", systemImage: "text.append")
                    }
                    .disabled(!canPlay)

                    Button {
                        player.playShuffled(
                            allSongs,
                            context: PlaybackContext(label: album.name, kind: .album(id: album.id)))
                    } label: {
                        Label("Shuffle Play", systemImage: "shuffle")
                    }
                    .disabled(!canPlay)

                    Button {
                        Task { await startInstantMix(album) }
                    } label: {
                        Label("Instant Mix", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .disabled(!canPlay || mixBusy)

                    Divider()

                    Button {
                        downloads.download(
                            allSongs, albumId: album.id,
                            albumName: album.name, artist: album.artist)
                    } label: {
                        Label(
                            albumFullyDownloaded(album) ? "Downloaded" : "Download Album",
                            systemImage: albumFullyDownloaded(album)
                                ? "checkmark.circle.fill" : "arrow.down.circle")
                    }
                    .disabled(!canPlay || albumFullyDownloaded(album))

                    if session.wishlist != nil, albumComplete != true {
                        Button {
                            Task { await getRestOfAlbum(album) }
                        } label: {
                            Label("Add Missing Songs to Wishlist", systemImage: "text.badge.plus")
                        }
                        .disabled(!songsReady || finishBusy)
                    }

                    Divider()

                    if albumIsOutOfRotation(allSongs) {
                        Button {
                            Task { await putAlbumBackInRotation(album) }
                        } label: {
                            Label("Put Album Back in Rotation", systemImage: "lock.open")
                        }
                    } else {
                        Button {
                            Task { await markAlbumOutOfRotation(album) }
                        } label: {
                            Label("Mark Album Out of Rotation", systemImage: "lock")
                        }
                        .disabled(!canPlay)
                    }

                    Divider()

                    Button {
                        BoopShare.present(.album(
                            id: album.id, name: album.name, artist: album.artist, year: album.year,
                            songCount: album.songCount ?? (allSongs.isEmpty ? nil : allSongs.count),
                            coverArt: album.coverArt))
                    } label: {
                        Label("Share Album", systemImage: "square.and.arrow.up")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .rotationEffect(.degrees(90))
                }
                .accessibilityLabel("More")
            }
        }
    }

    /// iPad / Mac: the song table's column titles (Aura's album table).
    @ViewBuilder
    private var songColumnsHeader: some View {
        if isWideLayout, !dynamicTypeSize.isAccessibilitySize {
            Section {
                WideSongColumnsHeader(numbered: true, showsAlbum: false)
                    .listRowBackground(Color.clear)
                    .listRowInsets(DromeTheme.DetailInsets.songRow)
                    .dromeHideListSeparators()
            }
            .listSectionSeparator(.hidden)
        }
    }

    @ViewBuilder
    private func header(_ album: AlbumWithSongs, canPlay: Bool, songsReady: Bool) -> some View {
        if dynamicTypeSize >= .xxxLarge {
            accessibilityHeader(album, canPlay: canPlay, songsReady: songsReady)
        } else if isWideLayout {
            wideHeader(album, canPlay: canPlay, songsReady: songsReady)
        } else {
            standardHeader(album, canPlay: canPlay, songsReady: songsReady)
        }
    }

    /// iPad / Mac: the sleeve beside the title and actions, as Music and
    /// Aura's Mac app lay out a wide album page, instead of a centred column.
    private func wideHeader(_ album: AlbumWithSongs, canPlay: Bool, songsReady: Bool) -> some View {
        HStack(alignment: .bottom, spacing: 28) {
            RemoteImage(url: session.artworkURL(id: album.coverArt ?? album.id, size: 800))
                .frame(width: 240, height: 240)
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
                .shadow(color: .black.opacity(0.25), radius: 16, y: 8)

            VStack(alignment: .leading, spacing: 8) {
                Text(album.name)
                    .font(.largeTitle.bold())
                    .foregroundStyle(.white)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)

                if let artist = album.artist, !artist.isEmpty {
                    accessibilityArtistLink(
                        artist: ArtistCredits.display(albumArtist: artist, artists: nil),
                        artistId: album.artistId)
                }

                if let detail = detailMetaLine(album) {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(DromeTheme.muted)
                }

                StarRatingControl(rating: album.userRating ?? 0, size: 18) { newRating in
                    Task { await rateAlbum(album, rating: newRating) }
                }

                albumActionRow(album, canPlay: canPlay, songsReady: songsReady, horizontalPadding: 0)
                    .frame(maxWidth: 480, alignment: .leading)
                    .padding(.top, 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, DromeTheme.Space.section)
        .accessibilityIdentifier("drome.album.screen")
    }

    /// Default-size header. Kept identical to the pre-accessibility layout:
    /// 240pt sleeve, title under it, one action row.
    private func standardHeader(_ album: AlbumWithSongs, canPlay: Bool, songsReady: Bool) -> some View {
        VStack(spacing: DromeTheme.Space.lg) {
            RemoteImage(url: session.artworkURL(id: album.coverArt ?? album.id, size: 800))
                .frame(width: 240, height: 240)
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
                .shadow(color: .black.opacity(0.15), radius: 12, y: 6)

            VStack(spacing: 6) {
                Text(album.name)
                    .font(.title.bold())
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)

                if let artist = album.artist, !artist.isEmpty {
                    albumArtistLink(
                        artist: ArtistCredits.display(albumArtist: artist, artists: nil),
                        artistId: album.artistId)
                }

                // Genre · year · lossless under the artist (Aura / sleeve-style chips).
                // Track count + duration close the song list instead.
                if let detail = detailMetaLine(album) {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(DromeTheme.muted)
                        .multilineTextAlignment(.center)
                }

                StarRatingControl(rating: album.userRating ?? 0, size: 18) { newRating in
                    Task { await rateAlbum(album, rating: newRating) }
                }
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity)

            albumActionRow(album, canPlay: canPlay, songsReady: songsReady)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, DromeTheme.Space.section)
        .accessibilityIdentifier("drome.album.screen")
    }

    /// Side-by-side sleeve and one-line credits. A stacked title plus a 240pt
    /// cover puts Play and Shuffle under the mini player on a 375pt phone
    /// once type reaches xxxLarge, and at every accessibility size. Text is
    /// capped at AX1 so both buttons clear the player on first paint.
    private func accessibilityHeader(_ album: AlbumWithSongs, canPlay: Bool, songsReady: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                RemoteImage(url: session.artworkURL(id: album.coverArt ?? album.id, size: 400))
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(album.name)
                        .font(.headline.bold())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let artist = album.artist, !artist.isEmpty {
                        accessibilityArtistLink(
                            artist: ArtistCredits.display(albumArtist: artist, artists: nil),
                            artistId: album.artistId)
                    }

                    if let detail = detailMetaLine(album) {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(DromeTheme.muted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    StarRatingControl(rating: album.userRating ?? 0, size: 16) { newRating in
                        Task { await rateAlbum(album, rating: newRating) }
                    }
                }
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            }
            .padding(.horizontal, DromeTheme.Space.screen)

            albumActionRow(album, canPlay: canPlay, songsReady: songsReady)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .accessibilityIdentifier("drome.album.screen")
    }

    /// Extra scroll space at accessibility sizes so the last song can move
    /// above the mini player and the tab bar. Zero at the default size, so
    /// the list is untouched. The floor covers the case where the measured
    /// player height has not reached this screen.
    private var albumBottomScrollMargin: CGFloat {
        guard dynamicTypeSize >= .xxxLarge else { return 0 }
        if !dynamicTypeSize.isAccessibilitySize {
            return max(miniPlayerClearance, 120)
        }
        let floor: CGFloat
        if dynamicTypeSize >= .accessibility5 {
            floor = 240
        } else if dynamicTypeSize >= .accessibility4 {
            floor = 200
        } else if dynamicTypeSize >= .accessibility3 {
            floor = 160
        } else if dynamicTypeSize >= .accessibility2 {
            floor = 120
        } else {
            floor = 96
        }
        return max(miniPlayerClearance, floor)
    }

    private func albumActionRow(_ album: AlbumWithSongs, canPlay: Bool, songsReady: Bool,
                                horizontalPadding: CGFloat = DromeTheme.Space.screen) -> some View {
        LibraryAlbumActionRow(
            canPlay: canPlay,
            songsReady: songsReady,
            songIDs: album.songs.map(\.id),
            mixBusy: mixBusy,
            onShuffle: {
                player.playShuffled(
                    album.songs,
                    context: PlaybackContext(label: album.name, kind: .album(id: album.id)))
            },
            onPlay: {
                player.play(
                    album.songs, startAt: 0,
                    context: PlaybackContext(label: album.name, kind: .album(id: album.id)))
            },
            onInstantMix: {
                Task { await startInstantMix(album) }
            },
            onDownload: {
                downloads.download(
                    album.songs, albumId: album.id,
                    albumName: album.name, artist: album.artist)
            },
            onCancelDownload: {
                downloads.cancel(songIds: album.songs.map(\.id))
            }
        )
        .padding(.horizontal, horizontalPadding)
    }

    @ViewBuilder
    private func accessibilityArtistLink(artist: String, artistId: String?) -> some View {
        if let artistId, !artistId.isEmpty {
            Button {
                artistDestination = ArtistNav(id: artistId, name: artist)
            } label: {
                accessibilityArtistName(artist)
            }
            .buttonStyle(.plain)
        } else {
            accessibilityArtistName(artist)
        }
    }

    private func accessibilityArtistName(_ artist: String) -> some View {
        Text(artist)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(DromeTheme.muted)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func albumArtistLink(artist: String, artistId: String?) -> some View {
        if let artistId, !artistId.isEmpty {
            // Plain button + navigationDestination avoids List’s trailing chevron
            // and keeps the name visually centered under the title.
            Button {
                artistDestination = ArtistNav(id: artistId, name: artist)
            } label: {
                Text(artist)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DromeTheme.muted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)
        } else {
            Text(artist)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(DromeTheme.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
    }

    /// Genre · year · losslessness for the header (count/time live at list foot).
    private func detailMetaLine(_ album: AlbumWithSongs) -> String? {
        var parts: [String] = []
        if let genre = album.genre?.trimmingCharacters(in: .whitespacesAndNewlines),
           !genre.isEmpty {
            parts.append(genre)
        }
        if let year = album.year {
            parts.append(String(year))
        }
        if albumLooksLossless(album) {
            parts.append(String(localized: "Lossless"))
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " · ")
    }

    /// True when most tracks look like library lossless (FLAC/ALAC/WAV…).
    private func albumLooksLossless(_ album: AlbumWithSongs) -> Bool {
        let songs = album.songs
        guard !songs.isEmpty else { return false }
        let lossless = songs.filter(\.needsSoloStream).count
        return lossless * 2 >= songs.count
    }

    private func spotifyAlbumQuery(_ album: AlbumWithSongs) -> String {
        let name = album.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = (album.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if artist.isEmpty {
            return "album:\"\(name)\""
        }
        return "album:\"\(name)\" artist:\"\(artist)\""
    }

    // MARK: - Out of Rotation

    private func albumIsOutOfRotation(_ songs: [Song]) -> Bool {
        !songs.isEmpty && songs.allSatisfy { rotation.contains($0.id) }
    }

    /// Every song on the album leaves shuffle and autoplay. Songs already out
    /// (a low rating, a playlist mark) aren't recorded, so putting the album
    /// back leaves them where they were.
    private func markAlbumOutOfRotation(_ album: AlbumWithSongs) async {
        let userKey = session.account.userKey
        let moved = Set(album.songs.map(\.id)).filter { !rotation.contains($0) }
        PlaylistOrderStore.setAlbumOORSongIDs(
            PlaylistOrderStore.albumOORSongIDs(album.id, userKey: userKey).union(moved),
            albumID: album.id, userKey: userKey)
        await rotation.addAll(album.songs, manual: true)
        finishMessage = "Album out of rotation"
    }

    private func putAlbumBackInRotation(_ album: AlbumWithSongs) async {
        let userKey = session.account.userKey
        let albumIDs = Set(album.songs.map(\.id))
        var putBack = PlaylistOrderStore.albumOORSongIDs(album.id, userKey: userKey)
            .intersection(albumIDs)
        if putBack.isEmpty {
            // Marked out some other way (song by song): bring back what's out by
            // hand, but songs out for a low rating stay out.
            putBack = albumIDs.filter { rotation.contains($0) && !rotation.isAutomatic($0) }
        }
        PlaylistOrderStore.setAlbumOORSongIDs([], albumID: album.id, userKey: userKey)
        await rotation.removeAll(ids: putBack)
        finishMessage = putBack.count == albumIDs.count
            ? "Album back in rotation"
            : "\(putBack.count) of \(albumIDs.count) songs back in rotation"
    }

    // MARK: - Add Missing Songs to Wishlist

    @ViewBuilder
    private var finishToast: some View {
        if finishBusy || finishMessage != nil {
            HStack(spacing: 10) {
                if finishBusy {
                    ProgressView()
                        .tint(.white)
                }
                Text(finishBusy ? "Finding the rest of this album…" : (finishMessage ?? ""))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.leading)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background(.ultraThinMaterial, in: Capsule())
            .environment(\.colorScheme, .dark)
            .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
            .padding(.horizontal, DromeTheme.Space.screen)
            .padding(.top, 8)
            .onTapGesture { if !finishBusy { finishMessage = nil } }
            .transition(.move(edge: .top).combined(with: .opacity))
            .accessibilityIdentifier("drome.album.finishToast")
        }
    }

    private static func choiceLabel(_ choice: AlbumCompletion.AlbumCandidate) -> String {
        guard let count = choice.trackCount, count > 0 else { return choice.title }
        return "\(choice.title) · \(count == 1 ? "1 song" : "\(count) songs")"
    }

    /// Menu action: find this album on Spotify via the companion, then
    /// wishlist only the songs the library copy doesn't have.
    private func getRestOfAlbum(_ album: AlbumWithSongs) async {
        guard !finishBusy, let wishlist = session.wishlist else { return }
        finishBusy = true
        finishMessage = nil
        do {
            let pick = try await spotifyAlbumPick(album, wishlist: wishlist)
            switch pick {
            case .none:
                finishBusy = false
                finishMessage = "Couldn’t find this album on Spotify."
            case .choose(let options):
                finishBusy = false
                finishChoices = options
            case .match(let candidate):
                await finishAlbum(album, spotifyAlbumId: candidate.id)
            }
        } catch {
            finishBusy = false
            finishMessage = CompanionNetworkError.shortReason(for: error)
        }
    }

    private func spotifyAlbumPick(
        _ album: AlbumWithSongs, wishlist: DromeWishlistClient
    ) async throws -> AlbumCompletion.AlbumPick {
        let name = album.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = (album.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // Field-filtered first; plain words catch titles the filter misses.
        let queries = [
            spotifyAlbumQuery(album),
            [name, artist].filter { !$0.isEmpty }.joined(separator: " "),
        ]
        var candidates: [AlbumCompletion.AlbumCandidate] = []
        var pick = AlbumCompletion.AlbumPick.none
        for (index, query) in queries.enumerated() {
            let hits: [SpotifySearchHit]
            do {
                hits = try await wishlist.search(query: query, types: "album", limit: 10)
            } catch {
                // A failed fallback keeps the first query's answer (none).
                if index == 0 { throw error }
                break
            }
            for hit in hits where hit.kind == "album" && !hit.spotifyId.isEmpty
                && !candidates.contains(where: { $0.id == hit.spotifyId }) {
                candidates.append(AlbumCompletion.AlbumCandidate(
                    id: hit.spotifyId, title: hit.title, artist: hit.artist, trackCount: hit.trackCount))
            }
            pick = AlbumCompletion.pickAlbum(
                candidates, title: name, artist: artist, localTrackCount: album.songs.count)
            if pick != .none { break }
        }
        return pick
    }

    /// The Spotify album's songs that the library copy doesn't have.
    private func missingSongs(
        _ album: AlbumWithSongs, spotifyAlbumId: String, wishlist: DromeWishlistClient
    ) async throws -> (listing: SpotifyAlbumTracks, missing: [AlbumCompletion.RemoteTrack]) {
        let listing = try await wishlist.albumTracks(spotifyAlbumId: spotifyAlbumId)
        let remote = listing.tracks.map {
            AlbumCompletion.RemoteTrack(
                id: $0.spotifyId, url: $0.spotifyUrl, title: $0.title,
                disc: $0.discNumber, track: $0.trackNumber, durationMs: $0.durationMs)
        }
        let local = album.songs.map {
            AlbumCompletion.LocalTrack(
                title: $0.title, disc: $0.discNumber, track: $0.track, durationSeconds: $0.duration)
        }
        return (listing, AlbumCompletion.missingTracks(local: local, remote: remote))
    }

    /// Quietly checks whether the library already has every song, so the
    /// menu can drop "Add Missing Songs to Wishlist". Unsure (no match, several
    /// editions, companion offline) leaves the item in place.
    private func checkAlbumComplete(_ album: AlbumWithSongs) async {
        guard let wishlist = session.wishlist, !album.songs.isEmpty else { return }
        if let cached = AlbumCompleteCache.answer(for: album) {
            albumComplete = cached
            return
        }
        // A gap in the track numbers means something is missing.
        if AlbumCompleteCache.hasTrackGap(album.songs) {
            albumComplete = false
            return
        }
        do {
            guard case .match(let candidate) = try await spotifyAlbumPick(album, wishlist: wishlist) else { return }
            let (_, missing) = try await missingSongs(album, spotifyAlbumId: candidate.id, wishlist: wishlist)
            try Task.checkCancellation()
            AlbumCompleteCache.store(album, complete: missing.isEmpty)
            albumComplete = missing.isEmpty
        } catch {
            // Leave the menu item; the listener can still try it.
        }
    }

    private func finishAlbum(_ album: AlbumWithSongs, spotifyAlbumId: String) async {
        guard let wishlist = session.wishlist else { return }
        finishBusy = true
        defer { finishBusy = false }
        do {
            let (listing, missing) = try await missingSongs(album, spotifyAlbumId: spotifyAlbumId, wishlist: wishlist)
            guard !missing.isEmpty else {
                AlbumCompleteCache.store(album, complete: true)
                albumComplete = true
                finishMessage = AlbumCompletion.resultMessage(added: 0, alreadyWished: 0)
                return
            }
            // Best effort: if the list can't be read, the server still dedupes.
            let wished = ((try? await wishlist.list()) ?? []).map {
                AlbumCompletion.WishedTrack(spotifyId: $0.spotifyId, title: $0.title, album: $0.album)
            }
            let spotifyName = listing.name.isEmpty ? album.name : listing.name
            let toAdd = AlbumCompletion.withoutWished(missing, wished: wished, albumTitle: spotifyName)
            let plan = FinishPlan(
                albumName: album.name, tracks: toAdd, alreadyWished: missing.count - toAdd.count)
            if toAdd.isEmpty {
                finishMessage = AlbumCompletion.resultMessage(added: 0, alreadyWished: plan.alreadyWished)
            } else if toAdd.count > AlbumCompletion.confirmAbove {
                finishPending = plan
            } else {
                await addToWishlist(plan)
            }
        } catch {
            finishMessage = CompanionNetworkError.shortReason(for: error)
        }
    }

    private func addToWishlist(_ plan: FinishPlan) async {
        guard let wishlist = session.wishlist, !plan.tracks.isEmpty else { return }
        finishBusy = true
        defer { finishBusy = false }
        var added = 0
        let links = plan.tracks.map(\.link)
        // The companion takes up to 40 links per POST.
        for start in stride(from: 0, to: links.count, by: 40) {
            let chunk = Array(links[start..<min(start + 40, links.count)])
            do {
                switch try await wishlist.add(spotifyLinks: chunk) {
                case .entry:
                    added += 1
                case .playlist(let result):
                    added += result.added
                }
            } catch {
                let reason = CompanionNetworkError.shortReason(for: error)
                finishMessage = added > 0
                    ? "\(AlbumCompletion.resultMessage(added: added, alreadyWished: 0)) The rest couldn't be added: \(reason)"
                    : reason
                return
            }
        }
        finishMessage = AlbumCompletion.resultMessage(added: added, alreadyWished: plan.alreadyWished)
        // Show the new songs as wishlist rows right away.
        wishRefreshToken &+= 1
    }

    private func albumFullyDownloaded(_ album: AlbumWithSongs) -> Bool {
        guard !album.songs.isEmpty else { return false }
        return album.songs.allSatisfy { downloads.isDownloaded($0.id) }
    }

    private func startInstantMix(_ album: AlbumWithSongs) async {
        guard !mixBusy, let seed = album.songs.first else { return }
        mixBusy = true
        defer { mixBusy = false }
        let mixed = await InstantMix.songs(from: seed, client: session.client)
        guard !mixed.isEmpty else { return }
        player.play(
            mixed, startAt: 0,
            context: PlaybackContext(label: "Instant Mix · \(album.name)", kind: .mix))
    }

    private func load() async {
        if let cached = LibraryDetailCache.album(albumID) {
            album = cached
            visibleSongCount = ProgressiveSongReveal.keepRevealed(
                visibleCount: visibleSongCount, total: cached.songs.count)
            isLoading = false
        } else {
            isLoading = true
        }
        error = nil
        defer { isLoading = false }
        do {
            let loaded = try await session.client.album(id: albumID)
            visibleSongCount = ProgressiveSongReveal.keepRevealed(
                visibleCount: visibleSongCount, total: loaded.songs.count)
            album = loaded
            LibraryDetailCache.store(album: loaded)
            let songs = loaded.songs
            var coverURLs = songs.prefix(24).compactMap { session.artworkURL(for: $0, size: 96) }
            if let hero = session.artworkURL(id: loaded.coverArt ?? loaded.id, size: 800) {
                coverURLs.insert(hero, at: 0)
            }
            ImageLoader.shared.prefetch(coverURLs, limit: 25, priority: .userInitiated)
            Task {
                await Task.yield()
                ratings.ingest(songs)
            }
        } catch {
            if album == nil {
                self.error = error.localizedDescription
            }
        }
    }

    private func rateAlbum(_ current: AlbumWithSongs, rating: Int) async {
        let clamped = min(5, max(0, rating))
        var updated = current
        updated.userRating = clamped == 0 ? nil : clamped
        album = updated
        do {
            try await session.client.setRating(id: current.id, rating: clamped)
        } catch {
            album = current
            self.error = error.localizedDescription
        }
    }

    // MARK: - Disc / track grouping (SubSonify Reddit request)

    private struct DiscSection: Identifiable {
        var id: String
        var header: String?
        var rows: [DiscRow]
    }

    private struct DiscRow {
        var song: Song
        /// Index into the full album song array for playback.
        var albumIndex: Int
        /// Number shown in the leading column (tag track # when present).
        var displayTrack: Int
    }

    /// Groups visible songs into Disc 1 / Disc 2… when multi-disc; otherwise one untitled section.
    private func discSections(for visible: [Song], allSongs: [Song]) -> [DiscSection] {
        let indexByID = Dictionary(uniqueKeysWithValues: allSongs.enumerated().map { ($0.element.id, $0.offset) })
        let discs = Set(visible.compactMap(\.discNumber)).filter { $0 > 0 }
        let multiDisc = discs.count > 1
            || (discs.contains(where: { $0 > 1 }) && visible.contains { ($0.discNumber ?? 1) > 1 })

        if !multiDisc {
            let rows: [DiscRow] = visible.enumerated().map { position, song in
                DiscRow(
                    song: song,
                    albumIndex: indexByID[song.id] ?? position,
                    displayTrack: song.track ?? (position + 1))
            }
            return [DiscSection(id: "all", header: nil, rows: rows)]
        }

        var buckets: [(disc: Int, songs: [Song])] = []
        var order: [Int] = []
        for song in visible {
            let disc = max(1, song.discNumber ?? 1)
            if let idx = buckets.firstIndex(where: { $0.disc == disc }) {
                buckets[idx].songs.append(song)
            } else {
                buckets.append((disc, [song]))
                order.append(disc)
            }
        }
        buckets.sort { $0.disc < $1.disc }

        return buckets.map { bucket in
            let rows: [DiscRow] = bucket.songs.enumerated().map { position, song in
                DiscRow(
                    song: song,
                    albumIndex: indexByID[song.id] ?? 0,
                    displayTrack: song.track ?? (position + 1))
            }
            return DiscSection(
                id: "disc-\(bucket.disc)",
                header: "Disc \(bucket.disc)",
                rows: rows)
        }
    }
}

/// Remembers whether a library album has every song on its Spotify edition,
/// so "Add Missing Songs to Wishlist" isn't re-checked on every visit. An answer holds
/// while the album's song count is unchanged: 30 days for "complete",
/// a day for "missing songs" (the wishlist may have filled it in).
enum AlbumCompleteCache {
    private static let key = "drome.albumComplete.v1"
    private static let maxEntries = 600

    static func answer(for album: AlbumWithSongs, now: Date = Date()) -> Bool? {
        guard let entry = entries()[album.id] as? [String: Any],
              let songs = entry["songs"] as? Int, songs == album.songs.count,
              let complete = entry["complete"] as? Bool,
              let at = entry["at"] as? Double else { return nil }
        let age = now.timeIntervalSince1970 - at
        return age < (complete ? 30 * 86_400 : 86_400) ? complete : nil
    }

    static func store(_ album: AlbumWithSongs, complete: Bool, now: Date = Date()) {
        var all = entries()
        all[album.id] = ["songs": album.songs.count, "complete": complete, "at": now.timeIntervalSince1970]
        if all.count > maxEntries {
            // Drop the oldest answers.
            let oldest = all.sorted {
                (($0.value as? [String: Any])?["at"] as? Double ?? 0) < (($1.value as? [String: Any])?["at"] as? Double ?? 0)
            }.prefix(all.count - maxEntries).map(\.key)
            for id in oldest { all[id] = nil }
        }
        UserDefaults.standard.set(all, forKey: key)
    }

    /// Track numbers that skip ("1, 2, 4") on any disc. Needs every song
    /// numbered; otherwise nothing can be said.
    static func hasTrackGap(_ songs: [Song]) -> Bool {
        var byDisc: [Int: Set<Int>] = [:]
        for song in songs {
            guard let track = song.track, track > 0 else { return false }
            byDisc[max(1, song.discNumber ?? 1), default: []].insert(track)
        }
        return byDisc.values.contains { numbers in
            guard let top = numbers.max() else { return false }
            return numbers.count < top
        }
    }

    private static func entries() -> [String: Any] {
        UserDefaults.standard.dictionary(forKey: key) ?? [:]
    }
}

/// Bottom scroll margin so album rows can move above the mini player.
/// A zero height leaves the list unchanged (the default size).
private struct AlbumMiniPlayerScrollMargin: ViewModifier {
    var height: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        if height > 0 {
            content.contentMargins(.bottom, height, for: .scrollContent)
        } else {
            content
        }
    }
}

/// Artists' top songs (Navidrome's getTopSongs) for album-page stars, kept
/// for a few hours so flipping between one artist's albums asks once.
@MainActor
private enum ArtistTopSongsCache {
    private static var byArtist: [String: (fetched: Date, songs: [Song])] = [:]
    private static let lifetime: TimeInterval = 6 * 60 * 60

    static func songs(artist: String, client: SubsonicClient) async -> [Song] {
        let key = artist.lowercased()
        if let hit = byArtist[key], Date().timeIntervalSince(hit.fetched) < lifetime {
            return hit.songs
        }
        // Stars are a nicety: a short timeout, and no stars on failure.
        guard let songs = try? await client.topSongs(
            artistName: artist, count: PopularTracks.rankCutoff, timeout: 8) else { return [] }
        if byArtist.count > 200 { byArtist.removeAll() }
        byArtist[key] = (Date(), songs)
        return songs
    }
}

/// A wished song this album doesn't have yet: a clock where the track
/// number goes, "On your wishlist" under the title.
private struct WishlistPendingRow: View {
    let entry: WishlistEntry

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "clock")
                .font(.subheadline)
                .foregroundStyle(DromeTheme.muted)
                .frame(width: 22, alignment: .trailing)

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title)
                    .font(DromeTheme.rowTitle)
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                Text("On your wishlist")
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("drome.album.pendingWish")
    }
}
