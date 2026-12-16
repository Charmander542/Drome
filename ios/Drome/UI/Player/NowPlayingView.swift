import SwiftUI
import UIKit


/// One cover in the Now Playing art strip. `id` is the song id so SwiftUI
/// reuses the same RemoteImage when a cover moves from next → current.
private struct ArtStripPage: Identifiable, Equatable {
    let id: String
    let url: URL?
}

/// Spotify-style full-screen Now Playing.
/// All sizing is derived from the local GeometryReader so content always fits
/// the visible phone width (no UIScreen / overflow clipping).
struct NowPlayingView: View {
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var clock: PlaybackClock
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var ratings: RatingsStore
    @EnvironmentObject private var rotation: RotationManager
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var sleepTimer: SleepTimerController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// One box for every bottom-row glyph so they share a size and center.
    @ScaledMetric(relativeTo: .title2) private var bottomBarIconSide: CGFloat = 22
    var onClose: (() -> Void)? = nil

    @State private var tab: Pane = .song
    /// Lyrics has been opened in this sheet — keep it alive (hidden) after.
    @State private var lyricsMounted = false
    @State private var showQueue = false
    @State private var showAddToPlaylist = false
    @State private var isSeeking = false
    @State private var seekElapsed: Double = 0
    /// True only while the finger is on the scrubber — release keeps
    /// `isSeeking` until the engine seek settles, but tracks published elapsed.
    @State private var scrubFingerDown = false
    /// Brief override so skip/restart can glide the scrubber to 0.
    @State private var scrubAnimElapsed: Double?
    @State private var lastScrubDisplayed: Double = 0
    /// One-shot pre-skip position when the playhead hard-jumps to 0 before we animate.
    @State private var scrubPreserveFrom: Double?
    /// Follows the finger with no animation; springs only on release.
    @State private var dismissY: CGFloat = 0
    @State private var isDismissDragging = false
    @State private var isDismissClosing = false
    /// Locks song-pane height while dismissing so proportional gaps don’t reflow.
    @State private var frozenPaneHeight: CGFloat?
    @State private var sheetHeight: CGFloat = 800
    @State private var flashMessage: String?
    /// Always [previous, current, next] — center is index 1 when drag is 0.
    @State private var artPages: [ArtStripPage] = []
    @State private var artDragX: CGFloat = 0
    @State private var artSwipeAnimating = false
    @State private var artSwipeGeneration = 0
    @State private var artContainerWidth: CGFloat = 390
    @State private var showMoreSheet = false
    @State private var showConnect = false
    @State private var showSleepTimer = false
    @State private var showEqualizer = false
    @State private var equalizerDetent: PresentationDetent = NowPlayingView.preferredEqualizerDetent
    @State private var queueDetent: PresentationDetent = .medium
    @State private var moreDetent: PresentationDetent = .large
    /// Keyed by song id so a skip (or an add that finishes after one) never
    /// carries the spinner or checkmark onto the next song.
    @State private var wishlistAddingID: String?
    @State private var wishlistAddedIDs: Set<String> = []
    /// Dual backdrops so album color + blur can crossfade on track change.
    @State private var backdropFront = NowPlayingBackdrop.Layer()
    @State private var backdropBack = NowPlayingBackdrop.Layer()
    @State private var backdropFrontOpacity: Double = 1
    @State private var backdropGeneration = 0

    private enum Pane: String, CaseIterable {
        case song = "Song"
        case lyrics = "Lyrics"
    }

    var body: some View {
        // NavigationStack must move with dismissY. If offset is only on the
        // root content, UIKit nav chrome stays put and reads as a black sheet.
        SongNavigationStack(
            // Never consume tab-stack library routes — this modal only redirects out.
            isSelected: false,
            externalLibraryHandler: { destination in
                LibraryRouteBridge.open(destination)
            }
        ) {
            GeometryReader { geo in
                let width = Self.finiteSize(geo.size.width)
                let height = Self.finiteSize(geo.size.height)
                // `ignoresSafeArea` zeroes GeometryReader insets — read the key window.
                let insets = Self.windowSafeAreaInsets
                let topInset = insets.top > 0 ? insets.top : 59
                let bottomInset = insets.bottom > 0 ? insets.bottom : 34
                // Grabber + context + Song/Lyrics picker under the status bar.
                let chromeReserve: CGFloat = topInset + 96
                let livePaneHeight = max(0, height - chromeReserve)
                let paneHeight = (isDismissDragging || isDismissClosing)
                    ? (frozenPaneHeight ?? livePaneHeight)
                    : livePaneHeight

                ZStack {
                    background
                        .frame(width: width, height: height)
                        .clipped()

                    VStack(spacing: 0) {
                        dismissChrome(width: width, topInset: topInset)
                            .modifier(ConditionalDismissGesture(
                                enabled: (tab == .lyrics || dynamicTypeSize.isAccessibilitySize)
                                    && !isDismissClosing
                                    && !showQueue && !showAddToPlaylist
                                    && !showMoreSheet && !showConnect
                                    && !showSleepTimer && !showEqualizer,
                                gesture: dismissGesture))

                        ZStack(alignment: .top) {
                            if tab == .song {
                                songPane(width: width, height: paneHeight, bottomInset: bottomInset)
                            }
                            // Stays alive once opened so going back to Lyrics shows
                            // the sheet where it was, not a reload that scrolls
                            // in from the top.
                            if tab == .lyrics || lyricsMounted {
                                lyricsPane
                                    .frame(width: width, height: paneHeight, alignment: .top)
                                    .opacity(tab == .lyrics ? 1 : 0)
                                    .allowsHitTesting(tab == .lyrics)
                                    .accessibilityHidden(tab != .lyrics)
                                    .environment(\.lyricsVisible, tab == .lyrics)
                                    .onAppear { lyricsMounted = true }
                            }
                        }
                        .frame(width: width)
                        .frame(maxHeight: .infinity, alignment: .top)
                    }
                    .frame(width: width, height: height)
                }
                .frame(width: width, height: height)
                .onAppear {
                    if height > 0 { sheetHeight = height }
                }
                .onChange(of: height) { _, h in
                    if h > 0 { sheetHeight = h }
                }
            }
            // Gesture on the unmoved frame so global coords don't chase the offset.
            .modifier(ConditionalDismissGesture(
                enabled: tab == .song
                    && !dynamicTypeSize.isAccessibilitySize
                    && !isDismissClosing
                    && !showQueue && !showAddToPlaylist
                    && !showMoreSheet && !showConnect
                    && !showSleepTimer && !showEqualizer,
                gesture: dismissGesture))
            .ignoresSafeArea()
            .toolbar(.hidden, for: .navigationBar)
            .toolbarBackground(.hidden, for: .navigationBar)
            .containerBackground(.clear, for: .navigation)
            // Without .contain, the container identifier replaces every child
            // (play reports the screen id). Contain keeps child identifiers
            // and leaves this element full-size for the dismiss drag.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("drome.nowplaying.screen")
            .sheet(isPresented: $showQueue) {
                QueueView()
                    // Once expanded to large, drop medium so swipe-down
                    // dismisses instead of collapsing back to half-height.
                    .presentationDetents(
                        Self.expandableSheetDetents(for: queueDetent),
                        selection: $queueDetent)
                    .presentationDragIndicator(.visible)
                    .onAppear {
                        queueDetent = dynamicTypeSize.isAccessibilitySize ? .large : .medium
                    }
                    .dromeSession(session)
            }
            .sheet(isPresented: $showAddToPlaylist) {
                if let song = player.current?.song {
                    NavigationStack {
                        AddToPlaylistView(song: song)
                            .dromeSession(session)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    DromeSheetCloseButton { showAddToPlaylist = false }
                                }
                            }
                            .tint(.white)
                    }
                    .preferredColorScheme(.dark)
                }
            }
            .sheet(isPresented: $showMoreSheet) {
                // Modifiers sit on the Group, not inside `if let`, so the
                // detent applies when the sheet is created. Accessibility
                // sizes offer only .large — the same detent Queue uses.
                Group {
                    if let song = player.current?.song {
                        NowPlayingMoreSheet(song: song, isPresented: $showMoreSheet) {
                            showAddToPlaylist = true
                        }
                        .dromeSession(session)
                    }
                }
                .presentationDetents(
                    dynamicTypeSize.isAccessibilitySize
                        ? [.large]
                        : Self.expandableSheetDetents(for: moreDetent),
                    selection: $moreDetent)
                .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: $showConnect) {
                AudioOutputSheet()
                    .environmentObject(session)
                    .presentationDetents([.medium])
                    .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: $showEqualizer) {
                EqualizerSheet(detent: $equalizerDetent)
                    .presentationDetents(
                        Self.equalizerSheetDetents(selected: equalizerDetent),
                        selection: $equalizerDetent)
                    .presentationDragIndicator(.visible)
                    .onAppear { equalizerDetent = Self.preferredEqualizerDetent }
            }
            .sheet(isPresented: $showSleepTimer) {
                SleepTimerSheet(
                    onSet: { minutes in
                        flash(minutes > 0 ? "Sleep · \(minutes)m" : "Sleep · end of track")
                    },
                    onCleared: { flash("Sleep timer off") }
                )
                .environmentObject(sleepTimer)
                .sleepSheetPresentation()
            }
            .overlay(alignment: .top) {
                if let flashMessage {
                    Text(flashMessage)
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 56)
                        .transition(.opacity)
                }
            }
            .onChange(of: player.sharePlayNotice) { _, message in
                guard let message, !message.isEmpty else { return }
                flash(message)
                player.sharePlayNotice = nil
            }
            .onChange(of: session.connect?.notice) { _, message in
                guard let message, !message.isEmpty else { return }
                flash(message)
                session.connect?.notice = nil
            }
            .animation(.easeInOut(duration: 0.2), value: flashMessage)
            .preferredColorScheme(.dark)
            .background(Color.clear)
            .toolbarBackground(.hidden, for: .navigationBar)
        }
        // Offset the whole stack so swipe reveals Home, not nav chrome.
        .offset(y: dismissY)
        .transaction { txn in
            if isDismissDragging && !isDismissClosing { txn.animation = nil }
        }
    }

    private static func finiteSize(_ value: CGFloat) -> CGFloat {
        guard value.isFinite, value > 0 else { return 0 }
        return value
    }

    /// More opens at the large detent so every row, including Keep This Vibe,
    /// is on screen at Large through xxLarge. Accessibility sizes already
    /// offer only large.
    private func presentMoreSheet() {
        moreDetent = .large
        showMoreSheet = true
    }

    /// Collapse the full player and push the album on the active tab stack so
    /// the mini player + tab bar stay (same as opening an album from Home).
    private func openAlbumFromPlayer(song: Song, title: String) {
        guard let route = SongNavigation.albumRoute(for: song) else {
            // albumId was non-empty at the call site; rebuild if needed.
            let album = Album(
                id: song.albumId ?? "",
                name: song.album ?? title,
                artist: song.artist,
                artistId: song.artistId,
                coverArt: song.coverArt,
                songCount: nil, duration: nil, playCount: nil,
                created: nil, year: nil, genre: nil, userRating: nil)
            guard !album.id.isEmpty else { return }
            LibraryRouteBridge.open(.album(SongNavigation.AlbumRoute(album: album)))
            return
        }
        LibraryRouteBridge.open(.album(route))
    }

    /// Medium opens half-height; after the user expands to large, only large
    /// remains so the next downward swipe closes the sheet.
    private static func expandableSheetDetents(
        for selection: PresentationDetent
    ) -> Set<PresentationDetent> {
        selection == .large ? [.large] : [.medium, .large]
    }

    /// SE-class phones (667pt) give the system medium detent about 351pt.
    /// The preset chips then end past the bottom of the screen. A 420pt
    /// detent keeps the same docked layout and lands the row on screen.
    private static var prefersTallerEqualizerDetent: Bool {
        UIScreen.main.bounds.height <= 700
    }

    private static var preferredEqualizerDetent: PresentationDetent {
        prefersTallerEqualizerDetent ? .height(420) : .medium
    }

    private static func equalizerSheetDetents(
        selected: PresentationDetent
    ) -> Set<PresentationDetent> {
        if selected == .large { return [.large] }
        if prefersTallerEqualizerDetent {
            return [.height(420), .large]
        }
        return [.medium, .large]
    }

    /// Safe area from the key window — GeometryReader reports zero after `.ignoresSafeArea()`.
    private static var windowSafeAreaInsets: UIEdgeInsets {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .safeAreaInsets ?? .zero
    }

    // MARK: - Chrome

    /// Grabber + pane picker. On Lyrics this is the dismiss handle so the
    /// lyrics list can scroll without fighting the sheet.
    private func dismissChrome(width: CGFloat, topInset: CGFloat) -> some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(Color.white.opacity(0.45))
                .frame(width: 36, height: 5)
                .padding(.top, max(6, topInset - 4))
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            headerSubtitle
                .padding(.bottom, 6)
            panePicker
                // Leaves room either side for the Karaoke toggle on Lyrics.
                .frame(maxWidth: min(280, width - 124))
                .frame(maxWidth: .infinity)
                .overlay(alignment: .trailing) {
                    if tab == .lyrics {
                        SingAlongToggle(controller: session.singAlong)
                            .padding(.trailing, 8)
                    }
                }
                .padding(.bottom, 4)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var headerSubtitle: some View {
        if player.sharePlayActive || player.isEligibleForSharePlay {
            sharePlayBanner
        } else {
            Text(player.context.map { "Playing from \($0.label)" } ?? " ")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.white.opacity(0.7))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .opacity(player.context == nil ? 0 : 1)
        }
    }

    private var sharePlayBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "shareplay")
                .font(.caption.weight(.bold))
            Text(sharePlayBannerTitle)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: 0)
            if player.sharePlayActive {
                Button("Leave") {
                    player.leaveSharePlay()
                }
                .font(.caption.weight(.bold))
            } else {
                Text(player.isEligibleForSharePlay ? "Join" : "Start")
                    .font(.caption.weight(.bold))
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(
            (player.sharePlayActive || player.isEligibleForSharePlay
             ? DromeTheme.accent.opacity(0.85)
             : Color.white.opacity(0.16)),
            in: Capsule()
        )
        .padding(.horizontal, 20)
        .opacity(player.current == nil && !player.isEligibleForSharePlay && !player.sharePlayActive ? 0.45 : 1)
        .contentShape(Rectangle())
        .onTapGesture {
            guard !player.sharePlayActive else { return }
            player.startSharePlay()
        }
        .disabled(player.current == nil && !player.isEligibleForSharePlay && !player.sharePlayActive)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(player.sharePlayActive ? [] : .isButton)
        .accessibilityLabel(player.sharePlayActive ? "Jam" : (player.isEligibleForSharePlay ? "Join Jam" : "Start Jam"))
        .accessibilityAction {
            if player.sharePlayActive {
                player.leaveSharePlay()
            } else {
                player.startSharePlay()
            }
        }
    }

    private var sharePlayBannerTitle: String {
        if player.sharePlayActive {
            return player.sharePlayParticipantCount > 1
                ? "Jam on each phone · \(player.sharePlayParticipantCount)"
                : "Waiting — they tap Join in Boop"
        }
        if player.isEligibleForSharePlay {
            return "On FaceTime · tap Join"
        }
        return "Start a Jam on FaceTime"
    }

    private var panePicker: some View {
        Picker("", selection: $tab) {
            ForEach(Pane.allCases, id: \.self) {
                Text($0.rawValue)
                    .tag($0)
                    .accessibilityIdentifier("drome.nowplaying.tab.\($0.rawValue.lowercased())")
            }
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("drome.nowplaying.pane")
    }

    private var background: some View {
        NowPlayingBackdrop.Body(
            front: backdropFront,
            back: backdropBack,
            frontOpacity: backdropFrontOpacity
        )
        .accessibilityHidden(true)
        .onAppear { syncBackground(animated: false) }
        .onChange(of: currentBackdropURL?.absoluteString) { _, _ in
            syncBackground(animated: true)
        }
    }

    private var currentBackdropURL: URL? {
        artPages.count > 1 ? artPages[1].url : artPages.first?.url
    }

    private func syncBackground(animated: Bool) {
        let nextURL = currentBackdropURL
        guard nextURL != backdropFront.url else { return }

        backdropGeneration += 1
        let generation = backdropGeneration

        Task { @MainActor in
            let wash = await NowPlayingBackdrop.washColor(for: nextURL)
            guard generation == backdropGeneration else { return }

            if !animated || backdropFront.url == nil {
                backdropBack = .init()
                backdropFront = .init(url: nextURL, wash: wash)
                backdropFrontOpacity = 1
                return
            }

            backdropBack = backdropFront
            backdropFront = .init(url: nextURL, wash: wash)
            backdropFrontOpacity = 0
            withAnimation(.easeInOut(duration: 0.85)) {
                backdropFrontOpacity = 1
            }
        }
    }

    private var dismissGesture: some Gesture {
        // Wait for a clear downward commitment before locking. A low threshold
        // let tiny vertical wobble during horizontal art swipes steal the pan.
        DragGesture(minimumDistance: 20, coordinateSpace: .global)
            .onChanged { value in
                guard !isDismissClosing else { return }
                let dy = value.translation.height
                let dx = value.translation.width
                if !isDismissDragging {
                    // Art swipe already owns this pan — don't yank it away.
                    guard artDragX == 0 else { return }
                    // Need real downward travel and clear vertical dominance so
                    // near-horizontal album-art skips survive a little dy noise.
                    guard dy > 28, dy >= abs(dx) * 1.75 else { return }
                    isDismissDragging = true
                    if frozenPaneHeight == nil {
                        frozenPaneHeight = max(0, sheetHeight - (Self.windowSafeAreaInsets.top + 96))
                    }
                }
                var txn = Transaction()
                txn.disablesAnimations = true
                withTransaction(txn) {
                    dismissY = max(0, dy)
                }
            }
            .onEnded { value in
                guard !isDismissClosing, isDismissDragging else { return }
                finishDismiss(
                    translation: value.translation.height,
                    predicted: value.predictedEndTranslation.height)
            }
    }

    private func finishDismiss(translation: CGFloat, predicted: CGFloat) {
        guard !isDismissClosing else { return }
        let y = max(0, translation)
        let threshold = min(160, max(sheetHeight, 1) * 0.18)
        let flicked = predicted > threshold * 1.55 && y > 28
        if y > threshold || flicked {
            // Stay "dragging" so a cancelled pan can't spring the sheet back
            // up for a frame, and don't reset dismissY before the cover dies.
            isDismissClosing = true
            isDismissDragging = false
            withAnimation(.easeIn(duration: 0.2)) {
                dismissY = sheetHeight + 40
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 200_000_000)
                var txn = Transaction()
                txn.disablesAnimations = true
                withTransaction(txn) {
                    if let onClose {
                        onClose()
                    } else {
                        dismiss()
                    }
                }
            }
        } else {
            isDismissDragging = false
            withAnimation(.interactiveSpring(response: 0.32, dampingFraction: 0.86)) {
                dismissY = 0
            }
            frozenPaneHeight = nil
        }
    }

    private var swipeUpToLyricsGesture: some Gesture {
        DragGesture(minimumDistance: 24, coordinateSpace: .local)
            .onEnded { value in
                guard value.translation.height < -70,
                      abs(value.translation.height) > abs(value.translation.width) * 1.2
                else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    tab = .lyrics
                }
            }
    }

    // MARK: - Song pane

    private func songPane(width: CGFloat, height: CGFloat, bottomInset: CGFloat) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                accessibilitySongPane(width: width, height: height, bottomInset: bottomInset)
            } else {
                regularSongPane(width: width, height: height, bottomInset: bottomInset)
            }
        }
    }

    private func regularSongPane(width: CGFloat, height: CGFloat, bottomInset: CGFloat) -> some View {
        let horizontalPad: CGFloat = 24
        let contentWidth = max(0, width - horizontalPad * 2)
        let paneHeight = max(0, height)
        let bottomPad = max(20, bottomInset) + 8

        // Art scales with the pane; gaps are fixed lengths derived from slack
        // (not live Spacers) so dismiss-drag can’t reflow the stack.
        // The Large-phone cover stays when that slack already clears the
        // stars. A short phone, or XL and up, measures the text and shrinks
        // the cover so the badge cannot draw through the rating.
        let preferredArt = min(contentWidth, max(200, paneHeight * 0.38))
        let legacyFixed = preferredArt + 74 + 28 + 44 + 72 + 64 + bottomPad
        let legacySlack = paneHeight - legacyFixed
        let legacyAfterMeta = max(10, legacySlack * 0.14)
        let tighten = dynamicTypeSize > .large || legacyAfterMeta < 16
        let artSide = tighten
            ? regularPaneArtSide(contentWidth: contentWidth, paneHeight: paneHeight, bottomPad: bottomPad)
            : preferredArt
        let textBlock = tighten
            ? regularPaneTextBlock(bottomPad: bottomPad)
            : (56 + 28 + 44 + 72 + 44 + bottomPad)
        let fixedBlock = artSide + textBlock
        let slack = max(0, paneHeight - fixedBlock)
        let topGap = max(6, slack * 0.10)
        let afterArt = max(14, slack * 0.26)
        let afterMeta = max(tighten ? 12 : 10, slack * 0.14)
        let afterRating = max(12, slack * 0.16)
        let afterScrub = max(6, slack * 0.10)
        let afterTransport = max(8, slack * 0.12)
        let beforeBottom = max(
            8,
            slack - topGap - afterArt - afterMeta - afterRating - afterScrub - afterTransport)

        return VStack(spacing: 0) {
            Color.clear.frame(height: topGap)

            artwork(side: artSide, containerWidth: max(0, width))

            Color.clear.frame(height: afterArt)

            metadataBlock
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: contentWidth, alignment: .leading)
                .id(player.current?.id)

            Color.clear.frame(height: afterMeta)

            ratingBlock
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: contentWidth, alignment: .leading)
                .id(player.current?.id)

            Color.clear.frame(height: afterRating)

            scrubber
                .frame(width: contentWidth)

            Color.clear.frame(height: afterScrub)

            transport
                .frame(width: contentWidth)

            Color.clear.frame(height: afterTransport + beforeBottom)

            bottomBar
                .frame(width: contentWidth)
                .padding(.bottom, bottomPad)
        }
        .frame(width: max(0, width), height: paneHeight, alignment: .top)
    }

    /// Scrollable stack. Art, title, artist, and the scrubber stay in the first
    /// viewport at AX5; secondary controls scroll. A leading stack of fixed-width
    /// children inside an expanded frame sat flush on the screen edge — pad by
    /// the same 24pt as the regular pane and let each row fill that width.
    private func accessibilitySongPane(width: CGFloat, height: CGFloat, bottomInset: CGFloat) -> some View {
        let horizontalPad: CGFloat = 24
        let contentWidth = max(0, width - horizontalPad * 2)
        let paneHeight = max(0, height)
        let bottomPad = max(12, bottomInset)
        let artSide = accessibilityArtSide(
            contentWidth: contentWidth,
            paneHeight: paneHeight,
            bottomPad: bottomPad)

        return ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 16) {
                    if artSide >= 96 {
                        artwork(side: artSide, containerWidth: contentWidth)
                            .frame(maxWidth: .infinity)
                    }

                    accessibilityMetadata
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id(player.current?.id)

                    scrubber
                        .frame(maxWidth: .infinity)

                    accessibilitySupplemental
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id(player.current?.id)

                    ratingBlock
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id(player.current?.id)

                    bottomBar
                        .padding(.top, 4)
                }
                .padding(.horizontal, horizontalPad)
                .padding(.top, 4)
                .padding(.bottom, 16)
        }
        .scrollBounceBehavior(.basedOnSize)
        // Song rows were painting over the Song/Lyrics picker.
        .clipped()
        // The pinned transport is a bottom inset, not a sibling that the
        // scroll view draws under. The fade covers a row that would otherwise
        // sit half-cut on the boundary at rest.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [
                        DromeTheme.background.opacity(0),
                        DromeTheme.background.opacity(0.94)
                    ],
                    startPoint: .top,
                    endPoint: .bottom)
                    .frame(height: 28)
                    .allowsHitTesting(false)
                transport
                    .padding(.horizontal, horizontalPad)
                    .padding(.bottom, bottomPad)
                    .background(DromeTheme.background.opacity(0.94))
            }
        }
        .frame(width: max(0, width), height: paneHeight, alignment: .top)
    }

    /// Height of everything under the cover, including the bottom safe pad
    /// and not the gaps. Used when the legacy slack would let the badge
    /// meet the stars.
    private func regularPaneTextBlock(bottomPad: CGFloat) -> CGFloat {
        let hideBadge = dynamicTypeSize >= .xxxLarge
        let titleH: CGFloat
        let artistH: CGFloat
        let badgeH: CGFloat
        #if os(iOS)
        titleH = UIFont.preferredFont(forTextStyle: .title3).lineHeight + 2
        artistH = UIFont.preferredFont(forTextStyle: .subheadline).lineHeight
        badgeH = UIFont.preferredFont(forTextStyle: .caption2).lineHeight + 8
        #else
        titleH = 26
        artistH = 20
        badgeH = 16
        #endif
        // Title row is at least 44pt so Download / More keep a full hit target.
        let meta = max(titleH, 44) + 4 + artistH + (hideBadge ? 0 : 4 + badgeH)
        return meta + 32 + 44 + 56 + 64 + bottomPad
    }

    /// Cover size once the text stack is measured. Never taller than the
    /// Large-phone cover.
    private func regularPaneArtSide(contentWidth: CGFloat, paneHeight: CGFloat, bottomPad: CGFloat) -> CGFloat {
        let text = regularPaneTextBlock(bottomPad: bottomPad)
        let minGaps: CGFloat = 6 + 14 + 12 + 12 + 6 + 8 + 8
        let budget = paneHeight - text - minGaps
        let preferred = min(contentWidth, max(200, paneHeight * 0.38))
        if budget >= preferred { return preferred }
        return min(preferred, max(96, budget))
    }

    /// Art height that still leaves title, artist, and the scrubber on screen.
    /// Below 96pt the cover is omitted so a short phone can show the times.
    private func accessibilityArtSide(contentWidth: CGFloat, paneHeight: CGFloat, bottomPad: CGFloat) -> CGFloat {
        // Play glyph is a 44pt ScaledMetric relative to SwiftUI `.title`, capped at AX1.
        // UIFont.TextStyle has `.title1`, not `.title`. Trait-collection fonts are iOS-only;
        // watchOS has `preferredFont(forTextStyle:)` but not `compatibleWith:`.
        let playGlyph: CGFloat
        #if os(iOS)
        let ax1 = UITraitCollection(preferredContentSizeCategory: .accessibilityMedium)
        let large = UITraitCollection(preferredContentSizeCategory: .large)
        let largeTitle = UIFont.preferredFont(forTextStyle: .title1, compatibleWith: large).pointSize
        let ax1Title = UIFont.preferredFont(forTextStyle: .title1, compatibleWith: ax1).pointSize
        playGlyph = 44 * (ax1Title / max(largeTitle, 1))
        #else
        playGlyph = 53
        #endif
        // Stack gap + capped transport (play row, shuffle row) + the fade
        // above the pinned controls + bottom pad.
        let transportBlock = 8 + 4 + max(56, playGlyph) + 8 + 44 + 28 + bottomPad
        let viewport = max(0, paneHeight - transportBlock)

        let titleLine = UIFont.preferredFont(forTextStyle: .title3).lineHeight
        let artistLine = UIFont.preferredFont(forTextStyle: .subheadline).lineHeight
        let timeLine = UIFont.preferredFont(forTextStyle: .caption2).lineHeight
        let artistLines: CGFloat = dynamicTypeSize >= .accessibility5 ? 2 : 3
        let scrubberBlock = max(44, 28 + 6 + timeLine)
        // Top padding, two reserved title lines, artist, gap, scrubber, a little slack.
        let aboveScrubber = 4 + (titleLine * 2 + 8) + 8 + (artistLine * artistLines) + 16 + scrubberBlock + 16
        let artRoom = viewport - aboveScrubber - 16
        let artCap: CGFloat = {
            if dynamicTypeSize >= .accessibility5 { return 140 }
            if dynamicTypeSize >= .accessibility3 { return 160 }
            return 180
        }()
        let proposed = min(contentWidth * 0.72, artCap, max(0, artRoom))
        return proposed >= 96 ? proposed : 0
    }

    private func artwork(side: CGFloat, containerWidth: CGFloat) -> some View {
        let safeSide = Self.finiteSize(side)
        let safeWidth = Self.finiteSize(containerWidth)
        let stride = safeWidth
        let drag = artDragX.isFinite ? artDragX : 0

        return ZStack {
            // Slot identity (0/1/2) stays stable so covers can move next→current
            // without remounting via a song-id `.id` (that path produced
            // non-finite frames → EXC_BAD_ACCESS @ 0x10).
            ForEach(Array(artPages.enumerated()), id: \.offset) { index, page in
                coverCard(url: page.url, side: safeSide)
                    .offset(x: CGFloat(index - 1) * stride + drag)
                    // No default insert slide — open should be one sheet from the bottom.
                    .transition(.identity)
            }
        }
        .frame(width: safeWidth, height: safeSide)
        .clipped()
        .contentShape(Rectangle())
        .onAppear { artContainerWidth = safeWidth }
        .onChange(of: safeWidth) { _, width in artContainerWidth = width }
        .gesture(artSwipeGesture(containerWidth: safeWidth))
        // Vertical scroll owns the artwork at accessibility sizes. The swipe-up
        // lyrics gesture was stealing that pan.
        .simultaneousGesture(
            swipeUpToLyricsGesture,
            including: dynamicTypeSize.isAccessibilitySize ? .none : .all)
        .onChange(of: player.current?.song.id) { _, _ in
            guard !artSwipeAnimating else { return }
            reloadArtPages(keepingDrag: false)
            animateScrubToStart()
        }
        .onChange(of: player.userQueue.count) { _, _ in
            guard !artSwipeAnimating else { return }
            reloadArtPages(keepingDrag: false)
        }
        .onChange(of: player.contextQueue.count) { _, _ in
            guard !artSwipeAnimating else { return }
            reloadArtPages(keepingDrag: false)
        }
        .onChange(of: player.history.count) { _, _ in
            guard !artSwipeAnimating else { return }
            reloadArtPages(keepingDrag: false)
        }
        // Home → away switch after launch: covers built on the old host fail.
        .onReceive(NotificationCenter.default.publisher(for: .dromeServerBaseURLChanged)) { _ in
            guard !artSwipeAnimating else { return }
            reloadArtPages(keepingDrag: false)
        }
        .onAppear {
            var txn = Transaction()
            txn.disablesAnimations = true
            withTransaction(txn) { reloadArtPages(keepingDrag: false) }
        }
    }

    private func coverCard(url: URL?, side: CGFloat) -> some View {
        let safeSide = Self.finiteSize(side)
        return RemoteImage(url: url, holdImageWhileLoading: true)
            .frame(width: safeSide, height: safeSide)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .shadow(color: .black.opacity(0.5), radius: 20, y: 12)
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.white.opacity(0.06), lineWidth: 1)
            }
    }

    private func makeArtPages() -> [ArtStripPage] {
        let currentSong = player.current?.song
        let prevSong = player.artSwipePreviousSong
        let nextSong = player.artSwipeNextSong

        let prev: ArtStripPage = {
            if let prevSong, prevSong.id != currentSong?.id {
                return ArtStripPage(id: prevSong.id, url: session.artworkURL(for: prevSong, size: 800))
            }
            return ArtStripPage(id: "placeholder-prev", url: nil)
        }()
        let current: ArtStripPage = {
            if let currentSong {
                return ArtStripPage(id: currentSong.id, url: session.artworkURL(for: currentSong, size: 800))
            }
            return ArtStripPage(id: "placeholder-current", url: nil)
        }()
        let next: ArtStripPage = {
            if let nextSong, nextSong.id != currentSong?.id, nextSong.id != prevSong?.id {
                return ArtStripPage(id: nextSong.id, url: session.artworkURL(for: nextSong, size: 800))
            }
            return ArtStripPage(id: "placeholder-next", url: nil)
        }()

        let pages = [prev, current, next]
        ImageLoader.shared.prefetch(pages.compactMap(\.url))
        NowPlayingBackdrop.prefetchWash(for: pages.map(\.url))
        return pages
    }

    private func reloadArtPages(keepingDrag: Bool) {
        artPages = makeArtPages()
        if !keepingDrag {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { artDragX = 0 }
        }
    }

    private var canSwipeArtPrevious: Bool {
        guard artPages.count == 3 else { return false }
        return !artPages[0].id.hasPrefix("placeholder")
    }

    private var canSwipeArtNext: Bool {
        guard artPages.count == 3 else { return false }
        return !artPages[2].id.hasPrefix("placeholder")
    }

    private func artSwipeGesture(containerWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 20)
            .onChanged { value in
                guard !artSwipeAnimating else { return }
                // Yield to sheet dismiss — clear downs must not also scrub art.
                guard !isDismissDragging, !isDismissClosing else { return }
                let dx = value.translation.width
                let dy = value.translation.height
                // Prefer horizontal once dx leads; allow modest vertical wobble.
                guard abs(dx) > 16, abs(dx) > abs(dy) * 1.15 else { return }
                var limited = dx
                if limited > 0, !canSwipeArtPrevious {
                    limited = rubberBand(limited, limit: containerWidth * 0.22)
                } else if limited < 0, !canSwipeArtNext {
                    limited = -rubberBand(-limited, limit: containerWidth * 0.22)
                }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { artDragX = limited }
            }
            .onEnded { value in
                guard !artSwipeAnimating else { return }
                if isDismissDragging || isDismissClosing {
                    withAnimation(.interactiveSpring(response: 0.32, dampingFraction: 0.86)) {
                        artDragX = 0
                    }
                    return
                }
                let dx = value.translation.width
                let dy = value.translation.height
                let predicted = value.predictedEndTranslation.width
                // Prefer close over skip only when the pan was clearly vertical.
                guard abs(dx) > abs(dy) * 1.15 else {
                    withAnimation(.interactiveSpring(response: 0.32, dampingFraction: 0.86)) {
                        artDragX = 0
                    }
                    return
                }
                let threshold = min(110, containerWidth * 0.22)
                let goNext = (dx < -threshold || predicted < -threshold * 1.4) && canSwipeArtNext
                let goPrevious = (dx > threshold || predicted > threshold * 1.4) && canSwipeArtPrevious

                if goNext {
                    completeArtSwipe(goingNext: true, containerWidth: containerWidth)
                } else if goPrevious {
                    completeArtSwipe(goingNext: false, containerWidth: containerWidth)
                } else {
                    withAnimation(.interactiveSpring(response: 0.32, dampingFraction: 0.86)) {
                        artDragX = 0
                    }
                }
            }
    }

    private func rubberBand(_ value: CGFloat, limit: CGFloat) -> CGFloat {
        guard limit > 0 else { return 0 }
        return (1 - (1 / ((value * 0.55 / limit) + 1))) * limit
    }

    private func skipNextWithArt() {
        guard !artSwipeAnimating else { return }
        lastScrubDisplayed = min(max(0, clock.elapsed), stableDuration)
        if canSwipeArtNext {
            completeArtSwipe(goingNext: true, containerWidth: artContainerWidth)
        } else {
            animateScrubToStart()
            player.next()
        }
    }

    private func skipPreviousWithArt() {
        guard !artSwipeAnimating else { return }
        lastScrubDisplayed = min(max(0, clock.elapsed), stableDuration)
        // Match hardware/previous button: restart if we're >3s in.
        if player.elapsed > 3 {
            animateScrubToStart()
            player.previous()
            return
        }
        if canSwipeArtPrevious {
            completeArtSwipe(goingNext: false, containerWidth: artContainerWidth)
        } else {
            player.previous(preferPreviousTrack: true)
        }
    }

    /// Glide the scrubber thumb to 0 so skips don't hard-jump the playhead UI.
    private func animateScrubToStart() {
        // While paused, AVPlayer often reports a stale time for a beat after
        // `next()` — animating from that makes the thumb jump up then back.
        // Snap cleanly; the playing path still gets the glide.
        if !player.isPlaying {
            scrubAnimElapsed = nil
            scrubPreserveFrom = nil
            lastScrubDisplayed = 0
            return
        }
        let preserved = scrubPreserveFrom
        scrubPreserveFrom = nil
        let from = isSeeking ? seekElapsed : (scrubAnimElapsed ?? preserved ?? lastScrubDisplayed)
        guard from > 0.35 else {
            scrubAnimElapsed = nil
            return
        }
        scrubAnimElapsed = from
        withAnimation(.easeOut(duration: 0.28)) {
            scrubAnimElapsed = 0
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            scrubAnimElapsed = nil
            lastScrubDisplayed = min(max(0, clock.elapsed), stableDuration)
        }
    }

    private func completeArtSwipe(goingNext: Bool, containerWidth: CGFloat) {
        guard artPages.count == 3 else { return }
        let safeWidth = Self.finiteSize(containerWidth)
        guard safeWidth > 0 else { return }
        artSwipeAnimating = true
        artSwipeGeneration += 1
        let generation = artSwipeGeneration
        let exitX = goingNext ? -safeWidth : safeWidth

        // Snapshot before anything moves / playback changes.
        let prev = artPages[0]
        let current = artPages[1]
        let next = artPages[2]

        withAnimation(.easeInOut(duration: 0.28)) {
            artDragX = exitX
        }

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard generation == artSwipeGeneration else { return }

            // At exitX the neighbor is already visually centered:
            //   next swipe → index 2 at offset 0
            //   prev swipe → index 0 at offset 0
            // Snap pages + drag together so that same song-id stays on-center
            // at index 1 with drag 0. Do this BEFORE touching the player so a
            // published track change can't rebuild the strip one frame early.
            let rotated: [ArtStripPage] = goingNext
                ? [current, next, ArtStripPage(id: "placeholder-next-pending", url: nil)]
                : [ArtStripPage(id: "placeholder-prev-pending", url: nil), prev, current]

            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                artPages = rotated
                artDragX = 0
            }

            player.advanceFromArtSwipe(goingNext: goingNext)
            guard generation == artSwipeGeneration else { return }

            // Fill the new off-screen neighbor; center (index 1) stays put.
            var filled = artPages
            if goingNext {
                if let song = player.artSwipeNextSong, song.id != filled[1].id {
                    filled[2] = ArtStripPage(
                        id: song.id,
                        url: session.artworkURL(for: song, size: 800)
                    )
                } else {
                    filled[2] = ArtStripPage(id: "placeholder-next", url: nil)
                }
            } else if let song = player.artSwipePreviousSong, song.id != filled[1].id {
                filled[0] = ArtStripPage(
                    id: song.id,
                    url: session.artworkURL(for: song, size: 800)
                )
            } else {
                filled[0] = ArtStripPage(id: "placeholder-prev", url: nil)
            }
            withTransaction(transaction) {
                artPages = filled
            }
            ImageLoader.shared.prefetch(filled.compactMap(\.url))
            NowPlayingBackdrop.prefetchWash(for: filled.map(\.url))
            artSwipeAnimating = false
        }
    }

    private var accessibilityMetadata: some View {
        let song = player.current?.song
        let title = cleaned(song?.title) ?? "Unknown Title"
        let artistLines = dynamicTypeSize >= .accessibility5 ? 2 : 3

        return VStack(alignment: .leading, spacing: 8) {
            Group {
                if let song, let albumId = song.albumId, !albumId.isEmpty {
                    Button {
                        openAlbumFromPlayer(song: song, title: title)
                    } label: {
                        Text(title)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.leading)
                            .lineLimit(2, reservesSpace: true)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(title)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.leading)
                        .lineLimit(2, reservesSpace: true)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if let song {
                SongArtistLinks(
                    song: song,
                    font: .subheadline,
                    color: Color.white.opacity(0.7),
                    lineLimit: artistLines,
                    wraps: true)
            } else {
                Text("Unknown Artist")
                    .font(.subheadline)
                    .foregroundStyle(Color.white.opacity(0.7))
                    .lineLimit(2, reservesSpace: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Download/More sit under the scrubber so the times stay on screen.
    /// The quality badge is omitted here: at accessibility sizes it wrapped
    /// onto two lines. Leaving it out (instead of hiding it) keeps no gap.
    private var accessibilitySupplemental: some View {
        let song = player.current?.song

        return VStack(alignment: .leading, spacing: 8) {
            if song?.isPreview == true {
                Text("Preview")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.white.opacity(0.15), in: Capsule())
                    .accessibilityLabel("Thirty-second preview")
            }

            if let song {
                HStack(spacing: 4) {
                    if song.isPreview {
                        if session.wishlist != nil {
                            nowPlayingWishlistButton(for: song)
                        }
                    } else {
                        nowPlayingDownloadButton(for: song)
                    }
                    Button {
                        presentMoreSheet()
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.title3.weight(.bold))
                            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("More")
                    .accessibilityIdentifier("drome.nowplaying.more")
                    Spacer(minLength: 0)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var metadataBlock: some View {
        let song = player.current?.song
        let title = cleaned(song?.title) ?? "Unknown Title"
        // Caps glyphs are taller than mixed case — lock the title row so the
        // artist line doesn't jump when the ellipsis HStack recenters.
        let titleLineHeight = UIFont.preferredFont(forTextStyle: .title3).lineHeight + 2

        return VStack(alignment: .leading, spacing: 4) {
                // Tap title → album on the tab stack (mini player stays).
                // Download / More are 44pt targets beside the title. The title
                // gives up width first so the hit areas stay full size.
                HStack(alignment: .center, spacing: 8) {
                    Group {
                        if let song, let albumId = song.albumId, !albumId.isEmpty {
                            Button {
                                openAlbumFromPlayer(song: song, title: title)
                            } label: {
                                MarqueeText(
                                    text: title,
                                    font: .title3.weight(.bold),
                                    color: .white,
                                    speed: 36)
                                .frame(maxWidth: .infinity, minHeight: titleLineHeight, maxHeight: titleLineHeight, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        } else {
                            MarqueeText(
                                text: title,
                                font: .title3.weight(.bold),
                                color: .white,
                                speed: 36)
                            .frame(maxWidth: .infinity, minHeight: titleLineHeight, maxHeight: titleLineHeight, alignment: .leading)
                        }
                    }
                    .layoutPriority(1)

                    if let song {
                        HStack(spacing: 8) {
                            if song.isPreview {
                                if session.wishlist != nil {
                                    nowPlayingWishlistButton(for: song)
                                }
                            } else {
                                nowPlayingDownloadButton(for: song)
                            }
                            Button {
                                presentMoreSheet()
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.title3.weight(.bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("More")
                            .accessibilityIdentifier("drome.nowplaying.more")
                        }
                    }
                }
                .frame(minHeight: max(titleLineHeight, 44))

                // Each credited artist name is independently tappable.
                if let song {
                    SongArtistLinks(
                        song: song,
                        font: .subheadline,
                        color: Color.white.opacity(0.7)
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("Unknown Artist")
                        .font(.subheadline)
                        .foregroundStyle(Color.white.opacity(0.7))
                        .lineLimit(1)
                }

                if song?.isPreview == true {
                    Text("Preview")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.white.opacity(0.15), in: Capsule())
                        .accessibilityLabel("Thirty-second preview")
                } else if dynamicTypeSize < .xxxLarge {
                    // Always occupy the badge row so a track with no quality
                    // chip doesn't pull the scrubber and transport up.
                    // xxxLarge and above omit it: the line was drawing through
                    // the stars, and large type is where the owner wants it gone.
                    qualityBadgeLine(player.activeStreamBadge ?? song?.qualityBadge, wraps: false)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minHeight: 48, alignment: .topLeading)
    }

    @ViewBuilder
    private func nowPlayingWishlistButton(for song: Song) -> some View {
        let wishlistAdding = wishlistAddingID == song.id
        let wishlistAdded = wishlistAddedIDs.contains(song.id)
        Button {
            Task { await addCurrentPreviewToWishlist(song) }
        } label: {
            Group {
                if wishlistAdding {
                    ProgressView()
                        .tint(.white.opacity(0.7))
                        .scaleEffect(0.85)
                } else {
                    Image(systemName: wishlistAdded ? "checkmark.circle.fill" : "plus.circle")
                        .font(.title3.weight(.semibold))
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        .foregroundStyle(wishlistAdded ? DromeTheme.accent : Color.white.opacity(0.7))
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(wishlistAdding || wishlistAdded || song.wishlistSpotifyURL == nil || session.wishlist == nil)
        .accessibilityLabel(wishlistAdded ? "Added to Wishlist" : "Add to Wishlist")
        .accessibilityIdentifier("drome.nowplaying.wishlist")
    }

    private func addCurrentPreviewToWishlist(_ song: Song) async {
        guard let link = song.wishlistSpotifyURL, let wishlist = session.wishlist else { return }
        wishlistAddingID = song.id
        defer { if wishlistAddingID == song.id { wishlistAddingID = nil } }
        do {
            _ = try await wishlist.add(spotifyLink: link)
            wishlistAddedIDs.insert(song.id)
            flash("Added to Wishlist")
        } catch {
            flash(CompanionNetworkError.shortReason(for: error))
        }
    }

    @ViewBuilder
    private func nowPlayingDownloadButton(for song: Song) -> some View {
        let downloaded = downloads.isDownloaded(song.id)
        let busy = downloads.isBusy(song.id)
        Button {
            if downloaded {
                downloads.remove(songId: song.id)
                flash("Removed download")
            } else if busy {
                downloads.cancel(songId: song.id)
                flash("Download cancelled")
            } else {
                downloads.download([song])
                flash("Downloading…")
            }
        } label: {
            Group {
                if busy {
                    ProgressView()
                        .tint(.white.opacity(0.7))
                        .scaleEffect(0.85)
                } else {
                    Image(systemName: downloaded ? "arrow.down.circle.fill" : "arrow.down.circle")
                        .font(.title3.weight(.semibold))
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        .foregroundStyle(downloaded ? DromeTheme.muted : Color.white.opacity(0.7))
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            downloaded ? "Remove download"
            : busy ? "Cancel download"
            : "Download")
        .accessibilityIdentifier("drome.nowplaying.download")
    }

    private var ratingBlock: some View {
        Group {
            if let song = player.current?.song {
                StarRatingControl(rating: ratings.rating(for: song), size: 22) { newRating in
                    ratings.setRating(newRating, for: song)
                    if newRating == 0 {
                        flash("Rating cleared")
                    } else {
                        flash("Rated \(newRating)★")
                    }
                }
                .id("\(song.id)-\(ratings.revision)")
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // Menu content moved to NowPlayingMoreSheet to avoid Menu flicker on playhead ticks.

    private var scrubber: some View {
        // Custom bar — SwiftUI `Slider` snaps on each value change; this draws
        // continuous width from the interpolating clock. Buffer layer + drag
        // thumb growth adapted from Aura’s BufferedProgressBar (GPL-3.0).
        TimelineView(.animation(
            minimumInterval: 1.0 / 60.0,
            paused: isSeeking
                || scrubAnimElapsed != nil
                || (!clock.isPlaying && !player.isBuffering)
        )) { context in
            let total = max(stableDuration, 0.1)
            let live = min(max(0, clock.displayElapsed(at: context.date)), total)
            let displayed: Double = {
                if isSeeking {
                    return seekElapsed.isFinite ? min(max(0, seekElapsed), total) : live
                }
                if let scrubAnimElapsed, scrubAnimElapsed.isFinite {
                    return min(max(0, scrubAnimElapsed), total)
                }
                return live
            }()
            let remaining = max(0, total - displayed)
            let progress = CGFloat(displayed / total)
            let bufferFrac = CGFloat(min(max(player.bufferProgress, 0), 1))
            let trackPulse: Double = {
                guard player.isBuffering else { return 1 }
                let t = context.date.timeIntervalSinceReferenceDate
                return 0.55 + 0.45 * (0.5 + 0.5 * sin(t * 4))
            }()

            VStack(spacing: 6) {
                GeometryReader { geo in
                    let width = max(0, geo.size.width)
                    let fill = width * min(max(progress, 0), 1)
                    let bufferWidth = width * bufferFrac
                    let barHeight: CGFloat = isSeeking ? 5 : 4
                    let thumb: CGFloat = isSeeking ? 18 : 10

                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.22))
                            .frame(height: barHeight)
                            .opacity(trackPulse)
                        // Ahead-of-playhead loaded range (streaming buffer).
                        Capsule()
                            .fill(Color.white.opacity(0.28))
                            .frame(width: max(0, bufferWidth), height: barHeight)
                        Capsule()
                            .fill(Color.white)
                            .frame(width: max(4, fill), height: barHeight)
                        Circle()
                            .fill(Color.white)
                            .frame(width: thumb, height: thumb)
                            .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                            .offset(x: min(max(fill - thumb / 2, 0), width - thumb))
                    }
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .animation(.spring(response: 0.28, dampingFraction: 0.72), value: isSeeking)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                scrubAnimElapsed = nil
                                scrubFingerDown = true
                                let x = min(max(0, value.location.x), width)
                                seekElapsed = total * Double(x / max(width, 1))
                                if !isSeeking { isSeeking = true }
                            }
                            .onEnded { _ in
                                scrubFingerDown = false
                                let target = min(max(0, seekElapsed), total)
                                seekElapsed = target
                                if session.connect?.isRemote == true {
                                    Task {
                                        await session.connect?.sendRemote(
                                            ConnectCommandType.seek, seekTo: target)
                                    }
                                    // Remote has no local settle token — drop override shortly.
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                                        guard !scrubFingerDown else { return }
                                        seekElapsed = min(max(0, player.elapsed), stableDuration)
                                        isSeeking = false
                                    }
                                } else {
                                    player.seek(to: target)
                                    // Follow engine optimistic elapsed until seekSettledToken;
                                    // safety timeout if the callback never arrives.
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                                        guard isSeeking, !scrubFingerDown else { return }
                                        seekElapsed = min(max(0, player.elapsed), stableDuration)
                                        isSeeking = false
                                    }
                                }
                            }
                    )
                }
                .frame(height: 28)
                .accessibilityLabel("Playback position")
                .accessibilityValue(Formatters.playbackTime(displayed))
                .onChange(of: player.elapsed) { _, newValue in
                    // After finger-up, track the published seek target / land —
                    // don't keep showing the raw finger position if AV clamped.
                    guard isSeeking, !scrubFingerDown else { return }
                    seekElapsed = min(max(0, newValue), total)
                }
                .onChange(of: player.seekSettledToken) { _, _ in
                    guard isSeeking, !scrubFingerDown else { return }
                    seekElapsed = min(max(0, player.elapsed), stableDuration)
                    isSeeking = false
                }

                HStack {
                    Text(Formatters.playbackTime(displayed))
                        .frame(minWidth: 40, alignment: .leading)
                    Spacer()
                    Text("-\(Formatters.playbackTime(remaining))")
                        .frame(minWidth: 44, alignment: .trailing)
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(Color.white.opacity(0.5))
                .lineLimit(1)
            }
            .frame(minHeight: dynamicTypeSize.isAccessibilitySize ? 44 : nil)
            .frame(height: dynamicTypeSize.isAccessibilitySize ? nil : 44)
        }
    }

    /// Quality chip for the default layout, including xxxLarge. An empty badge
    /// still reserves one line so the scrubber doesn't jump. Accessibility
    /// sizes do not call this — the badge is left out of that layout.
    @ViewBuilder
    private func qualityBadgeLine(_ badge: String?, wraps: Bool) -> some View {
        let trimmed = badge?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let visible = !trimmed.isEmpty
        let text = visible ? trimmed : "Lossless"
        HStack(alignment: .center, spacing: 6) {
            if let kind = QualityBadge.kind(from: visible ? text : "LOSSLESS") {
                QualityBadge(kind: kind, compact: true)
            }
            Text(text)
                .font(wraps ? .caption.weight(.semibold) : .caption2.weight(.semibold))
                .foregroundStyle(DromeTheme.accent.opacity(0.95))
                // Accessibility badges wrap to two lines. Reserve both so a
                // track with no badge doesn't pull Download, rating, and the
                // bottom bar up. The default row stays one line.
                .lineLimit(wraps ? 2 : 1, reservesSpace: wraps)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
        }
        .opacity(visible ? 1 : 0)
        .accessibilityHidden(!visible)
    }

    private var transport: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                accessibilityTransport
            } else {
                standardTransport
            }
        }
    }

    private var standardTransport: some View {
        // Shuffle and repeat sit on the 24pt content inset (the parent frames
        // this row to that width). Flexible gaps keep prev/next off those
        // 44pt targets instead of letting a fixed spacing spill past the inset.
        HStack(spacing: 0) {
            Button {
                player.cycleShuffleMode()
                flash(player.shuffleMode.userLabel)
            } label: {
                Image(systemName: "shuffle")
                    .font(.title3)
                    .foregroundStyle(shuffleColor)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .overlay(alignment: .topTrailing) {
                        if player.shuffleMode == .smart {
                            Image(systemName: "star.fill")
                                .font(.system(size: 7))
                                .foregroundStyle(DromeTheme.accent)
                                .offset(x: 2, y: -2)
                        }
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.shuffleMode.userLabel)
            .accessibilityHint(player.shuffleMode.userHint)
            .accessibilityIdentifier("drome.nowplaying.shuffle")

            Spacer(minLength: 12)

            Button {
                if session.connect?.isRemote == true {
                    Task { await session.connect?.sendRemote(ConnectCommandType.previous) }
                } else {
                    skipPreviousWithArt()
                }
            } label: {
                Image(systemName: "backward.fill")
                    .font(.title)
                    .foregroundStyle(.white)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(artSwipeAnimating)
            .accessibilityLabel("Previous track")

            Spacer(minLength: 12)

            Button {
                if session.connect?.isRemote == true {
                    let playing = session.connect?.remoteSession?.isPlaying == true
                    Task {
                        await session.connect?.sendRemote(
                            playing ? ConnectCommandType.pause : ConnectCommandType.play)
                    }
                } else {
                    player.playPause()
                }
            } label: {
                Image(systemName: transportPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 50))
                    .foregroundStyle(.white)
                    .frame(width: 56, height: 56)
                    .contentShape(Rectangle())
            }
            .buttonStyle(ScaleButtonStyle())
            .accessibilityLabel(transportPlaying ? "Pause" : "Play")
            .accessibilityIdentifier("drome.nowplaying.transport.play")

            Spacer(minLength: 12)

            Button {
                if session.connect?.isRemote == true {
                    Task { await session.connect?.sendRemote(ConnectCommandType.next) }
                } else {
                    skipNextWithArt()
                }
            } label: {
                Image(systemName: "forward.fill")
                    .font(.title)
                    .foregroundStyle(.white)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(artSwipeAnimating)
            .accessibilityLabel("Next track")

            Spacer(minLength: 12)

            Button { player.cycleRepeatMode() } label: {
                Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                    .font(.title3)
                    .foregroundStyle(player.repeatMode == .off ? Color.white.opacity(0.7) : DromeTheme.accent)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                player.repeatMode == .off ? "Repeat off"
                : player.repeatMode == .one ? "Repeat one" : "Repeat all")
            .accessibilityIdentifier("drome.nowplaying.repeat")
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
        .frame(height: 72)
    }

    /// Prev / play / next on one row, shuffle and repeat on the next, so AX5
    /// doesn't clip the edges or overlap the title.
    private var accessibilityTransport: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Button {
                    if session.connect?.isRemote == true {
                        Task { await session.connect?.sendRemote(ConnectCommandType.previous) }
                    } else {
                        skipPreviousWithArt()
                    }
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.title2)
                        .foregroundStyle(.white)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .disabled(artSwipeAnimating)
                .accessibilityLabel("Previous track")

                Spacer(minLength: 4)

                Button {
                    if session.connect?.isRemote == true {
                        let playing = session.connect?.remoteSession?.isPlaying == true
                        Task {
                            await session.connect?.sendRemote(
                                playing ? ConnectCommandType.pause : ConnectCommandType.play)
                        }
                    } else {
                        player.playPause()
                    }
                }                 label: {
                    AccessibilityPlayIcon(playing: transportPlaying)
                }
                .buttonStyle(ScaleButtonStyle())
                .accessibilityLabel(transportPlaying ? "Pause" : "Play")
                .accessibilityIdentifier("drome.nowplaying.transport.play")

                Spacer(minLength: 4)

                Button {
                    if session.connect?.isRemote == true {
                        Task { await session.connect?.sendRemote(ConnectCommandType.next) }
                    } else {
                        skipNextWithArt()
                    }
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.title2)
                        .foregroundStyle(.white)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .disabled(artSwipeAnimating)
                .accessibilityLabel("Next track")
            }
            HStack(spacing: 12) {
                Button {
                    player.cycleShuffleMode()
                    flash(player.shuffleMode.userLabel)
                } label: {
                    Image(systemName: "shuffle")
                        .font(.title3)
                        .foregroundStyle(shuffleColor)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(player.shuffleMode.userLabel)
                .accessibilityHint(player.shuffleMode.userHint)
                .accessibilityIdentifier("drome.nowplaying.shuffle")

                Spacer(minLength: 4)

                Button { player.cycleRepeatMode() } label: {
                    Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                        .font(.title3)
                        .foregroundStyle(player.repeatMode == .off ? Color.white.opacity(0.7) : DromeTheme.accent)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(
                    player.repeatMode == .off ? "Repeat off"
                    : player.repeatMode == .one ? "Repeat one" : "Repeat all")
                .accessibilityIdentifier("drome.nowplaying.repeat")
            }
        }
        .padding(.top, 4)
        // Cap glyphs so the pinned transport leaves room for the scrubber at AX5.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private var transportPlaying: Bool {
        if session.connect?.isRemote == true {
            return session.connect?.remoteSession?.isPlaying == true
        }
        return player.isPlaying
    }

    /// Options: add to playlist, queue, sleep, output, EQ, share (lyrics stay in the pane picker).
    private var bottomBar: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                // One row, glyphs capped at AX1, so this bar can live in the
                // scroll content without eating the scrubber's viewport.
                HStack(spacing: 0) {
                    accessibilityBottomButton(
                        systemImage: "text.badge.plus",
                        label: "Add to playlist",
                        identifier: "drome.nowplaying.add-playlist",
                        disabled: player.current?.song == nil
                    ) { showAddToPlaylist = true }

                    accessibilityBottomButton(
                        systemImage: "list.bullet",
                        label: "Queue",
                        identifier: "drome.nowplaying.queue"
                    ) { showQueue = true }

                    accessibilityBottomButton(
                        systemImage: sleepTimer.isActive ? "moon.fill" : "moon.zzz",
                        tint: sleepTimer.isActive ? DromeTheme.accent : Color.white.opacity(0.6),
                        label: sleepTimer.isActive ? "Sleep timer active" : "Sleep timer",
                        identifier: "drome.nowplaying.sleep"
                    ) { showSleepTimer = true }

                    accessibilityBottomButton(
                        systemImage: session.connect?.isRemote == true
                            ? "speaker.wave.2.fill"
                            : "hifispeaker.2.fill",
                        tint: session.connect?.isRemote == true ? DromeTheme.accent : Color.white.opacity(0.6),
                        label: session.connect != nil ? "Connect and AirPlay" : "AirPlay",
                        identifier: "drome.nowplaying.connect"
                    ) { showConnect = true }

                    accessibilityBottomButton(
                        systemImage: "slider.vertical.3",
                        tint: AudioFXPreferences.equalizerEnabled ? DromeTheme.accent : Color.white.opacity(0.6),
                        label: "Equalizer",
                        identifier: "drome.nowplaying.eq"
                    ) { showEqualizer = true }

                    accessibilityBottomButton(
                        systemImage: "square.and.arrow.up",
                        label: "Share",
                        identifier: "drome.nowplaying.share",
                        disabled: player.current?.song == nil
                    ) {
                        if let song = player.current?.song {
                            SongShare.present(song: song)
                        }
                    }
                }
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            } else {
                standardBottomBar
            }
        }
    }

    private func accessibilityBottomButton(
        systemImage: String,
        tint: Color = Color.white.opacity(0.6),
        label: String,
        identifier: String,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(tint)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

    private var standardBottomBar: some View {
        // Equal slots inside the 24pt content inset. Each glyph shares one
        // box so the row lines up; the slot is the 44pt hit target.
        HStack(spacing: 0) {
            standardBottomButton(
                systemImage: "text.badge.plus",
                label: "Add to playlist",
                identifier: "drome.nowplaying.add-playlist",
                disabled: player.current?.song == nil
            ) { showAddToPlaylist = true }

            standardBottomButton(
                systemImage: "list.bullet",
                label: "Queue",
                identifier: "drome.nowplaying.queue"
            ) { showQueue = true }

            standardBottomButton(
                systemImage: sleepTimer.isActive ? "moon.fill" : "moon.zzz",
                tint: sleepTimer.isActive ? DromeTheme.accent : Color.white.opacity(0.6),
                label: sleepTimer.isActive ? "Sleep timer active" : "Sleep timer",
                identifier: "drome.nowplaying.sleep"
            ) { showSleepTimer = true }

            standardBottomButton(
                systemImage: session.connect?.isRemote == true
                    ? "speaker.wave.2.fill"
                    : "hifispeaker.2.fill",
                tint: session.connect?.isRemote == true ? DromeTheme.accent : Color.white.opacity(0.6),
                label: session.connect != nil ? "Connect and AirPlay" : "AirPlay",
                identifier: "drome.nowplaying.connect"
            ) { showConnect = true }

            standardBottomButton(
                systemImage: "slider.vertical.3",
                tint: AudioFXPreferences.equalizerEnabled ? DromeTheme.accent : Color.white.opacity(0.6),
                label: "Equalizer",
                identifier: "drome.nowplaying.eq"
            ) { showEqualizer = true }

            standardBottomButton(
                systemImage: "square.and.arrow.up",
                label: "Share",
                identifier: "drome.nowplaying.share",
                disabled: player.current?.song == nil
            ) {
                if let song = player.current?.song {
                    SongShare.present(song: song)
                }
            }
        }
        .padding(.vertical, 10)
    }

    private func standardBottomButton(
        systemImage: String,
        tint: Color = Color.white.opacity(0.6),
        label: String,
        identifier: String,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let side = min(max(bottomBarIconSide, 20), 28)
        return Button(action: action) {
            Image(systemName: systemImage)
                .resizable()
                .scaledToFit()
                .frame(width: side, height: side)
                // list.bullet is short and square.and.arrow.up is narrow in
                // the shared box. Scale those two so the ink matches.
                .scaleEffect(bottomGlyphScale(systemImage))
                .foregroundStyle(tint)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

    /// SF Symbols fitted in one square still don't share visual weight.
    /// Queue (`list.bullet`) is short; Share (`square.and.arrow.up`) is narrow.
    private func bottomGlyphScale(_ systemImage: String) -> CGFloat {
        switch systemImage {
        case "list.bullet", "square.and.arrow.up":
            return 1.25
        default:
            return 1
        }
    }

    private var lyricsPane: some View {
        Group {
            if let song = player.current?.song {
                LyricsView(song: song)
            } else {
                EmptyStateView(title: "Nothing playing")
            }
        }
        .overlay(alignment: .top) {
            VStack(spacing: 6) {
                SingAlongStatusBanner(controller: session.singAlong)
                SingAlongVocalControl(controller: session.singAlong)
            }
        }
    }

    private var stableDuration: Double {
        let meta = TimeInterval(player.current?.song.duration ?? 0)
        let resolved = PlaybackResilience.reconciledDuration(
            metadata: meta,
            reported: clock.duration,
            elapsed: clock.elapsed,
            current: clock.duration)
        return resolved > 0.5 ? resolved : 0.1
    }

    private var shuffleColor: Color {
        switch player.shuffleMode {
        case .off: return Color.white.opacity(0.45)
        case .smart, .random: return DromeTheme.accent
        }
    }

    private func cleaned(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func flash(_ message: String) {
        flashMessage = message
        Task {
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            if flashMessage == message { flashMessage = nil }
        }
    }
}

/// Album-tinted Now Playing wash. Two full layers crossfade so color and blur
/// morph together instead of snapping under a fixed black gradient.
enum NowPlayingBackdrop {
    struct Layer: Equatable {
        var url: URL? = nil
        var wash: Color = Color(red: 0.12, green: 0.12, blue: 0.14)
    }

    private static let defaultWash = Color(red: 0.12, green: 0.12, blue: 0.14)
    /// Serializes wash cache + dedupes concurrent prefetches (was crashing with NSLock).
    private static let washStore = WashStore()

    private actor WashStore {
        private var cache: [String: Color] = [:]
        private var inflight: [String: Task<Color, Never>] = [:]

        func washColor(for url: URL?) async -> Color {
            guard let url else { return NowPlayingBackdrop.defaultWash }
            let key = url.absoluteString
            if let cached = cache[key] { return cached }
            if let existing = inflight[key] { return await existing.value }

            let task = Task<Color, Never> {
                var image = ImageLoader.shared.previewImage(for: url)
                if image == nil {
                    image = await ImageLoader.shared.image(for: url)
                }
                guard let image else { return NowPlayingBackdrop.defaultWash }
                return NowPlayingBackdrop.averageColor(from: image)
            }
            inflight[key] = task
            let color = await task.value
            inflight.removeValue(forKey: key)
            cache[key] = color
            if cache.count > 64 {
                cache.removeAll(keepingCapacity: true)
                cache[key] = color
            }
            return color
        }

        func prefetch(urls: [URL?]) {
            for url in urls.compactMap({ $0 }) {
                Task(priority: .utility) { _ = await washColor(for: url) }
            }
        }
    }

    struct Body: View {
        let front: Layer
        let back: Layer
        let frontOpacity: Double

        var body: some View {
            ZStack {
                Color.black
                layer(back)
                layer(front)
                    .opacity(frontOpacity)
                // Keep controls readable without killing the album color.
                LinearGradient(
                    colors: [
                        .black.opacity(0.05),
                        .black.opacity(0.35),
                        .black.opacity(0.88)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            // Decorative wash only — never expose music.note / "Song" to VoiceOver.
            .accessibilityHidden(true)
            .accessibilityElement(children: .ignore)
        }

        @ViewBuilder
        private func layer(_ layer: Layer) -> some View {
            ZStack {
                // Soft color field from the cover.
                RadialGradient(
                    colors: [
                        layer.wash.opacity(0.95),
                        layer.wash.opacity(0.35),
                        .black.opacity(0.9)
                    ],
                    center: .top,
                    startRadius: 20,
                    endRadius: 520
                )
                LinearGradient(
                    colors: [
                        layer.wash.opacity(0.75),
                        layer.wash.opacity(0.22),
                        .clear
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                if let url = layer.url {
                    RemoteImage(url: url, holdImageWhileLoading: true)
                        .scaledToFill()
                        .frame(minWidth: 1, minHeight: 1)
                        .clipped()
                        .blur(radius: 72)
                        .opacity(0.42)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    static func washColor(for url: URL?) async -> Color {
        await washStore.washColor(for: url)
    }

    /// Warm wash colors for neighbors so the next crossfade starts immediately.
    static func prefetchWash(for urls: [URL?]) {
        Task(priority: .utility) {
            await washStore.prefetch(urls: urls)
        }
    }

    /// Slightly saturated average so washes read as color, not mud.
    private static func averageColor(from image: UIImage) -> Color {
        guard let sample = image.preparingThumbnail(of: CGSize(width: 24, height: 24)),
              let cg = sample.cgImage else {
            return defaultWash
        }
        let w = cg.width, h = cg.height
        guard w > 0, h > 0 else {
            return defaultWash
        }
        var data = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(
            data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else {
            return defaultWash
        }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

        var r = 0.0, g = 0.0, b = 0.0, weight = 0.0
        for i in stride(from: 0, to: data.count, by: 4) {
            let pr = Double(data[i]) / 255
            let pg = Double(data[i + 1]) / 255
            let pb = Double(data[i + 2]) / 255
            // Skip near-black / near-white pixels so art edges don't mute the wash.
            let luma = 0.2126 * pr + 0.7152 * pg + 0.0722 * pb
            guard luma > 0.08, luma < 0.92 else { continue }
            let sat = max(pr, pg, pb) - min(pr, pg, pb)
            let sampleWeight = 0.35 + sat * 1.65
            r += pr * sampleWeight
            g += pg * sampleWeight
            b += pb * sampleWeight
            weight += sampleWeight
        }
        guard weight > 0 else {
            return defaultWash
        }
        r /= weight; g /= weight; b /= weight
        // Lift midtones a bit so dark covers still tint the room.
        let lift: (Double) -> Double = { min(1, $0 * 0.78 + 0.12) }
        return Color(red: lift(r), green: lift(g), blue: lift(b))
    }
}

private struct ConditionalDismissGesture<G: Gesture>: ViewModifier {
    let enabled: Bool
    let gesture: G

    func body(content: Content) -> some View {
        // Always attach the same modifier tree. Branching on `enabled` remounts
        // Now Playing (and RemoteImage state), which flashes the album art away
        // the instant dismiss commits.
        content.simultaneousGesture(gesture, including: enabled ? .all : .none)
    }
}

/// Play glyph for the accessibility transport. `@ScaledMetric` lives here so it
/// reads the transport's capped Dynamic Type, not the screen's AX5 size.
private struct AccessibilityPlayIcon: View {
    var playing: Bool
    @ScaledMetric(relativeTo: .title) private var glyph: CGFloat = 44

    var body: some View {
        Image(systemName: playing ? "pause.fill" : "play.fill")
            .font(.system(size: glyph))
            .foregroundStyle(.white)
            .frame(minWidth: 56, minHeight: 56)
            .contentShape(Rectangle())
    }
}

private struct ScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Stable action sheet for Now Playing — avoids SwiftUI `Menu` flicker while
/// the playhead publishes updates.
struct NowPlayingMoreSheet: View {
    let song: Song
    @Binding var isPresented: Bool
    var onAddToPlaylist: () -> Void

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var rotation: RotationManager
    @EnvironmentObject private var downloads: DownloadManager
    @State private var mixBusy = false
    @State private var steering = StationSteeringStore.current

    var body: some View {
        NavigationStack {
            List {
                if song.isPreview {
                    Section {
                        Text("Thirty-second preview — use + next to the title to add it to your wishlist.")
                            .font(.caption)
                            .foregroundStyle(DromeTheme.muted)
                            .listRowBackground(DromeTheme.elevated)
                    } header: {
                        Text("Preview")
                    }
                } else {
                Section {
                    Button {
                        Task { await startInstantMix(save: false) }
                    } label: {
                        Label(
                            mixBusy ? "Starting Instant Mix…" : "Instant Mix",
                            systemImage: "antenna.radiowaves.left.and.right"
                        )
                    }
                    .disabled(mixBusy)
                    .accessibilityIdentifier("drome.nowplaying.instant-mix")
                    .listRowBackground(DromeTheme.elevated)

                    Button {
                        Task { await startInstantMix(save: true) }
                    } label: {
                        Label("Instant Mix & Save Playlist", systemImage: "square.and.arrow.down")
                    }
                    .disabled(mixBusy)
                    .listRowBackground(DromeTheme.elevated)
                } header: {
                    Text("Radio")
                }

                Section("Station steering") {
                    ForEach(StationSteering.allCases) { mode in
                        Button {
                            steering = mode
                            StationSteeringStore.current = mode
                            player.rerollAutoplayQueue()
                        } label: {
                            HStack {
                                Text(mode.title)
                                Spacer()
                                if steering == mode {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(DromeTheme.accent)
                                }
                            }
                        }
                        .listRowBackground(DromeTheme.elevated)
                    }
                }

                Section {
                    if let route = SongNavigation.albumRoute(for: song) {
                        Button {
                            isPresented = false
                            LibraryRouteBridge.open(.album(route))
                        } label: {
                            Label("View Album", systemImage: "square.stack")
                        }
                        .listRowBackground(DromeTheme.elevated)
                    }

                    let artistRoutes = SongNavigation.artistRoutes(for: song)
                    if artistRoutes.count > 1 {
                        ForEach(artistRoutes) { route in
                            Button {
                                isPresented = false
                                LibraryRouteBridge.open(.artist(route))
                            } label: {
                                Label(route.name, systemImage: "person.wave.2")
                            }
                            .listRowBackground(DromeTheme.elevated)
                        }
                    } else if let route = artistRoutes.first ?? SongNavigation.artistRoute(for: song) {
                        Button {
                            isPresented = false
                            LibraryRouteBridge.open(.artist(route))
                        } label: {
                            Label("View Artist", systemImage: "person.wave.2")
                        }
                        .listRowBackground(DromeTheme.elevated)
                    }
                }

                Section {
                    Button {
                        isPresented = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            onAddToPlaylist()
                        }
                    } label: {
                        Label("Add to Playlist", systemImage: "text.badge.plus")
                    }
                    .listRowBackground(DromeTheme.elevated)

                    if downloads.isDownloaded(song.id) {
                        Button(role: .destructive) {
                            downloads.remove(songId: song.id)
                            isPresented = false
                        } label: {
                            Label("Remove Download", systemImage: "trash")
                        }
                        .listRowBackground(DromeTheme.elevated)
                    } else if downloads.isBusy(song.id) {
                        Button(role: .destructive) {
                            downloads.cancel(songId: song.id)
                            isPresented = false
                        } label: {
                            Label("Cancel Download", systemImage: "xmark.circle")
                        }
                        .listRowBackground(DromeTheme.elevated)
                    } else {
                        Button {
                            downloads.download([song])
                            isPresented = false
                        } label: {
                            Label("Download", systemImage: "arrow.down.circle")
                        }
                        .listRowBackground(DromeTheme.elevated)
                    }

                    Button {
                        SongShare.present(song: song)
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    .listRowBackground(DromeTheme.elevated)

                    Button {
                        if player.sharePlayActive {
                            player.leaveSharePlay()
                        } else {
                            player.startSharePlay()
                        }
                        isPresented = false
                    } label: {
                        Label(
                            player.sharePlayActive ? "Leave Jam" : "Start a Jam (SharePlay)",
                            systemImage: "shareplay")
                    }
                    .listRowBackground(DromeTheme.elevated)

                    if player.isNonstop {
                        Button {
                            player.dislikeNonstopSong()
                            isPresented = false
                        } label: {
                            Label("Not for this station", systemImage: "hand.thumbsdown")
                        }
                        .listRowBackground(DromeTheme.elevated)
                    }

                    if rotation.contains(song.id) {
                        Button {
                            Task {
                                await rotation.remove(song, manual: true)
                                isPresented = false
                            }
                        } label: {
                            Label("Remove from Out of Rotation", systemImage: "lock.open")
                        }
                        .listRowBackground(DromeTheme.elevated)
                    } else {
                        Button {
                            Task {
                                await rotation.add(song, manual: true)
                                isPresented = false
                            }
                        } label: {
                            Label("Add to Out of Rotation", systemImage: "lock")
                        }
                        .listRowBackground(DromeTheme.elevated)
                    }

                    Button {
                        player.rerollAutoplayQueue()
                        isPresented = false
                    } label: {
                        Label("Reroll Autoplay", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .listRowBackground(DromeTheme.elevated)

                    Button {
                        player.autoplayEnabled.toggle()
                        isPresented = false
                    } label: {
                        Label(player.autoplayEnabled ? "Turn Autoplay Off" : "Turn Autoplay On",
                              systemImage: "infinity")
                    }
                    .listRowBackground(DromeTheme.elevated)
                }
                } // !isPreview
            }
            .scrollContentBackground(.hidden)
            .background(DromeTheme.background)
            .navigationTitle("More")
            .navigationBarTitleDisplayMode(.inline)
            .accessibilityIdentifier("drome.nowplaying.more.sheet")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    DromeSheetCloseButton { isPresented = false }
                }
            }
            .tint(.white)
        }
        .preferredColorScheme(.dark)
    }

    private func startInstantMix(save: Bool) async {
        mixBusy = true
        defer { mixBusy = false }
        let songs = await InstantMix.songs(from: song, client: session.client)
        guard songs.count > 1 else { return }
        let context = PlaybackContext(label: "Instant Mix", kind: .mix)
        // Same seed that's already under the playhead → keep audio seamless and
        // only rewrite Up Next (don't rebuild AVPlayer / restart the track).
        if player.current?.song.id == song.id {
            player.adoptUpcomingMix(songs, context: context)
        } else {
            player.play(songs, startAt: 0, context: context)
        }
        if save {
            let name = "Instant Mix · \(song.artist ?? song.title)"
            _ = try? await InstantMix.saveAsPlaylist(name: name, songs: songs, client: session.client)
        }
        isPresented = false
    }
}

// MARK: - Karaoke (sing-along) controls

/// Mic toggle beside the Song/Lyrics picker. Lit while karaoke is on.
private struct SingAlongToggle: View {
    @ObservedObject var controller: SingAlongController

    var body: some View {
        Button {
            controller.toggle()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } label: {
            Image(systemName: controller.isEnabled ? "music.mic.circle.fill" : "music.mic.circle")
                .font(.title2)
                .foregroundStyle(controller.isEnabled ? DromeTheme.accent : Color.white.opacity(0.7))
                .overlay { preparingRing }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Karaoke")
        .accessibilityValue(controller.isEnabled ? "On" : "Off")
        .accessibilityHint("Plays this song with the vocals removed")
        .accessibilityIdentifier("drome.nowplaying.karaoke")
    }

    /// A ring around the mic while the vocals are being removed: fills with
    /// the companion's progress, or spins while queued.
    @ViewBuilder
    private var preparingRing: some View {
        if case let .preparing(progress, _) = controller.phase {
            if let progress, progress > 0 {
                Circle()
                    .trim(from: 0, to: min(1, progress))
                    .stroke(DromeTheme.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(-4)
                    .animation(.easeOut(duration: 0.4), value: progress)
            } else {
                SpinningArc()
            }
        } else if case .checking = controller.phase {
            SpinningArc()
        }
    }
}

private struct SpinningArc: View {
    @State private var spin = false

    var body: some View {
        Circle()
            .trim(from: 0, to: 0.28)
            .stroke(DromeTheme.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            .padding(-4)
            .rotationEffect(.degrees(spin ? 360 : 0))
            .animation(.linear(duration: 1).repeatForever(autoreverses: false), value: spin)
            .onAppear { spin = true }
    }
}

/// "Removing vocals… 42%" / failure note over the top of the lyrics.
private struct SingAlongStatusBanner: View {
    @ObservedObject var controller: SingAlongController

    var body: some View {
        Group {
            if let line = controller.statusLine {
                HStack(spacing: 8) {
                    if case .preparing = controller.phase {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white)
                    } else if case .checking = controller.phase {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white)
                    }
                    Text(line)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.horizontal, 24)
                .padding(.top, 4)
                .transition(.opacity.combined(with: .move(edge: .top)))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("drome.lyrics.karaoke-status")
            }
        }
        .animation(.easeOut(duration: 0.2), value: controller.statusLine)
    }
}

/// "Vocals" stops (No vocals · 20% · 45% · Original) while karaoke is on.
/// Applies on release, not per drag tick — each stop is a source swap.
private struct SingAlongVocalControl: View {
    @ObservedObject var controller: SingAlongController
    @State private var dragIndex: Double?

    private var stops: [Int] { controller.levelStops }

    private var currentIndex: Double {
        let level = controller.vocalLevel
        let idx = stops.lastIndex(where: { $0 <= level }) ?? 0
        return Double(idx)
    }

    private var shownLevel: Int {
        let idx = Int((dragIndex ?? currentIndex).rounded())
        return stops[min(max(idx, 0), stops.count - 1)]
    }

    var body: some View {
        Group {
            if controller.isEnabled, controller.phase == .on, stops.count > 1 {
                HStack(spacing: 10) {
                    Image(systemName: "music.mic")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.white.opacity(0.7))
                    Slider(
                        value: Binding(
                            get: { dragIndex ?? currentIndex },
                            set: { dragIndex = $0 }),
                        in: 0...Double(stops.count - 1),
                        step: 1,
                        onEditingChanged: { editing in
                            guard !editing else { return }
                            let level = shownLevel
                            dragIndex = nil
                            controller.setVocalLevel(level)
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        })
                        .tint(DromeTheme.accent)
                        .frame(maxWidth: 160)
                    Text(SingAlongController.label(forLevel: shownLevel))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .frame(minWidth: 78, alignment: .leading)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.top, 4)
                .transition(.opacity.combined(with: .move(edge: .top)))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Vocals")
                .accessibilityValue(SingAlongController.label(forLevel: shownLevel))
                .accessibilityAdjustableAction { direction in
                    let idx = Int(currentIndex)
                    let next = direction == .increment ? idx + 1 : idx - 1
                    guard stops.indices.contains(next) else { return }
                    controller.setVocalLevel(stops[next])
                }
                .accessibilityIdentifier("drome.lyrics.karaoke-vocals")
            }
        }
        .animation(.easeOut(duration: 0.2), value: controller.phase)
    }
}
