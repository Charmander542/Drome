import SwiftUI

/// Boop's sidebar for iPad and Mac: the wordmark, Home and Search, then the
/// Library and Listen rows, with Settings at the foot. Its symbols wear the
/// accent, as the phone's tab bar does. After Aura's `MacSidebar`
/// (adrbn/aura, GPL-3.0).
struct WideSidebar: View {
    /// The row showing in the detail column.
    var selected: WideSection
    /// Opens a row; the row already showing goes back to its top, as a tab
    /// tapped twice does on the phone.
    var select: (WideSection) -> Void
    @EnvironmentObject private var session: AppSession
    @Environment(\.dromeAccent) private var accent

    /// Books and the Wishlist come from the companion server, so their rows
    /// only show when one is set up.
    private var hasCompanion: Bool { session.account.wishlistURL != nil }

    private var libraryRows: [WideSection] {
        WideSection.library.filter { $0 != .wishlist || hasCompanion }
    }

    private var listenRows: [WideSection] {
        WideSection.listen.filter { $0 != .books || hasCompanion }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            // A plain stack rather than a List: Boop's own highlight on the
            // open row (List selection drew none over the dark sidebar on the
            // Mac and ignored the accent), and Settings at the foot lines up
            // with the rows above it.
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(WideSection.main) { row($0) }
                    sectionHeader("Library")
                    ForEach(libraryRows) { row($0) }
                    sectionHeader("Listen")
                    ForEach(listenRows) { row($0) }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 12)
            }
            .scrollIndicators(.never)
            row(.settings)
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
        }
        .background(DromeTheme.background)
        .tint(accent)
        .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 300)
    }

    private var header: some View {
        HStack {
            BoopWordmark(size: 24)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(DromeTheme.muted)
            .padding(.horizontal, 10)
            .padding(.top, 18)
            .padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }

    private func row(_ item: WideSection) -> some View {
        WideSidebarRow(item: item, isSelected: item == selected, accent: accent) {
            select(item)
        }
    }
}

/// One sidebar row: the open one wears the accent; under the pointer (Mac,
/// or an iPad with a trackpad) the others get a faint wash, as a native
/// sidebar's rows do.
private struct WideSidebarRow: View {
    let item: WideSection
    let isSelected: Bool
    let accent: Color
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Label {
                Text(item.title)
                    .foregroundStyle(isSelected ? accent : DromeTheme.ink)
            } icon: {
                Image(systemName: item.symbol)
                    .foregroundStyle(accent)
                    .frame(width: 22)
            }
            .font(.body.weight(isSelected ? .semibold : .medium))
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(accent.opacity(0.16))
                } else if hovering {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("boop.sidebar.\(item.rawValue)")
    }
}
