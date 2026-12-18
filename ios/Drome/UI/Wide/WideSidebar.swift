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
        VStack(spacing: 0) {
            header
            // Rows are buttons with Boop's own highlight rather than List
            // selection, whose system tint ignored the accent (and on the Mac
            // drew nothing over the dark sidebar).
            List {
                ForEach(WideSection.main) { row($0) }
                Section {
                    ForEach(libraryRows) { row($0) }
                } header: {
                    sectionHeader("Library")
                }
                Section {
                    ForEach(listenRows) { row($0) }
                } header: {
                    sectionHeader("Listen")
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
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
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 8)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(DromeTheme.muted)
    }

    private func row(_ item: WideSection) -> some View {
        let isSelected = item == selected
        return Button { select(item) } label: {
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
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 1, leading: 8, bottom: 1, trailing: 8))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("boop.sidebar.\(item.rawValue)")
    }
}
