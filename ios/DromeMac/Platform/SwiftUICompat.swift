#if os(macOS)
import SwiftUI

// iPhone-only SwiftUI modifiers and placements the shared views use. On the
// Mac each maps to its closest AppKit-era equivalent, or does nothing where
// the Mac has no such thing (status bar, on-screen keyboard, title modes).
// Only APIs SwiftUI marks unavailable on macOS belong here; shimming one the
// Mac already has would make every call ambiguous.

// MARK: - Navigation bar

enum NavigationBarItem {
    enum TitleDisplayMode {
        case automatic, inline, large
    }
}

extension View {
    /// Mac windows have one title style.
    func navigationBarTitleDisplayMode(_ displayMode: NavigationBarItem.TitleDisplayMode) -> some View {
        self
    }
}

extension ToolbarItemPlacement {
    /// The leading edge of the window toolbar, where the back button sits.
    static var topBarLeading: ToolbarItemPlacement { .navigation }
    /// The trailing edge of the window toolbar.
    static var topBarTrailing: ToolbarItemPlacement { .primaryAction }
}

/// The iPhone's navigation bar. A Mac window keeps one toolbar on every page
/// (the sidebar toggle and the page's back button live there), so hiding,
/// tinting or recolouring "the navigation bar" leaves that toolbar alone
/// rather than making it come and go as you move between pages.
struct MacNavigationBarPlacement: Sendable {
    static let navigationBar = MacNavigationBarPlacement()
}

extension View {
    func toolbar(_ visibility: Visibility, for bar: MacNavigationBarPlacement) -> some View {
        self
    }

    func toolbarBackground<S: ShapeStyle>(_ style: S, for bar: MacNavigationBarPlacement) -> some View {
        self
    }

    func toolbarBackground(_ visibility: Visibility, for bar: MacNavigationBarPlacement) -> some View {
        self
    }

    func toolbarColorScheme(_ colorScheme: ColorScheme?, for bar: MacNavigationBarPlacement) -> some View {
        self
    }
}

// MARK: - Text input

struct TextInputAutocapitalization: Sendable {
    static let never = TextInputAutocapitalization()
    static let words = TextInputAutocapitalization()
    static let sentences = TextInputAutocapitalization()
    static let characters = TextInputAutocapitalization()
}

extension View {
    /// Mac keyboards type what you press.
    func textInputAutocapitalization(_ autocapitalization: TextInputAutocapitalization?) -> some View {
        self
    }

    /// There is no on-screen keyboard to pick.
    func keyboardType(_ type: UIKeyboardType) -> some View {
        self
    }

    /// No status bar on the Mac.
    func statusBarHidden(_ hidden: Bool = true) -> some View {
        self
    }
}

// MARK: - Presentation

extension View {
    /// A full-screen cover becomes a large sheet on the Mac.
    func fullScreenCover<Content: View>(
        isPresented: Binding<Bool>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        sheet(isPresented: isPresented, onDismiss: onDismiss) {
            content()
                .frame(minWidth: 760, idealWidth: 900, minHeight: 560, idealHeight: 680)
        }
    }

    func fullScreenCover<Item: Identifiable, Content: View>(
        item: Binding<Item?>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        sheet(item: item, onDismiss: onDismiss) { value in
            content(value)
                .frame(minWidth: 760, idealWidth: 900, minHeight: 560, idealHeight: 680)
        }
    }
}

// MARK: - Lists and search

extension ListStyle where Self == InsetListStyle {
    /// The Mac's closest list to the iPhone's grouped settings look.
    static var insetGrouped: InsetListStyle { InsetListStyle() }
}

extension View {
    /// Mac lists space their sections themselves.
    func listSectionSpacing(_ spacing: CGFloat) -> some View {
        self
    }
}

/// SearchFieldPlacement's own drawer modes are iPhone-only, so the Mac's
/// `navigationBarDrawer(displayMode:)` takes this instead.
enum MacNavigationBarDrawerDisplayMode {
    case automatic, always
}

extension SearchFieldPlacement {
    /// The iPhone's pull-down search field sits in the Mac window's toolbar.
    static var navigationBarDrawer: SearchFieldPlacement { .toolbar }

    static func navigationBarDrawer(displayMode: MacNavigationBarDrawerDisplayMode) -> SearchFieldPlacement {
        .toolbar
    }
}

// MARK: - Hover and container backgrounds

extension View {
    /// Mac pointers don't lift or highlight what they pass over, so there's
    /// no iPad-style hover effect to turn off.
    func hoverEffectDisabled(_ disabled: Bool = true) -> some View {
        self
    }
}

/// iOS's navigation-container background. A Mac window draws its own, so
/// clearing it (as the full players do) leaves the window alone.
struct MacNavigationContainerPlacement: Sendable {
    static let navigation = MacNavigationContainerPlacement()
}

extension View {
    func containerBackground<S: ShapeStyle>(_ style: S, for container: MacNavigationContainerPlacement) -> some View {
        self
    }
}
#endif
