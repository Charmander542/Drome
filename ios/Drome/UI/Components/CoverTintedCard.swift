#if os(iOS) || os(macOS)
import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// The main button on a cover card: Play, Resume, Pause, Listen…
struct CoverCardAction {
    var title: String
    var systemImage: String
    /// A spinner replaces the icon (a book still loading its parts).
    var isBusy = false
    /// VoiceOver label when the title alone needs context ("Resume Dune").
    var accessibilityLabel: String?
    var perform: () -> Void
}

/// Full-width card in the spirit of Spotify's "Audiobooks for you": the
/// surface is a deep, muted wash of the cover's own colour (PageTint), with
/// the cover on the left, a bold title and meta line, an optional progress
/// bar and two-line description, then a dark pill for the main action, small
/// round buttons on the right and a "…" menu in the corner.
///
/// The colour starts at `DromeTheme.elevated` and crossfades in once the
/// cover's colour is known. PageTint caches it by `cacheKey`, so a cover seen
/// before (an album page, an earlier visit) paints in colour on the first frame.
struct CoverTintedCard<MenuItems: View, Trailing: View>: View {
    let title: String
    var meta: String?
    var description: String?
    /// Two placeholder lines while a description is on its way, so the card
    /// keeps its height when the text lands.
    var isDescriptionLoading: Bool
    let coverURL: URL?
    /// Shared with PageTint (album pages use the cover art id).
    let cacheKey: String
    var placeholderSymbol: String
    /// 0…1 listened; nil hides the bar.
    var progress: Double?
    /// Beside the bar, e.g. "2 hr 3 min left".
    var progressNote: String?
    let primary: CoverCardAction
    /// Tapping the cover, title or description. nil makes them plain text.
    var onOpen: (() -> Void)?
    var openHint: String?
    private let menuItems: () -> MenuItems
    private let trailing: () -> Trailing

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var loadedTint: LoadedTint?

    init(
        title: String,
        meta: String? = nil,
        description: String? = nil,
        isDescriptionLoading: Bool = false,
        coverURL: URL?,
        cacheKey: String,
        placeholderSymbol: String = "music.note",
        progress: Double? = nil,
        progressNote: String? = nil,
        primary: CoverCardAction,
        onOpen: (() -> Void)? = nil,
        openHint: String? = nil,
        @ViewBuilder menuItems: @escaping () -> MenuItems,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.meta = meta
        self.description = description
        self.isDescriptionLoading = isDescriptionLoading
        self.coverURL = coverURL
        self.cacheKey = cacheKey
        self.placeholderSymbol = placeholderSymbol
        self.progress = progress
        self.progressNote = progressNote
        self.primary = primary
        self.onOpen = onOpen
        self.openHint = openHint
        self.menuItems = menuItems
        self.trailing = trailing
    }

    /// Accessibility sizes stack the cover above the text and the pill above
    /// the round buttons, so nothing gets squeezed into a narrow column.
    private var isLarge: Bool { dynamicTypeSize.isAccessibilitySize }
    private var hasMenu: Bool { MenuItems.self != EmptyView.self }

    var body: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            header
            actionRow
        }
        .padding(DromeTheme.Space.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { surface }
        .overlay(alignment: .topTrailing) {
            if hasMenu { menuButton }
        }
        .task(id: cacheKey) { await loadTint() }
    }

    // MARK: Header

    @ViewBuilder
    private var header: some View {
        if let onOpen {
            Button(action: onOpen) {
                headerContent.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(openHint ?? "")
        } else {
            headerContent.accessibilityElement(children: .combine)
        }
    }

    private var headerContent: some View {
        let layout = isLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: DromeTheme.Space.md))
            : AnyLayout(HStackLayout(alignment: .top, spacing: DromeTheme.Space.md + 2))
        return VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            layout {
                cover
                titleBlock
            }
            descriptionBlock
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.easeOut(duration: 0.2), value: description != nil)
    }

    private var cover: some View {
        let side: CGFloat = isLarge ? 128 : 100
        return RemoteImage(url: coverURL, placeholderSymbol: placeholderSymbol, holdImageWhileLoading: true)
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
            .shadow(color: .black.opacity(0.3), radius: 10, y: 5)
            .accessibilityHidden(true)
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.xs) {
            Text(title)
                .font(.system(.title3, design: .default).weight(.bold))
                .foregroundStyle(.white)
                .lineLimit(isLarge ? 6 : 3)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                // Keeps the title out from under the "…" button in the corner.
                .padding(.trailing, hasMenu && !isLarge ? 28 : 0)
            if let meta, !meta.isEmpty {
                Text(meta)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white.opacity(0.74))
                    .lineLimit(isLarge ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let progress {
                progressRow(progress)
                    .padding(.top, DromeTheme.Space.xs)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func progressRow(_ fraction: Double) -> some View {
        HStack(spacing: DromeTheme.Space.sm) {
            // White reads on every tint; the accent can clash with the cover's colour.
            ProgressCapsule(fraction: fraction, tint: .white)
                .frame(width: 72, height: 4)
            if let progressNote {
                Text(progressNote)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.86))
                    .lineLimit(isLarge ? nil : 1)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var descriptionBlock: some View {
        if let description, !description.isEmpty {
            Text(description)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.72))
                .lineLimit(isLarge ? 6 : 2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .transition(.opacity)
        } else if isDescriptionLoading {
            Text(verbatim: Self.placeholderText)
                .font(.subheadline)
                .lineLimit(2, reservesSpace: true)
                .foregroundStyle(.white.opacity(0.3))
                .redacted(reason: .placeholder)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(true)
        }
    }

    private static var placeholderText: String {
        String(repeating: "A short description of this title is loading. ", count: 3)
    }

    // MARK: Actions

    private var actionRow: some View {
        let layout = isLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: DromeTheme.Space.md))
            : AnyLayout(HStackLayout(alignment: .center, spacing: DromeTheme.Space.sm))
        return layout {
            primaryButton
            if !isLarge { Spacer(minLength: DromeTheme.Space.sm) }
            HStack(spacing: DromeTheme.Space.xs) {
                trailing()
            }
            .foregroundStyle(.white)
        }
    }

    /// Dark see-through pill, like the screenshot's "Preview audiobook".
    private var primaryButton: some View {
        Button(action: primary.perform) {
            HStack(spacing: 6) {
                if primary.isBusy {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                } else {
                    Image(systemName: primary.systemImage)
                        .font(.subheadline.weight(.bold))
                }
                Text(primary.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(isLarge ? 3 : 1)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, DromeTheme.Space.lg)
            .padding(.vertical, 10)
            .frame(minHeight: 40)
            .background(Capsule().fill(Color.black.opacity(0.28)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(primary.isBusy)
        .accessibilityLabel(primary.accessibilityLabel ?? primary.title)
    }

    private var menuButton: some View {
        Menu {
            menuItems()
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.bold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("More options for \(title)")
        .padding(.top, DromeTheme.Space.xs)
        .padding(.trailing, DromeTheme.Space.xs)
    }

    // MARK: Surface

    private var surface: some View {
        let shape = RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous)
        let tint = currentTint
        return ZStack {
            DromeTheme.elevated
            if let tint {
                Color(uiColor: tint)
                    .transition(.opacity)
            }
            // Light at the top corner, a little darker at the bottom, so the
            // colour reads as a raised surface rather than a flat swatch.
            LinearGradient(
                colors: [Color.white.opacity(0.09), Color.white.opacity(0), Color.black.opacity(0.2)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing)
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.white.opacity(0.07), lineWidth: 1))
        .animation(DromeTheme.Motion.colorCrossfade, value: tint)
    }

    private struct LoadedTint {
        let key: String
        let color: UIColor
    }

    private var currentTint: UIColor? {
        if let loadedTint, loadedTint.key == cacheKey { return loadedTint.color }
        return cacheKey.isEmpty ? nil : PageTint.cached(for: cacheKey)
    }

    /// PageTint reads the cover RemoteImage is already fetching (one shared
    /// download) and works out the colour off the main thread.
    private func loadTint() async {
        guard !cacheKey.isEmpty, coverURL != nil, PageTint.cached(for: cacheKey) == nil else { return }
        let key = cacheKey
        if let color = await PageTint.load(url: coverURL, key: key), !Task.isCancelled {
            loadedTint = LoadedTint(key: key, color: color)
        }
    }
}

/// A round icon button for a cover card's trailing slot (download, add…):
/// the symbol's own circle in white, like the "+" on Spotify's cards.
struct CoverCardIconButton: View {
    let systemImage: String
    let accessibilityLabel: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.title2)
                .foregroundStyle(.white.opacity(0.92))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }
}
#endif
