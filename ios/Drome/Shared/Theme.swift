import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Listening Club design tokens. Existing `background` / `elevated` / `accent`
/// aliases stay so call sites keep compiling while components migrate.
enum DromeTheme {
    // MARK: - Surfaces

    static let background = Color(red: 0.05, green: 0.05, blue: 0.055)
    static let elevated = Color(red: 0.11, green: 0.11, blue: 0.12)
    static let elevated2 = Color(red: 0.16, green: 0.16, blue: 0.17)
    static var surface: Color { elevated }
    static var surfaceRaised: Color { elevated2 }

    /// App accent — defaults to warm amber; user can change it in Settings.
    /// Read on the main thread (any view body), this goes through an
    /// `@Observable` signal so SwiftUI redraws the view when the accent
    /// changes — screens already on screen (Home behind onboarding, or
    /// behind the Settings sheet) pick up the new colour right away.
    static var accent: Color {
        Thread.isMainThread ? AccentSignal.shared.color : AccentStore.cachedColor
    }
    static var accentWash: Color { accent.opacity(0.18) }
    static let ink = Color.white
    static let muted = Color(white: 0.62)
    static let divider = Color(white: 0.22)

    // MARK: - Type

    /// Display — slightly condensed geometric feel without a custom font file.
    static let titleFont = Font.system(.largeTitle, design: .default).weight(.bold)
    static let brandFont = Font.system(size: 28, weight: .heavy, design: .default)
    static let headlineFont = Font.system(.title2, design: .default).weight(.bold)
    static let sectionFont = Font.system(.title3, design: .default).weight(.semibold)
    static let rowTitle = Font.system(.body, design: .default).weight(.semibold)
    static let captionFont = Font.system(.caption, design: .default).weight(.medium)
    static let overlineFont = Font.system(.caption2, design: .default).weight(.bold)

    // MARK: - Space / radius

    enum Space {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        /// Gap between cards in a horizontal rail (Home / Podcasts).
        static let rail: CGFloat = 14
        static let lg: CGFloat = 16
        /// Vertical rhythm between Settings list sections / hub blocks.
        static let section: CGFloat = 20
        /// Vertical rhythm between Home scroll sections (Aura-like air).
        static let stack: CGFloat = 40
        /// Cover corner on Home shelves / Made for you (Aura uses 12).
        static let cover: CGFloat = 12
        static let xl: CGFloat = 24
        static let xxl: CGFloat = 32
        /// Standard screen / rail edge inset.
        static let screen: CGFloat = 16
    }

    enum Radius {
        static let sm: CGFloat = 6
        static let md: CGFloat = 12
        static let lg: CGFloat = 18
        static let xl: CGFloat = 22
        /// Large album / playlist hero covers on detail pages.
        static let hero: CGFloat = 10
        static let pill: CGFloat = 999
    }

    /// Shared List insets for song rows on album / playlist / mix detail.
    enum DetailInsets {
        static let songRow = EdgeInsets(
            top: Space.sm, leading: Space.screen,
            bottom: Space.sm, trailing: Space.screen)
        static let header = EdgeInsets(
            top: Space.md, leading: Space.screen,
            bottom: Space.sm, trailing: Space.screen)
        static let actions = EdgeInsets(
            top: Space.sm, leading: Space.screen,
            bottom: Space.sm, trailing: Space.screen)
    }

    // MARK: - Motion

    enum Motion {
        static let vibeBreathe = Animation.easeInOut(duration: 2.4).repeatForever(autoreverses: true)
        static let colorCrossfade = Animation.easeInOut(duration: 0.45)
        static let expand = Animation.spring(response: 0.38, dampingFraction: 0.84)
    }

    /// Contrast-safe text/icon color on a wash — picks black or white by
    /// whichever has the higher WCAG relative-luminance contrast (AA ≥ 4.5:1).
    static func contrastingInk(on wash: Color) -> Color {
        #if os(iOS) || os(macOS)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        #if os(macOS)
        // AppKit raises on non-RGB colours, so read it in sRGB.
        (NSColor(wash).usingColorSpace(.sRGB) ?? .white).getRed(&r, green: &g, blue: &b, alpha: &a)
        #else
        let ui = UIColor(wash)
        if !ui.getRed(&r, green: &g, blue: &b, alpha: &a) {
            // Fallback for grayscale / wide-gamut representations.
            var w: CGFloat = 0
            ui.getWhite(&w, alpha: &a)
            r = w; g = w; b = w
        }
        #endif
        let L = relativeLuminance(r: Double(r), g: Double(g), b: Double(b))
        // Contrast vs white (L=1) and black (L=0).
        let vsWhite = (1.05) / (L + 0.05)
        let vsBlack = (L + 0.05) / 0.05
        return vsBlack >= vsWhite ? Color.black : Color.white
        #else
        return .white
        #endif
    }

    /// WCAG 2.x relative luminance for sRGB channels in 0…1.
    static func relativeLuminance(r: Double, g: Double, b: Double) -> Double {
        func linearize(_ c: Double) -> Double {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
    }
}

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)
        let r, g, b: Double
        switch cleaned.count {
        case 6:
            r = Double((value >> 16) & 0xFF) / 255
            g = Double((value >> 8) & 0xFF) / 255
            b = Double(value & 0xFF) / 255
        default:
            r = 0.2; g = 0.2; b = 0.22
        }
        self.init(red: r, green: g, blue: b)
    }
}

/// Height reserved under scrollable tab content for the floating mini player.
private struct MiniPlayerClearanceKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var miniPlayerClearance: CGFloat {
        get { self[MiniPlayerClearanceKey.self] }
        set { self[MiniPlayerClearanceKey.self] = newValue }
    }
}

enum MiniPlayerMetrics {
    /// Art (48) + vertical padding (16) + outer gaps (~8) + slack.
    /// Used until the live mini player reports its measured height.
    static let clearanceHeight: CGFloat = 76
}

/// Live height of the floating mini player, including its outer padding.
struct MiniPlayerHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

extension View {
    func dromeScreen() -> some View {
        self
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DromeTheme.background.ignoresSafeArea())
            .preferredColorScheme(.dark)
    }

    /// Keeps scrollable content clear of the floating mini player. No-op when clearance is 0.
    /// Apply inside a `NavigationStack` so the UIKit inset probe can find the nav controller.
    ///
    /// At accessibility sizes this also sets a bottom `contentMargins` (iOS 17+;
    /// this app deploys on iOS 18) so lists can scroll the last row above the
    /// bar. The navigation safe-area inset alone does not. Default size leaves
    /// that margin at 0 so it does not stack on the measured mini-player inset.
    func dromeMiniPlayerClearance(_ height: CGFloat? = nil) -> some View {
        modifier(MiniPlayerClearanceModifier(overrideHeight: height))
    }

    /// Horizontal rails size to their content. A bottom scroll margin inherited
    /// from the tab stack would make each rail as tall as the mini player.
    func dromeIgnoreMiniPlayerScrollMargin() -> some View {
        contentMargins(.bottom, 0, for: .scrollContent)
    }

    /// Solid bar at accessibility sizes so large text doesn't scroll under the
    /// status bar and back button. The default size stays transparent.
    func dromeDetailNavigationBackdrop() -> some View {
        modifier(DetailNavigationBackdrop())
    }
}

private struct DetailNavigationBackdrop: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @ViewBuilder
    func body(content: Content) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            content
                .toolbarBackground(DromeTheme.background, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
        } else {
            content
                .toolbarBackground(.hidden, for: .navigationBar)
        }
    }
}

private struct MiniPlayerClearanceModifier: ViewModifier {
    var overrideHeight: CGFloat?
    @Environment(\.miniPlayerClearance) private var clearance
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        let amount = max(0, overrideHeight ?? clearance)
        // Same placement overrides an ancestor; a later edge does not clear
        // the others. Accessibility sizes only — at the default size `amount`
        // matches the navigation inset, and a second margin would open a gap.
        let scrollMargin = dynamicTypeSize.isAccessibilitySize ? amount : CGFloat(0)
        // MiniPlayerSafeAreaSync is a UIViewControllerRepresentable and only
        // exists on iOS. tvOS compiles this file and must not reference it.
        // contentMargins is iOS 17+ / tvOS 17+; both targets deploy on 18.
        #if os(iOS)
        content
            // `amount` is the mini player's measured height. Every page on
            // this stack, including pushes, reserves that much bottom space.
            .contentMargins(.bottom, scrollMargin, for: .scrollContent)
            .background {
                MiniPlayerSafeAreaSync(bottomInset: amount)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
        #else
        content
            .contentMargins(.bottom, scrollMargin, for: .scrollContent)
        #endif
    }
}

#if os(iOS)
/// Pushes `additionalSafeAreaInsets` onto the hosting navigation stack so every
/// pushed page (including destination `NavigationLink`s) clears the mini player.
private struct MiniPlayerSafeAreaSync: UIViewControllerRepresentable {
    var bottomInset: CGFloat

    func makeUIViewController(context: Context) -> Controller {
        Controller(bottomInset: bottomInset)
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.bottomInset = bottomInset
        DispatchQueue.main.async { controller.apply() }
    }

    final class Controller: UIViewController {
        var bottomInset: CGFloat
        private var observation: NSKeyValueObservation?
        private weak var observedNav: UINavigationController?

        init(bottomInset: CGFloat) {
            self.bottomInset = bottomInset
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            apply()
            startObserving()
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            apply()
            startObserving()
        }

        func apply() {
            guard let nav = nearestNavigationController() else { return }
            var insets = nav.additionalSafeAreaInsets
            guard abs(insets.bottom - bottomInset) > 0.5 else { return }
            insets.bottom = bottomInset
            nav.additionalSafeAreaInsets = insets
        }

        private func nearestNavigationController() -> UINavigationController? {
            if let nav = navigationController { return nav }
            var current: UIViewController? = parent
            while let page = current {
                if let nav = page as? UINavigationController { return nav }
                if let nav = page.navigationController { return nav }
                current = page.parent
            }
            // Walk up from our UIView — clearance used to sit outside the
            // NavigationStack and never found a controller, leaving rows under
            // the floating pill.
            var responder: UIResponder? = view.superview
            while let node = responder {
                if let vc = node as? UIViewController {
                    if let nav = vc as? UINavigationController { return nav }
                    if let nav = vc.navigationController { return nav }
                }
                responder = node.next
            }
            return nil
        }

        private func startObserving() {
            let nav = nearestNavigationController()
            guard observedNav !== nav else { return }
            observation?.invalidate()
            observedNav = nav
            observation = nav?.observe(\.viewControllers, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { self?.apply() }
            }
        }

        deinit {
            observation?.invalidate()
            // Don't clear insets here — another sync probe may still be active.
        }
    }
}
#endif

extension View {
    func confirmReplaceUserQueue(
        isPresented: Binding<Bool>,
        queueCount: Int,
        onClearAndPlay: @escaping () -> Void,
        onKeepAndPlay: @escaping () -> Void,
        onCancel: (() -> Void)? = nil
    ) -> some View {
        modifier(ConfirmReplaceUserQueueModifier(
            isPresented: isPresented,
            queueCount: queueCount,
            onClearAndPlay: onClearAndPlay,
            onKeepAndPlay: onKeepAndPlay,
            onCancel: onCancel))
    }
}

/// Default sizes keep the system confirmation dialog. Accessibility sizes use a
/// solid sheet: the system alert and confirmation dialog both clip the message
/// behind the buttons at AX5 and sit on a low-contrast surface.
private struct ConfirmReplaceUserQueueModifier: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var isPresented: Bool
    var queueCount: Int
    var onClearAndPlay: () -> Void
    var onKeepAndPlay: () -> Void
    var onCancel: (() -> Void)?

    private var message: String {
        if dynamicTypeSize.isAccessibilitySize {
            // The long sentence clips its last word ("now?") in the AX5 alert.
            return queueCount == 1
                ? "Clear the queued song, or keep it?"
                : "Clear \(queueCount) queued songs, or keep them?"
        }
        return queueCount == 1
            ? "You have 1 song queued. Clear it, or keep it and play this song now?"
            : "You have \(queueCount) songs queued. Clear them, or keep them and play this song now?"
    }

    /// Both presentations stay attached. Switching with `if` dropped the alert
    /// and left the clipped dialog on screen at AX5.
    private var dialogPresented: Binding<Bool> {
        Binding(
            get: { isPresented && !dynamicTypeSize.isAccessibilitySize },
            set: { newValue in
                if !newValue { isPresented = false }
            })
    }

    private var sheetPresented: Binding<Bool> {
        Binding(
            get: { isPresented && dynamicTypeSize.isAccessibilitySize },
            set: { newValue in
                if !newValue { isPresented = false }
            })
    }

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                "Replace queue?",
                isPresented: dialogPresented,
                titleVisibility: .visible
            ) {
                Button("Clear Queue & Play") { onClearAndPlay() }
                Button("Keep Queue & Play") { onKeepAndPlay() }
                Button("Cancel", role: .cancel) { onCancel?() }
            } message: {
                Text(message)
            }
            .sheet(isPresented: sheetPresented) {
                ReplaceQueuePrompt(
                    message: message,
                    onClear: {
                        isPresented = false
                        onClearAndPlay()
                    },
                    onKeep: {
                        isPresented = false
                        onKeepAndPlay()
                    },
                    onCancel: {
                        isPresented = false
                        onCancel?()
                    })
            }
    }
}

/// Scrollable replace-queue prompt. The message has no line limit and no fixed
/// height; the buttons follow it in the scroll so they cannot cover the copy.
private struct ReplaceQueuePrompt: View {
    var message: String
    var onClear: () -> Void
    var onKeep: () -> Void
    var onCancel: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(message)
                        .font(.body)
                        .foregroundStyle(Color.white)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    VStack(spacing: 12) {
                        promptButton("Clear Queue & Play", fill: DromeTheme.accent, action: onClear)
                        promptButton("Keep Queue & Play", fill: DromeTheme.elevated2, action: onKeep)
                        Button("Cancel", role: .cancel, action: onCancel)
                            .font(.headline)
                            .foregroundStyle(Color.white)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
                .padding(20)
            }
            .navigationTitle("Replace queue?")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(DromeTheme.elevated, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            #endif
            .background(DromeTheme.elevated)
        }
        .preferredColorScheme(.dark)
        #if os(iOS)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(DromeTheme.elevated)
        #endif
    }

    private func promptButton(
        _ title: String,
        fill: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.headline)
                .foregroundStyle(DromeTheme.contrastingInk(on: fill))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .padding(.horizontal, 12)
                .background(fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// Wraps a settings or shelf title at the caller’s font.
/// Up to three lines, broken on word boundaries, so a long title stays
/// the same size as the rows around it instead of truncating early.
struct AccessibilityFittingLabel: View {
    var text: String
    var font: Font
    var color: Color = .white

    var body: some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(3)
            .truncationMode(.tail)
            .multilineTextAlignment(.leading)
            .allowsTightening(true)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Reads a `@ScaledMetric` length after clamping Dynamic Type at AX2.
/// The mini player can't grow without bound; text and art share this cap.
struct AccessibilityCappedMetric<Content: View>: View {
    var base: CGFloat
    var relativeTo: Font.TextStyle
    var content: (CGFloat) -> Content

    init(
        base: CGFloat,
        relativeTo: Font.TextStyle = .body,
        @ViewBuilder content: @escaping (CGFloat) -> Content
    ) {
        self.base = base
        self.relativeTo = relativeTo
        self.content = content
    }

    var body: some View {
        AccessibilityCappedMetricInner(base: base, relativeTo: relativeTo, content: content)
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }
}

#if os(iOS) || os(macOS)
/// Toolbar Close control.
///
/// Medium-detent sheets scale their content by about 4%, so a 46pt box
/// measures at least 44pt on screen. The control is an xmark rather than the
/// word "Close": the nav-bar pill is a fixed width and truncates that word
/// to "Clo…" at xLarge and "Cl…" at xxLarge. VoiceOver still says "Close".
struct DromeSheetCloseButton: View {
    var action: () -> Void

    var body: some View {
        // A titled button stays in the accessibility tree. An image-only
        // plain button was missing there on the Queue sheet. iconOnly keeps
        // the xmark on screen; the title is what VoiceOver reads.
        Button("Close", systemImage: "xmark", action: action)
            .labelStyle(.iconOnly)
            .font(.system(size: 17, weight: .semibold))
            .frame(width: 46, height: 46)
            .contentShape(Rectangle())
            .buttonStyle(.borderless)
            .fixedSize()
            .foregroundStyle(.white)
            .accessibilityLabel("Close")
            .accessibilityAddTraits(.isButton)
    }
}
#endif

private struct AccessibilityCappedMetricInner<Content: View>: View {
    var base: CGFloat
    var relativeTo: Font.TextStyle
    var content: (CGFloat) -> Content
    @ScaledMetric private var scaled: CGFloat

    init(
        base: CGFloat,
        relativeTo: Font.TextStyle,
        content: @escaping (CGFloat) -> Content
    ) {
        self.base = base
        self.relativeTo = relativeTo
        self.content = content
        _scaled = ScaledMetric(wrappedValue: base, relativeTo: relativeTo)
    }

    var body: some View {
        content(scaled)
    }
}
