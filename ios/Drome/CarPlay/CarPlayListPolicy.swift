import Foundation

/// Pure list / hierarchy policy for CarPlay audio apps.
///
/// Keeps clamping, depth rules, and Home/Library template *structure* testable
/// without a CarPlay session or `xcodebuild`. Live templates pass runtime
/// `CPListTemplate` maxima in; `buildHomeSpec` / `buildLibrarySpec` are the
/// same blueprints the scene delegate follows.
enum CarPlayListPolicy: Sendable {
    /// CarPlay audio entitlement cap (root included).
    static let absoluteMaxDepth = 5
    /// Preferred max pushes including root — leave headroom for Now Playing.
    static let preferredMaxDepth = 4
    /// When `CPLimitableUserInterface.lists` is active, many vehicles show 12.
    static let limitedListItemCap = 12
    /// Comfortable home image-row tile count (system may show fewer).
    static let homeImageRowTiles = 8
    /// Album cover grids under section headers (Recently Played / Jump Back In /
    /// Recently Added) — enough for two CarPlay image rows when the vehicle allows.
    static let homeAlbumGridTiles = 12
    /// Library playlist / browse caps when not in limited UI.
    static let libraryBrowseCap = 40
    static let detailTrackCap = 80
    /// Recently Added cover tiles on the Library tab.
    static let libraryNewestTiles = 12
    /// Page size inside a letter list (More… pushes one extra level).
    static let letterPageSize = 20
    static let letterPageSizeLimited = 8

    struct Limits: Sendable, Equatable {
        var maxSections: Int
        var maxItems: Int
        /// True when the vehicle enforces shorter lists.
        var listsLimited: Bool

        static func resolve(
            maximumSectionCount: Int,
            maximumItemCount: Int,
            listsLimited: Bool
        ) -> Limits {
            let sections = max(1, maximumSectionCount)
            var items = max(1, maximumItemCount)
            if listsLimited {
                items = min(items, limitedListItemCap)
            }
            return Limits(maxSections: sections, maxItems: items, listsLimited: listsLimited)
        }

        var letterPageSize: Int {
            listsLimited ? letterPageSizeLimited : CarPlayListPolicy.letterPageSize
        }
    }

    struct SectionSpec: Sendable, Equatable {
        var header: String?
        var items: [ItemSpec]

        init(header: String? = nil, items: [ItemSpec]) {
            self.header = header
            self.items = items
        }
    }

    /// Stable row identity — never match Library rows by display title alone.
    enum ItemRole: String, Sendable, Equatable {
        case browseDownloaded
        case browseArtists
        case browseAlbums
        case browseTopRated
        case browseSmartPlaylists
        case browseGenres
        case shuffleLibrary
        case recentlyAdded
        case playlist
        case emptyPlaylists
        case message
        case retry
        case action
        case imageRow
    }

    struct ItemSpec: Sendable, Equatable {
        var title: String
        var subtitle: String?
        var hasImage: Bool
        var accessory: String?
        /// Image-row tile titles (when this item represents a `CPListImageRowItem`).
        var imageRowTitles: [String]?
        var role: ItemRole
        /// Stable playlist (or other) id — required for `.playlist` rows.
        var id: String?

        init(
            title: String,
            subtitle: String? = nil,
            hasImage: Bool = false,
            accessory: String? = nil,
            imageRowTitles: [String]? = nil,
            role: ItemRole = .message,
            id: String? = nil
        ) {
            self.title = title
            self.subtitle = subtitle
            self.hasImage = hasImage
            self.accessory = accessory
            self.imageRowTitles = imageRowTitles
            self.role = role
            self.id = id
        }

        var isImageRow: Bool { imageRowTitles != nil || role == .imageRow }
    }

    struct PlaylistRef: Sendable, Equatable {
        var id: String
        var title: String
    }

    struct TemplateSpec: Sendable, Equatable {
        var title: String
        var tabTitle: String?
        var sections: [SectionSpec]
        var nowPlayingButtons: [String]?

        var totalItems: Int { sections.reduce(0) { $0 + $1.items.count } }
    }

    /// Inputs for the shared Home blueprint (also used by XCTest fixtures).
    struct HomeInput: Sendable, Equatable {
        var serverError: Bool
        var recentTitles: [String]
        var frequentTitles: [String]
        var playlistTitles: [String]
        var mixTitles: [String]
        var vibeTitles: [String]

        static let empty = HomeInput(
            serverError: false,
            recentTitles: [], frequentTitles: [], playlistTitles: [],
            mixTitles: [], vibeTitles: [])
    }

    struct LibraryInput: Sendable, Equatable {
        var serverError: Bool
        var playlists: [PlaylistRef]
        var downloadedCount: Int
        /// Album titles for the Recently Added cover grid (Aura-style Library).
        var newestTitles: [String]

        init(
            serverError: Bool,
            playlists: [PlaylistRef],
            downloadedCount: Int,
            newestTitles: [String] = []
        ) {
            self.serverError = serverError
            self.playlists = playlists
            self.downloadedCount = downloadedCount
            self.newestTitles = newestTitles
        }
    }

    /// Clamp section/item counts to CarPlay maxima. Preserves leading sections
    /// (quick actions / errors) and trims trailing items first within a section.
    static func clamp(_ sections: [SectionSpec], limits: Limits) -> [SectionSpec] {
        guard !sections.isEmpty else { return sections }

        var remainingItems = limits.maxItems
        var result: [SectionSpec] = []

        for section in sections.prefix(limits.maxSections) {
            guard remainingItems > 0 else { break }
            let take = min(section.items.count, remainingItems)
            guard take > 0 else { continue }
            result.append(SectionSpec(
                header: section.header,
                items: Array(section.items.prefix(take))))
            remainingItems -= take
        }
        return result
    }

    /// Letter buckets for A–Z browse. Returns **full** sorted lists per letter
    /// (index + letter content page with in-place More… — nothing unreachable).
    static func letterBuckets<T>(
        _ values: [T],
        name: (T) -> String
    ) -> [(letter: String, items: [T])] {
        let grouped = Dictionary(grouping: values) { value -> String in
            let trimmed = name(value).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let first = trimmed.first else { return "#" }
            let upper = String(first).uppercased()
            if upper.first?.isLetter == true { return upper }
            return "#"
        }
        let order = grouped.keys.sorted { a, b in
            if a == "#" { return false }
            if b == "#" { return true }
            return a < b
        }
        return order.map { letter in
            let items = (grouped[letter] ?? []).sorted {
                name($0).localizedCaseInsensitiveCompare(name($1)) == .orderedAscending
            }
            return (letter, items)
        }
    }

    /// One page of a list (letter index or letter contents). More… / Previous
    /// must update the current template in place — never push another level.
    static func letterPage<T>(
        _ items: [T],
        offset: Int,
        pageSize: Int
    ) -> (page: [T], nextOffset: Int?, previousOffset: Int?, remaining: Int) {
        let size = max(1, pageSize)
        let start = max(0, offset)
        let page = Array(items.dropFirst(start).prefix(size))
        let next = start + page.count
        let previous: Int? = start > 0 ? max(0, start - size) : nil
        if next < items.count {
            return (page, next, previous, items.count - next)
        }
        return (page, nil, previous, 0)
    }

    /// What the scene delegate is about to put on the CarPlay stack.
    /// In-place More…/Previous and presented sheets are not push kinds.
    enum PushKind: String, Sendable, Equatable {
        case browse          // Artists / Albums / Top Rated / …
        case letter          // one letter’s contents
        case detail          // album / artist / playlist
        case nowPlaying
        case upNext          // Queue / podcast Up Next
        case queueEditor
        case search          // mirrored search / keyboard / results
    }

    /// Decision the scene delegate must honor for every push.
    enum PushDecision: String, Sendable, Equatable {
        case push
        case replaceTop
        case skip
    }

    /// Pure push policy used by `CarPlaySceneDelegate` and XCTest.
    /// - `nowPlaying` at the limit is **skipped** (system NP affordance still works).
    /// - Other kinds **replace the top** at the limit so Up Next / Artist↔Album fit.
    static func pushDecision(
        currentDepth: Int,
        kind: PushKind,
        maxDepth: Int = absoluteMaxDepth
    ) -> PushDecision {
        let depth = max(0, currentDepth)
        let limit = max(1, maxDepth)
        switch kind {
        case .nowPlaying:
            return depth < limit ? .push : .skip
        case .browse, .letter, .detail, .upNext, .queueEditor, .search:
            if depth < limit { return .push }
            if depth == limit { return .replaceTop }
            return .skip
        }
    }

    /// Walk a navigation sequence the way the delegate does (root tab = depth 1).
    /// Returns the final stack depth and each step’s decision.
    static func simulateNavigation(
        steps: [PushKind],
        rootDepth: Int = 1,
        maxDepth: Int = absoluteMaxDepth
    ) -> (depth: Int, decisions: [PushDecision]) {
        var depth = max(1, rootDepth)
        var decisions: [PushDecision] = []
        for kind in steps {
            let decision = pushDecision(
                currentDepth: depth, kind: kind, maxDepth: maxDepth)
            decisions.append(decision)
            switch decision {
            case .push:
                depth += 1
            case .replaceTop, .skip:
                break
            }
        }
        return (depth, decisions)
    }

    // MARK: - Rating action sheet (presented — never pushed)

    /// CarPlay action sheets allow 3 actions; walk high → mid → low for 1–5★ + Clear.
    enum RatingSheetLevel: String, Sendable, Equatable {
        case high
        case mid
        case low
    }

    enum RatingSheetAction: Sendable, Equatable {
        case setStars(Int)
        case clear
        case more(RatingSheetLevel)
    }

    static func ratingSheetActions(level: RatingSheetLevel) -> [RatingSheetAction] {
        switch level {
        case .high:
            return [.setStars(5), .setStars(4), .more(.mid)]
        case .mid:
            return [.setStars(3), .setStars(2), .more(.low)]
        case .low:
            // Always expose 1★ (Out of Rotation) and Clear — never swap them.
            return [.setStars(1), .clear]
        }
    }

    /// Every star value plus clear (0) reachable by walking the sheet tree.
    static func reachableRatings() -> Set<Int> {
        var seen: Set<Int> = []
        func walk(_ level: RatingSheetLevel) {
            for action in ratingSheetActions(level: level) {
                switch action {
                case .setStars(let n): seen.insert(n)
                case .clear: seen.insert(0)
                case .more(let next): walk(next)
                }
            }
        }
        walk(.high)
        return seen
    }

    // MARK: - Shared template blueprints (scene delegate + XCTest)

    /// Structure the CarPlay Home tab follows — Aura-inspired layout:
    /// thin quick actions, then **Made For You** / **Recently Played** /
    /// **Jump Back In** as section-headered cover rails (row text omitted so
    /// the header carries the name). Playlists live on Library, not Home.
    static func buildHomeSpec(
        _ input: HomeInput,
        tileCap: Int = homeImageRowTiles,
        albumGridCap: Int = homeAlbumGridTiles
    ) -> TemplateSpec {
        if input.serverError {
            return TemplateSpec(
                title: "Home",
                tabTitle: "Home",
                sections: [
                    SectionSpec(items: [
                        ItemSpec(title: "Can't reach your server",
                                 subtitle: "Check Wi‑Fi or your Navidrome URL",
                                 role: .message),
                        ItemSpec(title: "Retry", subtitle: "Try loading again",
                                 hasImage: true, role: .retry)
                    ])
                ])
        }

        var sections: [SectionSpec] = []
        let shelfCap = max(1, tileCap)
        let gridCap = max(1, albumGridCap)

        // Compact actions — Song Radio stays on Home; Shuffle All is on Library.
        sections.append(SectionSpec(items: [
            ItemSpec(title: "Song Radio", subtitle: "Instant Mix from what’s playing",
                     hasImage: true, role: .action)
        ]))

        var madeForYou: [ItemSpec] = []
        if !input.mixTitles.isEmpty {
            madeForYou.append(ItemSpec(
                title: "Made for you", hasImage: true,
                imageRowTitles: Array(input.mixTitles.prefix(shelfCap)),
                role: .imageRow))
        }
        if !input.vibeTitles.isEmpty {
            madeForYou.append(ItemSpec(
                title: "Vibe Tuner", hasImage: true,
                imageRowTitles: Array(input.vibeTitles.prefix(shelfCap)),
                role: .imageRow))
        }
        if !madeForYou.isEmpty {
            sections.append(SectionSpec(header: "Made For You", items: madeForYou))
        }

        if !input.recentTitles.isEmpty {
            sections.append(SectionSpec(header: "Recently Played", items: [
                ItemSpec(title: "Recently Played", hasImage: true,
                         imageRowTitles: Array(input.recentTitles.prefix(gridCap)),
                         role: .imageRow)
            ]))
        }
        if !input.frequentTitles.isEmpty {
            sections.append(SectionSpec(header: "Jump Back In", items: [
                ItemSpec(title: "Jump Back In", hasImage: true,
                         imageRowTitles: Array(input.frequentTitles.prefix(gridCap)),
                         role: .imageRow)
            ]))
        }

        let hasRails = sections.contains { section in
            section.items.contains { $0.isImageRow }
        }
        if !hasRails {
            return TemplateSpec(
                title: "Home",
                tabTitle: "Home",
                sections: [
                    SectionSpec(items: [
                        ItemSpec(title: "Nothing here yet",
                                 subtitle: "Play music on your iPhone to fill Home",
                                 role: .message)
                    ])
                ])
        }
        return TemplateSpec(title: "Home", tabTitle: "Home", sections: sections)
    }

    /// Library: Shuffle + browse shortcuts, then **Recently Added** cover grid,
    /// then playlists — mirrors Aura’s Library-first shuffle / newest albums feel.
    static func buildLibrarySpec(_ input: LibraryInput, playlistCap: Int) -> TemplateSpec {
        if input.serverError {
            return TemplateSpec(
                title: "Your Library",
                tabTitle: "Your Library",
                sections: [
                    SectionSpec(items: [
                        ItemSpec(title: "Can't reach your server",
                                 subtitle: "Check Wi‑Fi or your Navidrome URL",
                                 role: .message),
                        ItemSpec(title: "Retry", hasImage: true, role: .retry)
                    ])
                ])
        }
        let actions = [
            ItemSpec(title: "Shuffle All", subtitle: "Random from your library",
                     hasImage: true, role: .shuffleLibrary),
            ItemSpec(
                title: "Downloaded",
                subtitle: input.downloadedCount == 0
                    ? "Offline music" : "\(input.downloadedCount) songs",
                hasImage: true, accessory: "disclosure",
                role: .browseDownloaded),
            ItemSpec(title: "Artists", subtitle: "Browse your artists",
                     hasImage: true, accessory: "disclosure",
                     role: .browseArtists),
            ItemSpec(title: "Albums", subtitle: "A–Z by album name",
                     hasImage: true, accessory: "disclosure",
                     role: .browseAlbums),
            ItemSpec(title: "Top Rated", subtitle: "5★, 4★ & up, top albums",
                     hasImage: true, accessory: "disclosure",
                     role: .browseTopRated),
            ItemSpec(title: "Smart Playlists", subtitle: "Rule-based auto playlists",
                     hasImage: true, accessory: "disclosure",
                     role: .browseSmartPlaylists),
            ItemSpec(title: "Genres", subtitle: "Browse by genre",
                     hasImage: true, accessory: "disclosure",
                     role: .browseGenres)
        ]
        var sections: [SectionSpec] = [
            SectionSpec(header: "Browse", items: actions)
        ]
        let newestCap = max(1, libraryNewestTiles)
        if !input.newestTitles.isEmpty {
            sections.append(SectionSpec(header: "Recently Added", items: [
                ItemSpec(
                    title: "Recently Added", hasImage: true,
                    imageRowTitles: Array(input.newestTitles.prefix(newestCap)),
                    role: .recentlyAdded)
            ]))
        }
        let playlists = Array(input.playlists.prefix(max(0, playlistCap))).map {
            ItemSpec(
                title: $0.title, hasImage: true, accessory: "disclosure",
                role: .playlist, id: $0.id)
        }
        sections.append(SectionSpec(header: "Playlists", items: playlists.isEmpty
                                    ? [ItemSpec(title: "No playlists",
                                                subtitle: "Create one on your iPhone",
                                                role: .emptyPlaylists)]
                                    : playlists))
        return TemplateSpec(
            title: "Your Library",
            tabTitle: "Your Library",
            sections: sections)
    }

    /// Spotify-style Search landing: keyboard search up top, optional Recent,
    /// then browse shortcuts. Siri lives on the system assistant cell (not a
    /// custom row). The letter-pad workaround is gone.
    static func buildSearchLandingSpec(recentTitles: [String] = []) -> TemplateSpec {
        var sections: [SectionSpec] = [
            SectionSpec(items: [
                ItemSpec(
                    title: "Search",
                    subtitle: "Type, or tap the mic for voice-to-text",
                    hasImage: true,
                    role: .action,
                    id: "search")
            ])
        ]
        let recents = Array(recentTitles.prefix(8)).map {
            ItemSpec(title: $0, hasImage: true, role: .action, id: "recent")
        }
        if !recents.isEmpty {
            sections.append(SectionSpec(header: "Recent", items: recents))
        }
        sections.append(SectionSpec(header: "Browse", items: [
            ItemSpec(title: "Artists", subtitle: "Browse your artists",
                     hasImage: true, accessory: "disclosure", role: .browseArtists),
            ItemSpec(title: "Albums", subtitle: "A–Z by album name",
                     hasImage: true, accessory: "disclosure", role: .browseAlbums),
            ItemSpec(title: "Genres", subtitle: "Browse by genre",
                     hasImage: true, accessory: "disclosure", role: .browseGenres)
        ]))
        return TemplateSpec(title: "Search", tabTitle: "Search", sections: sections)
    }

    /// - Important: Prefer `buildSearchLandingSpec`. Kept as a thin alias so
    /// older call sites / dumps keep compiling during the redesign.
    static func buildSearchChooserSpec() -> TemplateSpec {
        buildSearchLandingSpec()
    }

    // MARK: - Fixture trees (XCTest)

    static func fixtureHome(online: Bool, empty: Bool, serverError: Bool) -> TemplateSpec {
        if serverError || !online {
            return buildHomeSpec(HomeInput(
                serverError: true,
                recentTitles: [], frequentTitles: [], playlistTitles: [],
                mixTitles: [], vibeTitles: []))
        }
        if empty {
            return buildHomeSpec(.empty)
        }
        return buildHomeSpec(HomeInput(
            serverError: false,
            recentTitles: ["Song A", "Album B", "Mix C", "Playlist D"],
            frequentTitles: ["Album 1", "Album 2", "Album 3"],
            playlistTitles: ["Gym", "Focus", "Road Trip"],
            mixTitles: ["Daily Mix 1", "Daily Mix 2", "Daily Mix 3"],
            vibeTitles: ["Hype", "Chill", "Feel-Good", "Focus"]))
    }

    static func fixtureLibrary(serverError: Bool, playlistCount: Int) -> TemplateSpec {
        buildLibrarySpec(
            LibraryInput(
                serverError: serverError,
                playlists: (0..<playlistCount).map {
                    PlaylistRef(id: "pl-\($0)", title: "Playlist \($0)")
                },
                downloadedCount: 12),
            playlistCap: libraryBrowseCap)
    }

    static func fixtureSearchChooser() -> TemplateSpec { buildSearchLandingSpec() }

    static func fixtureNowPlayingMusicButtons() -> [String] {
        ["Rate", "Radio", "Shuffle", "Repeat", "Autoplay"]
    }

    static func fixtureNowPlayingPodcastButtons() -> [String] {
        ["Back 15", "Forward 30", "Speed"]
    }

    /// Max navigation depth for common paths (root tab counts as 1).
    static func depth(for path: [String]) -> Int { path.count }

    static func assertWithinDepth(_ path: [String]) -> Bool {
        depth(for: path) <= absoluteMaxDepth
    }

    /// Text dump used by XCTest / DEBUG (no CarPlay framework required).
    static func dumpSpec(_ spec: TemplateSpec, limits: Limits) -> String {
        let clamped = clamp(spec.sections, limits: limits)
        var lines: [String] = []
        lines.append("tab=\(spec.tabTitle ?? spec.title) title=\(spec.title)")
        lines.append(
            "sections=\(clamped.count)/\(limits.maxSections) items=\(clamped.reduce(0) { $0 + $1.items.count })/\(limits.maxItems)")
        for (si, section) in clamped.enumerated() {
            lines.append("  section[\(si)] header=\(section.header ?? "nil") items=\(section.items.count)")
            for (ii, item) in section.items.enumerated() {
                var row = "    [\(ii)] \"\(item.title)\""
                if let sub = item.subtitle { row += " — \"\(sub)\"" }
                row += " role=\(item.role.rawValue)"
                if let id = item.id { row += " id=\(id)" }
                row += " img=\(item.hasImage ? "y" : "n")"
                if let acc = item.accessory { row += " accessory=\(acc)" }
                if let tiles = item.imageRowTitles {
                    row += " tiles=[\(tiles.joined(separator: ", "))]"
                }
                lines.append(row)
            }
        }
        if let np = spec.nowPlayingButtons {
            lines.append("  nowPlayingButtons: \(np.joined(separator: ", "))")
        }
        return lines.joined(separator: "\n")
    }
}
