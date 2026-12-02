import SwiftUI

/// Button that reveals popular Spotify tracks matching an artist/album query,
/// filtered to ones that don't already look like they're in the local library.
struct SpotifyMissingTracksSection: View {
    /// Shown on the disclosure button.
    var buttonTitle: String = "Find popular songs you don't have"
    /// Spotify search query (e.g. `artist:"Radiohead"` or `album:"OK Computer" artist:Radiohead`).
    let query: String
    /// Local tracks used to filter out songs already owned.
    let ownedSongs: [Song]

    @EnvironmentObject private var session: AppSession
    @Environment(\.dromeAccent) private var dromeAccent

    @State private var hits: [SpotifySearchHit] = []
    @State private var added = Set<String>()
    @State private var adding = Set<String>()
    @State private var isLoading = false
    @State private var didLoad = false
    @State private var error: String?
    /// Per-row add failures — never wipe the whole recommend list.
    @State private var addError: String?
    @State private var isExpanded = false

    var body: some View {
        Group {
            if session.wishlist == nil {
                EmptyView()
            } else {
                Section {
                    if !isExpanded {
                        Button {
                            isExpanded = true
                            Task { await loadIfNeeded() }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "sparkles")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(dromeAccent)
                                    .frame(width: 28, alignment: .center)
                                Text(buttonTitle)
                                    .font(DromeTheme.rowTitle)
                                    .foregroundStyle(.white)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.white.opacity(0.45))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 13)
                            .background(
                                dromeAccent.opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets(
                            top: 10,
                            leading: DromeTheme.Space.screen,
                            bottom: 10,
                            trailing: DromeTheme.Space.screen))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    } else if isLoading {
                        HStack(spacing: 12) {
                            ProgressView()
                                .tint(dromeAccent)
                            Text("Checking Spotify…")
                                .foregroundStyle(DromeTheme.muted)
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    } else if let error {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(error)
                                .font(.subheadline)
                                .foregroundStyle(.red)
                            Button("Try Again") {
                                didLoad = false
                                Task { await loadIfNeeded() }
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(dromeAccent)
                            .buttonStyle(.borderless)
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    } else if hits.isEmpty {
                        Text("Nothing missing — top matches look like tracks you already have.")
                            .font(.subheadline)
                            .foregroundStyle(DromeTheme.muted)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    } else {
                        if let addError {
                            Text(addError)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                        }
                        ForEach(hits) { hit in
                            hitRow(hit)
                                .listRowInsets(EdgeInsets(
                                    top: 6,
                                    leading: DromeTheme.Space.screen,
                                    bottom: 6,
                                    trailing: DromeTheme.Space.screen))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                        }
                    }
                }
                .listSectionSeparator(.hidden)
            }
        }
    }

    private func hitRow(_ hit: SpotifySearchHit) -> some View {
        HStack(spacing: 12) {
            AsyncImage(url: URL(string: hit.coverUrl)) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().aspectRatio(contentMode: .fill)
                default:
                    Color(white: 0.16)
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

            Text(hit.title)
                .font(DromeTheme.rowTitle)
                .foregroundStyle(.white)
                .lineLimit(1)

            Spacer(minLength: 0)
            Button {
                Task { await add(hit) }
            } label: {
                Group {
                    if adding.contains(hit.id) {
                        ProgressView()
                            .tint(dromeAccent)
                    } else if added.contains(hit.id) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(dromeAccent)
                    } else {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                            .foregroundStyle(dromeAccent)
                    }
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            // `.plain` often swallows taps inside List rows; Wishlist uses borderless.
            .buttonStyle(.borderless)
            .disabled(adding.contains(hit.id) || added.contains(hit.id))
            .accessibilityLabel(added.contains(hit.id) ? "Added to Wishlist" : "Add to Wishlist")
        }
        .contentShape(Rectangle())
        .onTapGesture {
            Task { await playPreview(hit) }
        }
    }

    private func playPreview(_ hit: SpotifySearchHit) async {
        let link = hit.spotifyUrl.isEmpty
            ? "https://open.spotify.com/track/\(hit.spotifyId)"
            : hit.spotifyUrl
        guard let song = await DeezerCatalog.previewSong(
            title: hit.title,
            artist: hit.artist,
            album: hit.album,
            coverURL: hit.coverUrl.isEmpty ? nil : hit.coverUrl,
            spotifyURL: link,
            spotifyId: hit.spotifyId)
        else { return }
        session.player.play(
            [song], startAt: 0,
            context: PlaybackContext(label: "Preview", kind: .search))
        NowPlayingPresenter.open()
    }

    private func loadIfNeeded() async {
        guard !didLoad, let wishlist = session.wishlist else { return }
        didLoad = true
        isLoading = true
        error = nil
        addError = nil
        defer { isLoading = false }

        do {
            let raw = try await wishlist.searchSpotify(query: query, limit: 10)
            let owned = Self.ownedKeys(from: ownedSongs)
            hits = raw.filter { hit in
                hit.kind == "track" || hit.kind.isEmpty
            }.filter { hit in
                !Self.looksOwned(hit, owned: owned)
            }
        } catch {
            self.error = CompanionNetworkError.shortReason(for: error)
        }
    }

    private func add(_ hit: SpotifySearchHit) async {
        guard let wishlist = session.wishlist else {
            addError = "Connect the wishlist companion to add tracks."
            return
        }
        guard !adding.contains(hit.id), !added.contains(hit.id) else { return }

        let url = hit.spotifyUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let link: String
        if !url.isEmpty {
            link = url
        } else if !hit.spotifyId.isEmpty {
            link = "https://open.spotify.com/track/\(hit.spotifyId)"
        } else {
            addError = "That track has no Spotify link."
            return
        }

        adding.insert(hit.id)
        addError = nil
        defer { adding.remove(hit.id) }

        do {
            _ = try await wishlist.add(spotifyLink: link)
            added.insert(hit.id)
        } catch {
            addError = CompanionNetworkError.shortReason(for: error)
        }
    }

    // MARK: - Ownership matching

    private static func ownedKeys(from songs: [Song]) -> Set<String> {
        LibraryMatcher.ownedKeys(from: songs)
    }

    private static func looksOwned(_ hit: SpotifySearchHit, owned: Set<String>) -> Bool {
        LibraryMatcher.looksOwned(hit, owned: owned)
    }
}


/// Back-compat alias for older call sites.
typealias SpotifyRecommendSection = SpotifyMissingTracksSection
