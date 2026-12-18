import SwiftUI

/// The places Boop's sidebar opens on iPad and Mac. A window has room to show
/// a section and its pages at once, so the phone's tabs and their segmented
/// filters (Library's Playlists / Artists / …, Listen's Podcasts / Books / …)
/// become sidebar rows here. Layout after Aura's Mac sidebar (adrbn/aura,
/// GPL-3.0); the sections and pages are Boop's.
enum WideSection: String, Hashable, CaseIterable, Identifiable {
    case home, search
    case playlists, artists, albums, songs, genres, topRated, downloads, wishlist
    case podcasts, books, meditate, radio, concerts, arcade
    case settings

    var id: String { rawValue }

    static let main: [WideSection] = [.home, .search]
    static let library: [WideSection] = [
        .playlists, .artists, .albums, .songs, .genres, .topRated, .downloads, .wishlist,
    ]
    static let listen: [WideSection] = [.podcasts, .books, .meditate, .radio, .concerts, .arcade]

    var title: String {
        switch self {
        case .home: return "Home"
        case .search: return "Search"
        case .playlists: return "Playlists"
        case .artists: return "Artists"
        case .albums: return "Albums"
        case .songs: return "Songs"
        case .genres: return "Genres"
        case .topRated: return "Top Rated"
        case .downloads: return "Downloads"
        case .wishlist: return "Wishlist"
        case .podcasts: return "Podcasts"
        case .books: return "Books"
        case .meditate: return "Meditate"
        case .radio: return "Radio"
        case .concerts: return "Concerts"
        case .arcade: return "Arcade"
        case .settings: return "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .home: return "house.fill"
        case .search: return "magnifyingglass"
        case .playlists: return "music.note.list"
        case .artists: return "music.mic"
        case .albums: return "square.stack.fill"
        case .songs: return "music.note"
        case .genres: return "guitars.fill"
        case .topRated: return "star.fill"
        case .downloads: return "arrow.down.circle.fill"
        case .wishlist: return "sparkles"
        case .podcasts: return "mic.fill"
        case .books: return "book.closed.fill"
        case .meditate: return "leaf.fill"
        case .radio: return "dot.radiowaves.left.and.right"
        case .concerts: return "ticket.fill"
        case .arcade: return "gamecontroller.fill"
        case .settings: return "gearshape.fill"
        }
    }

    /// The Library filter this row stands for, if it is one of them.
    var libraryFilter: LibraryFilter? {
        switch self {
        case .playlists: return .playlists
        case .artists: return .artists
        case .albums: return .albums
        case .songs: return .songs
        case .genres: return .genres
        default: return nil
        }
    }

    /// The Listen section this row stands for, if it is one of them.
    var listenSection: ListenView.Section? {
        switch self {
        case .podcasts: return .podcasts
        case .books: return .books
        case .meditate: return .meditate
        case .radio: return .radio
        case .concerts: return .concerts
        case .arcade: return .arcade
        default: return nil
        }
    }

    init?(listen section: ListenView.Section) {
        guard let match = Self.listen.first(where: { $0.listenSection == section }) else { return nil }
        self = match
    }

    /// The phone tab this section lives under, so the shared router's tab
    /// changes (deep links, Siri, CarPlay) land on the right row.
    var phoneTab: AppNavigationRouter.Tab {
        switch self {
        case .home, .settings: return .home
        case .search: return .search
        case .playlists, .artists, .albums, .songs, .genres, .topRated, .downloads, .wishlist: return .library
        case .podcasts, .books, .meditate, .radio, .concerts, .arcade: return .podcasts
        }
    }

    /// Drawn over the page on the Mac, whose window shows no title (as
    /// Aura's doesn't). Nil for pages that head themselves: Home's tuner,
    /// Search, Downloads, Settings and the Listen pages.
    var macPageTitle: String? {
        switch self {
        case .playlists, .artists, .albums, .songs, .genres, .topRated, .wishlist: return title
        default: return nil
        }
    }

    /// Keyboard shortcut digit (⌘1 … ⌘9) for the first sections.
    var shortcutDigit: Character? {
        switch self {
        case .home: return "1"
        case .search: return "2"
        case .playlists: return "3"
        case .artists: return "4"
        case .albums: return "5"
        case .songs: return "6"
        case .podcasts: return "7"
        case .radio: return "8"
        case .arcade: return "9"
        default: return nil
        }
    }
}

/// Boop's mark: the launch logo's six pills on one centre line, as a shape so
/// the sidebar header, the Mac menu bar and the About box can draw it at any
/// size. Measurements from `LaunchSplashView.bars` (220pt launch image).
struct BoopMark: Shape {
    static let bars: [(x: CGFloat, width: CGFloat, height: CGFloat)] = [
        (58.87, 20.53, 35.52),
        (81.39, 20.51, 20.49),
        (103.89, 20.46, 57.51),
        (126.41, 20.44, 73.87),
        (148.93, 20.52, 35.52),
        (166.25, 10.29, 10.21),
    ]
    static let inkMinX: CGFloat = 58.87 - 20.53 / 2
    static let inkMaxX: CGFloat = 166.25 + 10.29 / 2
    static let inkHeight: CGFloat = 73.87
    /// Width over height of the inked area, for frames that keep the shape true.
    static let aspectRatio: CGFloat = (inkMaxX - inkMinX) / inkHeight

    func path(in rect: CGRect) -> Path {
        let inkWidth = Self.inkMaxX - Self.inkMinX
        let scale = min(rect.width / inkWidth, rect.height / Self.inkHeight)
        let originX = rect.midX - inkWidth * scale / 2
        var path = Path()
        for bar in Self.bars {
            let width = bar.width * scale
            let height = bar.height * scale
            let x = originX + (bar.x - Self.inkMinX) * scale - width / 2
            let y = rect.midY - height / 2
            path.addRoundedRect(
                in: CGRect(x: x, y: y, width: width, height: height),
                cornerSize: CGSize(width: width / 2, height: width / 2),
                style: .continuous)
        }
        return path
    }
}

/// The mark beside the "boop" wordmark (Comfortaa Bold), for the sidebar header.
struct BoopWordmark: View {
    var size: CGFloat = 26
    @Environment(\.dromeAccent) private var accent

    var body: some View {
        HStack(alignment: .center, spacing: size * 0.32) {
            BoopMark()
                .fill(accent)
                .frame(width: size * 1.15 * BoopMark.aspectRatio, height: size * 1.15)
            Text("boop")
                .font(.custom("Comfortaa-Bold", fixedSize: size))
                .foregroundStyle(DromeTheme.ink)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Boop")
    }
}
