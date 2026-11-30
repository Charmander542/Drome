import SwiftUI

/// First-run walkthrough after sign-in. Device-style mocks show where
/// controls live — skip anytime.
struct OnboardingView: View {
    let userKey: String
    var onFinished: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var accentStore = AccentStore.shared
    @State private var page = 0
    @State private var searchFocus: OnboardingSearchFocus = .library
    @State private var searchCycleToken = 0
    /// One physical swipe → one advance.
    @State private var gestureLockUntil: Date = .distantPast
    /// Measured height of brand + title + caption + controls (excludes the phone mock).
    @State private var measuredCopyHeight: CGFloat = 180
    /// Full onboarding window height (not the pageChrome leftover). SE ≈ 667; 18 Pro ≈ 874.
    @State private var windowHeight: CGFloat = 800
    /// Bumped once per overcrowded page to flash the scroll indicator.
    @State private var scrollFlashToken = 0
    @State private var scrolledFlashPage: Int? = nil

    /// Grows with Dynamic Type so Large XXL captions aren’t clipped.
    @ScaledMetric(relativeTo: .body) private var captionBaseHeight: CGFloat = 72
    /// Stable title slot so pages don’t shift ~20pt when titles wrap differently.
    @ScaledMetric(relativeTo: .largeTitle) private var titleBaseHeight: CGFloat = 52

    private var accessibilityLayout: Bool { dynamicTypeSize.isAccessibilitySize }
    private var liveAccent: Color { accentStore.color }
    /// True phone-size short screen — never the page content GeometryReader.
    private var shortScreen: Bool { windowHeight < 700 }

    private let searchPageIndex = 2
    /// Final page — theme accent chooser after Keep Playing.
    private let accentPageIndex = 7

    private let pages: [OnboardingTourPage] = [
        OnboardingTourPage(
            title: "Your music, tuned to you",
            caption: "Daily Mixes and Vibe Tuner on Home — private listening that learns what you love.",
            accessibilityMockLabel: "Home screen preview with the DROME wordmark, Settings gear, Vibe Tuner near the top, and the tab bar at the bottom."),
        OnboardingTourPage(
            title: "Everything in reach",
            caption: "Jump between Home, Search, Your Library, and Podcasts from the tab bar.",
            accessibilityMockLabel: "Your Library preview. The Home, Search, Your Library, and Podcasts tabs are highlighted in the tab bar."),
        OnboardingTourPage(
            title: "Find it fast",
            caption: "Search your library, Spotify, or podcasts — then filter songs, albums, artists, or playlists.",
            accessibilityMockLabel: "Search screen. Use Library, Spotify, or Podcasts. In Library mode, the filter chips are All, Songs, Albums, Artists, and Playlists."),
        OnboardingTourPage(
            title: "Shape what plays next",
            caption: "High ratings feed your mixes; one or two stars quietly park a track in Out of Rotation.",
            accessibilityMockLabel: "Star rating is on the Now Playing screen, below the track title. One or two stars move a track to Out of Rotation."),
        OnboardingTourPage(
            title: "Park whole playlists",
            caption: "Playlist ··· → Mark All Out of Rotation keeps those songs out of shuffle. Hide from My Library (or swipe Hide) tucks a list under Hidden Playlists — still on the server.",
            accessibilityMockLabel: "Playlist more menu. Mark All Out of Rotation parks every song in the playlist. Hide from My Library moves the playlist into Hidden Playlists in Your Library."),
        OnboardingTourPage(
            title: "Share the vibe",
            caption: "Build a playlist from Your Library, then share it from the playlist ··· menu.",
            accessibilityMockLabel: "Your Library plus button creates a playlist. Share Playlist is in the playlist detail more menu."),
        OnboardingTourPage(
            title: "Never hit silence",
            caption: "Keep Playing adds more when the queue ends — same switch lives in Settings → Playback.",
            accessibilityMockLabel: "Settings is opened from the Home gear button. Keep Playing is in the Playback section — the same Autoplay switch as Now Playing ··· → Keep Playing."),
        OnboardingTourPage(
            title: "Make it yours",
            caption: "Pick a theme color — buttons, highlights, and vibes follow it. Change it anytime in Settings.",
            accessibilityMockLabel: "Choose a theme accent color. Preset swatches and a custom color picker update the tour preview live. You can change this later in Settings."),
    ]

    private var displayedTitle: String { pages[page].title }
    private var displayedCaption: String { pages[page].caption }
    private var pageAccessibilityLabel: String { pages[page].accessibilityMockLabel }

    private var continueLabel: String {
        if page < pages.count - 1 { return "Continue" }
        return "Start listening"
    }

    /// Tallest caption across tour pages — reserves space so pages don’t jump.
    private var longestCaption: String {
        pages.map(\.caption).filter { !$0.isEmpty }.max(by: { $0.count < $1.count })
            ?? displayedCaption
    }

    private var longestTitle: String {
        pages.map(\.title).max(by: { $0.count < $1.count }) ?? displayedTitle
    }

    private var skipHeader: some View {
        HStack {
            Spacer()
            Button("Skip") { finish() }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.white.opacity(0.88))
                .padding(.horizontal, 12)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                // Survives parent screen ID — tests look up this button directly.
                .accessibilityIdentifier("drome.onboarding.skip")
                .accessibilityLabel("Skip onboarding")
        }
        .padding(.horizontal, 8)
        .padding(.top, 4)
        .padding(.bottom, 2)
        // Start at the ambient glow colour and fade out — extends under the status bar
        // so AX5 doesn’t get a hard dark seam ~62pt down.
        .background(alignment: .top) {
            LinearGradient(
                stops: [
                    .init(color: liveAccent.opacity(0.16), location: 0),
                    .init(color: liveAccent.opacity(0.08), location: 0.22),
                    .init(color: DromeTheme.background.opacity(0.55), location: 0.55),
                    .init(color: DromeTheme.background.opacity(0), location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom)
            .frame(height: 96)
            .frame(maxWidth: .infinity)
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)
        }
        .zIndex(1)
        .accessibilityElement(children: .contain)
    }

    var body: some View {
        ZStack {
            DromeTheme.background.ignoresSafeArea()
            ambientGlow
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            VStack(spacing: 0) {
                skipHeader

                pageChrome
                    .id(page)
                    .transition(pageTransition)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .gesture(tourDragGesture)
                    .accessibilityIdentifier("drome.onboarding.screen")
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                bottomChrome
            }
        }
        .background {
            GeometryReader { geo in
                Color.clear.preference(
                    key: OnboardingWindowHeightKey.self,
                    value: geo.size.height)
            }
        }
        .onPreferenceChange(OnboardingWindowHeightKey.self) { height in
            if abs(height - windowHeight) > 1 { windowHeight = height }
        }
        .preferredColorScheme(.dark)
        .animation(chromeAnimation, value: page)
        .onChange(of: page) { _, newPage in
            if newPage == searchPageIndex { restartSearchCycle() }
        }
        .onAppear {
            if page == searchPageIndex { restartSearchCycle() }
        }
        .task(id: searchCycleToken) {
            await runSearchHighlightCycle()
        }
    }

    private var pageTransition: AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(x: OnboardingTourChrome.pageTransitionX)),
            removal: .opacity.combined(with: .offset(x: -OnboardingTourChrome.pageTransitionX)))
    }

    private var chromeAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .easeInOut(duration: 0.28)
    }

    private var tourDragGesture: some Gesture {
        DragGesture(minimumDistance: 28)
            .onEnded { value in
                guard Date() >= gestureLockUntil else { return }
                let dx = value.translation.width
                let dy = value.translation.height
                guard abs(dx) > abs(dy) * 1.25, abs(dx) > 48 else { return }
                lockGesture()
                if dx < 0 {
                    advance(allowFinish: false)
                } else {
                    goBack()
                }
            }
    }

    private func lockGesture() {
        gestureLockUntil = Date().addingTimeInterval(0.45)
    }

    private func restartSearchCycle() {
        searchFocus = .library
        searchCycleToken &+= 1
    }

    private func runSearchHighlightCycle() async {
        guard page == searchPageIndex, !reduceMotion else { return }
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_900_000_000)
            guard page == searchPageIndex, !reduceMotion else { return }
            let all = OnboardingSearchFocus.allCases
            let next = (searchFocus.rawValue + 1) % all.count
            withAnimation(.easeInOut(duration: 0.28)) {
                searchFocus = OnboardingSearchFocus(rawValue: next) ?? .library
            }
        }
    }

    /// - Parameter allowFinish: Swipes never dismiss; only Start listening does.
    private func advance(allowFinish: Bool = true) {
        if page < pages.count - 1 {
            page += 1
        } else if allowFinish {
            finish()
        }
    }

    private func goBack() {
        if page > 0 { page -= 1 }
    }

    // MARK: - Unified page chrome (mock → title → caption)

    private var pageChrome: some View {
        GeometryReader { geo in
            let hardCap: CGFloat = {
                if accessibilityLayout { return OnboardingTourChrome.mockMaxHeightAX }
                if page == 0 { return OnboardingTourChrome.mockMaxHeightHero }
                if page == accentPageIndex {
                    // SE: lock the orb tiny so both swatch rows clear the bar.
                    // Pro: roomy accent mock fills the empty band (~220).
                    return shortScreen ? 88 : OnboardingTourChrome.mockMaxHeightAccent
                }
                return OnboardingTourChrome.mockMaxHeight
            }()
            // Scroll padding + mock bottom spacing aren’t in the measured copy stack.
            let chromePad: CGFloat = accessibilityLayout ? 46 : 36
            let mockBottom: CGFloat = accessibilityLayout
                ? OnboardingTourChrome.mockBottomSpacingAX
                : OnboardingTourChrome.mockBottomSpacing
            // Bottom fade (~24) + small safety — leftover was ~10pt optimistic on SE xxxLarge.
            let fadeSafety: CGFloat = 32
            let leftover = geo.size.height - measuredCopyHeight - chromePad - mockBottom - fadeSafety
            // windowHeight only for shortScreen; shortCap uses pageChrome geo (≈235pt on SE).
            let shortCap = shortScreen ? geo.size.height * 0.42 : .infinity
            let minMock: CGFloat = {
                if page == accentPageIndex { return shortScreen ? 88 : 160 }
                return shortScreen ? 104 : 160
            }()
            let mockCap = min(hardCap, shortCap, max(minMock, leftover))
            let contentFits = (mockCap + measuredCopyHeight + chromePad + mockBottom + fadeSafety)
                <= geo.size.height + 1
            // Safety net: if even minMock + copy won’t fit, force scrollable top-aligned layout.
            let mustScroll = !contentFits
                || (minMock + measuredCopyHeight + chromePad + mockBottom + fadeSafety)
                    > geo.size.height + 1
            let showScrollIndicators = accessibilityLayout
                || dynamicTypeSize >= .xxxLarge
                || mustScroll

            ScrollView {
                VStack(spacing: 0) {
                    if page == 0 {
                        Text("DROME")
                            .font(DromeTheme.brandFont)
                            .foregroundStyle(liveAccent)
                            .tracking(1.6)
                            .padding(.bottom, accessibilityLayout ? 6 : 10)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityHidden(true)
                            .onboardingReserveHeight()
                    }

                    phonePreview(for: page)
                        .frame(
                            maxWidth: accessibilityLayout
                                ? OnboardingTourChrome.mockMaxWidthAX
                                : OnboardingTourChrome.mockMaxWidth)
                        .frame(maxHeight: mockCap)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, OnboardingTourChrome.mockHorizontalPadding)
                        .padding(.bottom, mockBottom)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(pageAccessibilityLabel)

                    VStack(spacing: 0) {
                        titleBlock
                            .padding(.horizontal, OnboardingTourChrome.captionHorizontalPadding)
                            .padding(
                                .bottom,
                                accessibilityLayout
                                    ? OnboardingTourChrome.titleBottomSpacingAX
                                    : OnboardingTourChrome.titleBottomSpacing)

                        captionBlock
                            .padding(.horizontal, OnboardingTourChrome.captionHorizontalPadding)

                        if page == accentPageIndex {
                            OnboardingAccentChooser(reduceMotion: reduceMotion)
                                .padding(.horizontal, OnboardingTourChrome.captionHorizontalPadding)
                                .padding(.top, accessibilityLayout ? 10 : 6)
                        }
                    }
                    .onboardingReserveHeight()
                }
                .frame(maxWidth: .infinity, alignment: .top)
                .padding(.top, accessibilityLayout ? 6 : 8)
                // Keep last lines clear of the soft bottom chrome fade.
                .padding(.bottom, accessibilityLayout ? 28 : 20)
                .frame(
                    minHeight: max(geo.size.height - 8, 0),
                    // Only center when everything fits — otherwise top-align so
                    // captions scroll into view instead of sitting under the bar.
                    alignment: mustScroll ? .top : .center)
            }
            .scrollIndicators(showScrollIndicators ? .visible : .automatic)
            .scrollIndicatorsFlash(trigger: scrollFlashToken)
            .scrollBounceBehavior(.basedOnSize)
            .onPreferenceChange(OnboardingReservedHeightKey.self) { height in
                // Avoid feedback loops from sub-point noise.
                if abs(height - measuredCopyHeight) > 1 {
                    measuredCopyHeight = height
                }
            }
            .onChange(of: page) { _, _ in
                // Seed until the next preference pass; avoids one-frame oversize mock.
                measuredCopyHeight = page == accentPageIndex ? 160 : 180
                scrolledFlashPage = nil
            }
            .onChange(of: mustScroll) { _, needsScroll in
                // Flash the indicator once per overcrowded page so cutoff isn’t silent.
                guard needsScroll, scrolledFlashPage != page else { return }
                scrolledFlashPage = page
                scrollFlashToken &+= 1
            }
        }
    }

    /// Reserved height from the longest title so pages don’t jump.
    /// Accent page sizes to its own one-line title — longest-title reservation was
    /// wasting ~30pt that SE xxxLarge needed for the second swatch row.
    @ViewBuilder
    private var titleBlock: some View {
        let title = Text(displayedTitle)
            .font(DromeTheme.titleFont)
            .multilineTextAlignment(.center)
            .foregroundStyle(.white)
            .lineLimit(accessibilityLayout ? 3 : 2)
            .minimumScaleFactor(0.85)
            .accessibilityAddTraits(.isHeader)

        if page == accentPageIndex {
            title
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            ZStack {
                Text(longestTitle)
                    .font(DromeTheme.titleFont)
                    .multilineTextAlignment(.center)
                    .lineLimit(accessibilityLayout ? 3 : 2)
                    .minimumScaleFactor(0.85)
                    .hidden()
                    .accessibilityHidden(true)
                title
            }
            .frame(maxWidth: .infinity, minHeight: titleBaseHeight)
        }
    }

    /// Grows with Dynamic Type; reserves height from the longest caption so pages don’t jump.
    /// Accent page skips the longest-caption reservation for the same SE space reason.
    @ViewBuilder
    private var captionBlock: some View {
        if page == accentPageIndex {
            captionText(displayedCaption)
        } else {
            ZStack(alignment: .top) {
                captionText(longestCaption)
                    .hidden()
                    .accessibilityHidden(true)
                captionText(displayedCaption)
            }
            .frame(maxWidth: .infinity, minHeight: captionBaseHeight, alignment: .top)
        }
    }

    private func captionText(_ string: String) -> some View {
        Text(string)
            .font(.body)
            .foregroundStyle(DromeTheme.muted)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .top)
    }

    private func phonePreview(for index: Int) -> some View {
        OnboardingScaledPhonePreview {
            OnboardingPhoneFrame {
                Group {
                    switch index {
                    case 0:
                        OnboardingHomeMock(reduceMotion: reduceMotion, highlightVibe: true)
                    case 1:
                        OnboardingBrowseMock(reduceMotion: reduceMotion)
                    case 2:
                        OnboardingSearchMock(
                            focus: searchFocus,
                            reduceMotion: reduceMotion,
                            showAllCallouts: reduceMotion)
                    case 3:
                        OnboardingNowPlayingMock(reduceMotion: reduceMotion)
                    case 4:
                        OnboardingPlaylistManageMock(reduceMotion: reduceMotion)
                    case 5:
                        OnboardingPlaylistsMock(reduceMotion: reduceMotion)
                    case 6:
                        OnboardingSettingsMock(reduceMotion: reduceMotion)
                    default:
                        OnboardingAccentMock(reduceMotion: reduceMotion, compact: true)
                    }
                }
                .allowsHitTesting(false)
            }
        }
    }

    private var bottomChrome: some View {
        VStack(spacing: 10) {
            pageDots

            Button {
                lockGesture()
                advance(allowFinish: true)
            } label: {
                Text(continueLabel)
                    .font(.headline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, OnboardingTourChrome.continueVerticalPadding)
                    .background(
                        liveAccent,
                        in: RoundedRectangle(
                            cornerRadius: OnboardingTourChrome.continueCorner,
                            style: .continuous))
                    .foregroundStyle(DromeTheme.contrastingInk(on: liveAccent))
                    .animation(
                        reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.78),
                        value: accentStore.preset)
                    .animation(
                        reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.78),
                        value: accentStore.customRGB)
            }
            .padding(.horizontal, 24)
            .accessibilityIdentifier("onboarding-continue")
        }
        .padding(.top, 8)
        .padding(.bottom, 10)
        // Opaque fill over the whole chrome (including dots) so AX5 text can’t
        // peek between dots; fade lives only above the bar.
        .background {
            DromeTheme.background
                .ignoresSafeArea(edges: .bottom)
                .padding(.top, -24)
        }
        .overlay(alignment: .top) {
            LinearGradient(
                colors: [DromeTheme.background.opacity(0), DromeTheme.background],
                startPoint: .top,
                endPoint: .bottom)
                .frame(height: 24)
                .offset(y: -24)
                .allowsHitTesting(false)
        }
    }

    private var pageDots: some View {
        HStack(spacing: 8) {
            ForEach(0..<pages.count, id: \.self) { index in
                Button {
                    lockGesture()
                    page = index
                } label: {
                    Capsule()
                        .fill(index == page ? liveAccent : Color.white.opacity(0.35))
                        .frame(width: index == page ? 18 : 7, height: 7)
                        // Expand hit target to 44pt without pushing neighbors apart.
                        .padding(18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(-18)
                .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Tour")
        .accessibilityValue("Page \(page + 1) of \(pages.count)")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                lockGesture(); advance(allowFinish: true)
            case .decrement:
                lockGesture(); goBack()
            @unknown default:
                break
            }
        }
    }

    private var ambientGlow: some View {
        RadialGradient(
            colors: [liveAccent.opacity(0.16), liveAccent.opacity(0.04), .clear],
            center: UnitPoint(x: 0.5, y: 0.16),
            startRadius: 20,
            endRadius: 380)
        .ignoresSafeArea()
        .animation(
            reduceMotion ? nil : .easeInOut(duration: 0.28),
            value: accentStore.preset)
        .animation(
            reduceMotion ? nil : .easeInOut(duration: 0.28),
            value: accentStore.customRGB)
    }

    private func finish() {
        OnboardingPreference.markCompleted(userKey: userKey)
        onFinished()
    }
}

/// Sums measured heights of brand + copy/controls so the mock only takes leftover space.
private struct OnboardingReservedHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value += nextValue()
    }
}

/// Full onboarding container height — used to detect SE vs Pro (not pageChrome leftover).
private struct OnboardingWindowHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 800
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private extension View {
    /// Reports this view’s laid-out height into `OnboardingReservedHeightKey`.
    func onboardingReserveHeight() -> some View {
        background {
            GeometryReader { geo in
                Color.clear.preference(
                    key: OnboardingReservedHeightKey.self,
                    value: geo.size.height)
            }
        }
    }
}

private struct OnboardingTourPage {
    let title: String
    let caption: String
    let accessibilityMockLabel: String
}
