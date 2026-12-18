#if os(iOS) || os(macOS)
import SwiftUI

/// Song lists on an iPad or Mac page read as Aura's Mac song table: Title,
/// Artist, Album, Rating and Time in columns under a header, with every
/// song's stars in reach instead of a badge by the title. Layout after
/// Aura's `MacSongTable` / `MacStars` (adrbn/aura, GPL-3.0); the rows stay
/// Boop's `SongRow`, so swipes, menus, badges and reordering carry on.
///
/// The page measures itself once (`wideSongColumns(showsAlbum:)`) and every
/// row reads the result, so the columns line up and drop out together as
/// the window narrows: Album first, then Artist (back under the title).
enum WideSongColumns: Int, Comparable {
    /// Phone layout (also accessibility text sizes).
    case off
    /// Title over artist, then Rating and Time.
    case compact
    case artist
    /// Artist and Album.
    case full

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    static let artistWidth: CGFloat = 190
    static let albumWidth: CGFloat = 200
    static let ratingWidth: CGFloat = 82
    static let timeWidth: CGFloat = 46
    /// The row's "…" button.
    static let moreWidth: CGFloat = 46

    static func fitting(width: CGFloat, showsAlbum: Bool) -> WideSongColumns {
        if showsAlbum, width >= 1020 { return .full }
        if width >= 780 { return .artist }
        return .compact
    }
}

extension EnvironmentValues {
    @Entry var wideSongColumns: WideSongColumns = .off
}

private struct WideSongColumnsMeasure: ViewModifier {
    var showsAlbum: Bool
    @Environment(\.isWideLayout) private var isWideLayout
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        let columns: WideSongColumns = isWideLayout && !dynamicTypeSize.isAccessibilitySize && width > 0
            ? .fitting(width: width, showsAlbum: showsAlbum)
            : .off
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .environment(\.wideSongColumns, columns)
    }
}

extension View {
    /// Lays this page's song rows out in columns on an iPad or Mac page.
    func wideSongColumns(showsAlbum: Bool) -> some View {
        modifier(WideSongColumnsMeasure(showsAlbum: showsAlbum))
    }
}

/// The column titles over the songs, lined up with `SongRow`'s columns.
struct WideSongColumnsHeader: View {
    /// Track numbers (album) rather than covers down the leading edge.
    var numbered: Bool
    var showsAlbum: Bool
    @Environment(\.wideSongColumns) private var columns

    var body: some View {
        if columns != .off {
            HStack(spacing: 12) {
                Text(numbered ? "#" : "")
                    .frame(width: numbered ? 22 : 48, alignment: numbered ? .trailing : .leading)
                Text("Title")
                    .frame(maxWidth: .infinity, alignment: .leading)
                if columns >= .artist {
                    Text("Artist").frame(width: WideSongColumns.artistWidth, alignment: .leading)
                }
                if columns == .full, showsAlbum {
                    Text("Album").frame(width: WideSongColumns.albumWidth, alignment: .leading)
                }
                HStack(spacing: 2) {
                    Text("Rating").frame(width: WideSongColumns.ratingWidth, alignment: .leading)
                    Text("Time").frame(width: WideSongColumns.timeWidth, alignment: .trailing)
                    Color.clear.frame(width: WideSongColumns.moreWidth, height: 1)
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(DromeTheme.muted)
            .padding(.bottom, 4)
            .overlay(alignment: .bottom) {
                Rectangle().fill(DromeTheme.divider).frame(height: 1)
            }
            .accessibilityHidden(true)
        }
    }
}

/// A song's five stars: click one to rate, click the one already set to
/// clear. Unrated stars show on hover on the Mac (Aura's `MacStars`); the
/// iPad, often without a pointer, keeps them faintly visible.
struct WideRowStars: View {
    let rating: Int
    var onRate: (Int) -> Void
    @State private var hovering = false

    private var clamped: Int { min(5, max(0, rating)) }

    private var restingOpacity: Double {
        #if os(macOS)
        return 0
        #else
        return 0.28
        #endif
    }

    var body: some View {
        HStack(spacing: 1) {
            ForEach(1...5, id: \.self) { star in
                Button {
                    onRate(star == clamped ? 0 : star)
                } label: {
                    Image(systemName: star <= clamped ? "star.fill" : "star")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(star <= clamped ? RatingStyle.color(for: clamped) : DromeTheme.muted)
                        .opacity(star <= clamped || hovering ? 1 : restingOpacity)
                        .frame(width: 15, height: 28)
                        .contentShape(Rectangle())
                }
                // Borderless so the List doesn't take the tap for the row.
                .buttonStyle(.borderless)
            }
        }
        .frame(width: WideSongColumns.ratingWidth, alignment: .leading)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Rating")
        .accessibilityValue(clamped == 0 ? "Unrated" : "\(clamped) of 5 stars")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onRate(min(5, clamped + 1))
            case .decrement: onRate(max(0, clamped - 1))
            @unknown default: break
            }
        }
    }
}
#endif
