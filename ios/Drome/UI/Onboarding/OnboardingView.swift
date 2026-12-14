import SwiftUI

/// First-run walkthrough after sign-in. Device-style mocks show where
/// controls live — skip anytime. Aurora wash (Aura / Login-inspired) keeps
/// the tour lively without replacing the phone-preview teaching style.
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
    /// Aurora wash scales in once — same entrance beat as Login / Aura intro.
    @State private var appeared = false
    /// Measured dots + Continue, used as scroll bottom inset at accessibility sizes.
    @State private var bottomChromeHeight: CGFloat = 160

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
            caption: "Search your library or Spotify — then filter songs, albums, artists, or playlists.",
            accessibilityMockLabel: "Search screen. Use Library or Spotify. In Library mode, the filter chips are All, Songs, Albums, Artists, and Playlists."),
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

    private var skipButton: some View {
        Button("Skip") { finish() }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.white.opacity(0.88))
            .lineLimit(accessibilityLayout ? 2 : 1)
            .minimumScaleFactor(0.7)
            .multilineTextAlignment(.trailing)
            .padding(.horizontal, 4)
            .frame(minHeight: 44)
            .frame(maxWidth: accessibilityLayout ? .infinity : nil, alignment: .trailing)
            .fixedSize(horizontal: !accessibilityLayout, vertical: false)
            .contentShape(Rectangle())
            // Survives parent screen ID — tests look up this button directly.
            .accessibilityIdentifier("drome.onboarding.skip")
            .accessibilityLabel("Skip onboarding")
    }

    private var skipHeader: some View {
        HStack {
            Spacer(minLength: 16)
            skipButton
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .padding(.bottom, 2)
        .frame(maxWidth: .infinity, alignment: .trailing)
        // Soft veil under Skip so AX5 doesn’t get a hard dark seam ~62pt down.
        .background(alignment: .top) {
            LinearGradient(
                stops: [
                    .init(color: Color.black.opacity(0.28), location: 0),
                    .init(color: Color.black.opacity(0.1), location: 0.4),
                    .init(color: Color.black.opacity(0), location: 1),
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
            VStack(spacing: 0) {
                // Default size keeps Skip in the header. Accessibility sizes
                // put it in the bottom bar with the dots and Continue.
                if !accessibilityLayout {
                    skipHeader
                }

                pageChrome
                    .id(page)
                    .transition(pageTransition)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .gesture(tourDragGesture)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("drome.onboarding.screen")
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // Default size only. Accessibility pages lay this bar out
                // under the text scroll, not over it.
                if !accessibilityLayout {
                    bottomChrome
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Ellipses are 300–460pt. As a ZStack sibling they widen the page past
        // 375pt, so Skip clips and Continue starts off the leading edge.
        .background {
            ZStack {
                auroraBackground
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                GeometryReader { geo in
                    Color.clear.preference(
                        key: OnboardingWindowHeightKey.self,
                        value: geo.size.height)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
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
            withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .easeOut(duration: 1.1)) {
                appeared = true
            }
        }
        .task(id: searchCycleToken) {
            await runSearchHighlightCycle()
        }
    }

    private var pageTransition: AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .opacity
                .combined(with: .offset(x: OnboardingTourChrome.pageTransitionX))
                .combined(with: .scale(scale: 0.97)),
            removal: .opacity
                .combined(with: .offset(x: -OnboardingTourChrome.pageTransitionX))
                .combined(with: .scale(scale: 1.02)))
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

    @ViewBuilder
    private var pageChrome: some View {
        if accessibilityLayout {
            accessibilityPageChrome
        } else {
            regularPageChrome
        }
    }

    /// Accessibility sizes: the text scroll and the controls bar (dots,
    /// Continue, Skip) are siblings. The scroll view is the flexible child
    /// (`minHeight: 0`), so its frame ends where the bar starts.
    ///
    /// AX5 on a short phone (~667pt): mock capped at 150, and the bar is well
    /// over 160. The scroll view gets only the height that is left.
    /// The column is locked to the window width so Continue and the body
    /// copy cannot grow past the screen.
    private var accessibilityPageChrome: some View {
        let mockCap: CGFloat = dynamicTypeSize >= .accessibility5
            ? 150
            : OnboardingTourChrome.mockMaxHeightAX

        return GeometryReader { geo in
            let width = max(0, geo.size.width)
            accessibilityPageColumn(mockCap: mockCap)
                .frame(width: width, height: max(0, geo.size.height), alignment: .top)
        }
    }

    private func accessibilityPageColumn(mockCap: CGFloat) -> some View {
        VStack(spacing: 0) {
            if page == 0 {
                Text("DROME")
                    .font(DromeTheme.brandFont)
                    .foregroundStyle(liveAccent)
                    .tracking(1.6)
                    .padding(.bottom, 6)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityHidden(true)
            }

            phonePreview(for: page)
                .frame(maxWidth: OnboardingTourChrome.mockMaxWidthAX)
                .frame(maxHeight: mockCap)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, OnboardingTourChrome.mockHorizontalPadding)
                .padding(.bottom, OnboardingTourChrome.mockBottomSpacingAX)
                .layoutPriority(1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(pageAccessibilityLabel)

            ScrollView {
                VStack(spacing: 0) {
                    titleBlock
                        .padding(.horizontal, OnboardingTourChrome.captionHorizontalPadding)
                        .padding(.bottom, OnboardingTourChrome.titleBottomSpacingAX)

                    captionBlock
                        .padding(.horizontal, OnboardingTourChrome.captionHorizontalPadding)

                    if page == accentPageIndex {
                        OnboardingAccentChooser(reduceMotion: reduceMotion)
                            .padding(.horizontal, OnboardingTourChrome.captionHorizontalPadding)
                            .padding(.top, 10)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .top)
                .padding(.top, 8)
                .padding(.bottom, 12)
            }
            .scrollIndicators(.visible)
            // minHeight 0 lets the scroll view shrink to the leftover space
            // instead of pushing the controls off the bottom of the column.
            .frame(minHeight: 0, maxHeight: .infinity)
            .frame(maxWidth: .infinity)
            .layoutPriority(-1)
            .clipped()

            controlsBar
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var regularPageChrome: some View {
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
            // Accessibility sizes always top-align so captions can scroll clear of the bar.
            let mustScroll = accessibilityLayout
                || !contentFits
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
                // At AX the scroll view can still draw under the dots and
                // Continue. Pad by the measured chrome height so the last line
                // can scroll fully above them. Default keeps the short fade pad.
                .padding(
                    .bottom,
                    accessibilityLayout ? bottomChromeHeight + 24 : 48)
                .frame(
                    minHeight: accessibilityLayout ? 0 : max(geo.size.height - 8, 0),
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

    /// Dots, Continue, and Skip, in that order. Only the accessibility
    /// column lays this out; default size keeps Skip in the header and the
    /// rest in the bottom safe-area inset.
    private var controlsBar: some View {
        VStack(spacing: 0) {
            bottomChrome
            skipButton
                .padding(.horizontal, 20)
                .padding(.bottom, 4)
        }
        .frame(maxWidth: .infinity)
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
                    .lineLimit(accessibilityLayout ? 2 : 1)
                    .minimumScaleFactor(accessibilityLayout ? 0.7 : 0.85)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, OnboardingTourChrome.continueVerticalPadding)
                    .padding(.horizontal, accessibilityLayout ? 12 : 0)
                    .background(
                        liveAccent,
                        in: RoundedRectangle(
                            cornerRadius: OnboardingTourChrome.continueCorner,
                            style: .continuous))
                    .foregroundStyle(DromeTheme.contrastingInk(on: liveAccent))
                    .shadow(color: liveAccent.opacity(0.35), radius: appeared ? 16 : 0, y: 8)
                    .animation(
                        reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.78),
                        value: accentStore.preset)
                    .animation(
                        reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.78),
                        value: accentStore.customRGB)
            }
            .modifier(OnboardingContinueWidth(constrain: accessibilityLayout))
            .accessibilityIdentifier("onboarding-continue")
        }
        .padding(.top, 18)
        .padding(.bottom, 10)
        // Let the aurora breathe through; keep a soft scrim so captions stay readable.
        .background {
            LinearGradient(
                stops: [
                    .init(color: Color.black.opacity(0), location: 0),
                    .init(color: Color.black.opacity(0.45), location: 0.35),
                    .init(color: Color.black.opacity(0.78), location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom)
            .ignoresSafeArea(edges: .bottom)
            // At accessibility sizes the scrim must stay inside the chrome.
            // A negative top pad draws the fade, dots, and Continue over the caption.
            .padding(.top, accessibilityLayout ? 0 : -36)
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
                        .fill(index == page ? Color.white : Color.white.opacity(0.3))
                        .frame(width: index == page ? 24 : 8, height: 8)
                        .animation(
                            reduceMotion
                                ? .easeInOut(duration: 0.15)
                                : .spring(response: 0.3, dampingFraction: 0.7),
                            value: page)
                        // Expand the hit target to 44pt without pushing neighbors
                        // apart. At accessibility sizes the vertical padding
                        // stays in the bar, so the capsules are laid out below
                        // the text scroll instead of drawing over it. Default
                        // size still cancels that padding and keeps an 8pt row.
                        .padding(18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, -18)
                .padding(.vertical, accessibilityLayout ? 0 : -18)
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

    // MARK: - Aurora (Aura / Login-inspired wash)

    /// Drifting accent wash (Login / Aura motion, theme colour only) — Reduce
    /// Motion gets a still wash so the tour still feels branded without motion.
    private var auroraBackground: some View {
        ZStack {
            Color.black

            if reduceMotion {
                staticAuroraWash
            } else {
                TimelineView(.animation) { timeline in
                    let t = timeline.date.timeIntervalSinceReferenceDate
                    // Same accent family only — darker / brighter shades, no extra hues.
                    let colors = accentAuroraShades()
                    ZStack {
                        Ellipse()
                            .fill(
                                RadialGradient(
                                    colors: [colors.0.opacity(0.7), colors.0.opacity(0.2), .clear],
                                    center: .center, startRadius: 20, endRadius: 220
                                )
                            )
                            .frame(width: 440, height: 440)
                            .offset(
                                x: -80 + CGFloat(sin(t * 0.4)) * 30,
                                y: -200 + CGFloat(cos(t * 0.3)) * 25
                            )
                            .scaleEffect(appeared ? 1.15 + CGFloat(sin(t * 0.5)) * 0.05 : 0.6)

                        Ellipse()
                            .fill(
                                RadialGradient(
                                    colors: [colors.1.opacity(0.5), colors.1.opacity(0.15), .clear],
                                    center: .center, startRadius: 30, endRadius: 200
                                )
                            )
                            .frame(width: 380, height: 380)
                            .offset(
                                x: 100 + CGFloat(cos(t * 0.35)) * 25,
                                y: 50 + CGFloat(sin(t * 0.45)) * 30
                            )
                            .scaleEffect(appeared ? 1.1 + CGFloat(cos(t * 0.4)) * 0.05 : 0.6)

                        Ellipse()
                            .fill(
                                RadialGradient(
                                    colors: [colors.2.opacity(0.4), colors.2.opacity(0.1), .clear],
                                    center: .center, startRadius: 10, endRadius: 180
                                )
                            )
                            .frame(width: 360, height: 360)
                            .offset(
                                x: -40 + CGFloat(sin(t * 0.5)) * 20,
                                y: 250 + CGFloat(cos(t * 0.35)) * 20
                            )
                            .scaleEffect(appeared ? 1.2 + CGFloat(sin(t * 0.3)) * 0.06 : 0.6)

                        Ellipse()
                            .fill(
                                RadialGradient(
                                    colors: [Color.white.opacity(0.14), .clear],
                                    center: .center, startRadius: 10, endRadius: 150
                                )
                            )
                            .frame(width: 300, height: 300)
                            .offset(
                                x: CGFloat(cos(t * 0.6)) * 60,
                                y: -50 + CGFloat(sin(t * 0.4)) * 50
                            )
                            .scaleEffect(appeared ? 1.0 : 0.4)
                    }
                    .blur(radius: 65)
                }
                .animation(.easeInOut(duration: 0.45), value: accentStore.preset)
                .animation(.easeInOut(duration: 0.45), value: accentStore.customRGB)
            }
        }
        .ignoresSafeArea()
    }

    private var staticAuroraWash: some View {
        let colors = accentAuroraShades()
        return ZStack {
            Ellipse()
                .fill(
                    RadialGradient(
                        colors: [colors.0.opacity(0.55), colors.0.opacity(0.12), .clear],
                        center: .center, startRadius: 20, endRadius: 240
                    )
                )
                .frame(width: 460, height: 460)
                .offset(x: -70, y: -210)
            Ellipse()
                .fill(
                    RadialGradient(
                        colors: [colors.1.opacity(0.35), .clear],
                        center: .center, startRadius: 30, endRadius: 200
                    )
                )
                .frame(width: 380, height: 380)
                .offset(x: 110, y: 40)
        }
        .blur(radius: 70)
        .scaleEffect(appeared ? 1.08 : 0.7)
    }

    /// Accent only — darker / brighter of the live theme, no page companion hues.
    private func accentAuroraShades() -> (Color, Color, Color) {
        let rgb = accentRGBComponents()
        let r = rgb[0], g = rgb[1], b = rgb[2]
        return (
            Color(red: r, green: g, blue: b),
            Color(red: min(r * 0.72, 1), green: min(g * 0.55, 1), blue: min(b * 0.45, 1)),
            Color(red: min(r * 1.05 + 0.08, 1), green: min(g * 0.95 + 0.12, 1), blue: min(b * 0.7 + 0.08, 1))
        )
    }

    /// Stable RGB for aurora math — system Color presets don’t expose components.
    private func accentRGBComponents() -> [Double] {
        switch accentStore.preset {
        case .custom:
            let rgb = accentStore.customRGB
            return rgb.count == 3 ? rgb : DromeAccentColor.defaultCustomRGB
        case .amber: return [0.95, 0.65, 0.22]
        case .pink: return [1.0, 0.45, 0.65]
        case .red: return [1.0, 0.27, 0.27]
        case .orange: return [1.0, 0.58, 0.2]
        case .yellow: return [1.0, 0.84, 0.2]
        case .green: return [0.3, 0.78, 0.4]
        case .teal: return [0.25, 0.72, 0.72]
        case .blue: return [0.28, 0.55, 1.0]
        case .indigo: return [0.42, 0.4, 0.9]
        case .purple: return [0.72, 0.4, 0.9]
        }
    }

    private func finish() {
        OnboardingPreference.markCompleted(userKey: userKey)
        onFinished()
    }
}

/// At accessibility sizes, keep Continue inside the screen with plain styling
/// so the system button doesn't add width. Default size keeps the original padding.
private struct OnboardingContinueWidth: ViewModifier {
    var constrain: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if constrain {
            content
                .buttonStyle(.plain)
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity)
        } else {
            content
                .padding(.horizontal, 24)
        }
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
