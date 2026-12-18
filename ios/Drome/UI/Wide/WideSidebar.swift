import SwiftUI

/// Boop's sidebar for iPad and Mac: the wordmark, Home and Search, then the
/// Library and Listen rows, with Settings at the foot. Its symbols wear the
/// accent, as the phone's tab bar does. After Aura's `MacSidebar`
/// (adrbn/aura, GPL-3.0).
struct WideSidebar: View {
    @Binding var selection: WideSection?
    /// The row already showing, clicked again: back to its top, as a tab
    /// tapped twice on the phone.
    var reselect: () -> Void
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
            List(selection: $selection) {
                ForEach(WideSection.main) { row($0) }
                Section("Library") {
                    ForEach(libraryRows) { row($0) }
                }
                Section("Listen") {
                    ForEach(listenRows) { row($0) }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            List(selection: $selection) {
                row(.settings)
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .scrollDisabled(true)
            .frame(height: 52)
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

    private func row(_ item: WideSection) -> some View {
        Label {
            Text(item.title)
                .foregroundStyle(DromeTheme.ink)
        } icon: {
            Image(systemName: item.symbol)
                .foregroundStyle(accent)
        }
        .font(.body.weight(.medium))
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .tag(Optional(item))
        .simultaneousGesture(TapGesture().onEnded {
            if selection == item { reselect() }
        })
        .accessibilityIdentifier("boop.sidebar.\(item.rawValue)")
    }
}
