import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct QueueView: View {
    /// Shown in a pane of the iPad / Mac window (Up Next beside the page, or
    /// beside the cover in Now Playing) rather than in its own sheet. The pane
    /// gets a header row instead of a navigation bar, so nothing lands in the
    /// Mac's window toolbar, and albums and artists open in the page.
    var embedded = false
    /// The embedded header's title ("Up Next"), when the pane has no other.
    var paneTitle: String? = nil
    /// Hides the pane: an × at the end of the embedded header.
    var closePane: (() -> Void)? = nil

    @EnvironmentObject private var player: PlayerEngine
    @Environment(\.dismiss) private var dismiss
    @StateObject private var songNavigator = SongNavigator()
    @State private var drag: HandleDrag?
    @State private var showJamSheet = false

    var body: some View {
        if embedded {
            embeddedQueue
        } else {
            sheetQueue
        }
    }

    private var embeddedQueue: some View {
        queueList
            .safeAreaInset(edge: .top, spacing: 0) { paneHeader }
            .sheet(isPresented: $showJamSheet) {
                JamSessionSheet()
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .onAppear {
                songNavigator.externalHandler = { LibraryRouteBridge.open($0) }
            }
            .environmentObject(songNavigator)
            .environment(\.songNavigator, songNavigator)
            .accessibilityIdentifier("drome.queue.screen")
    }

    /// The pane's title with Jam and Clear (the sheet's navigation-bar
    /// buttons) and its close button.
    private var paneHeader: some View {
        HStack(spacing: 8) {
            if let paneTitle {
                Text(paneTitle)
                    .font(DromeTheme.sectionFont)
                    .foregroundStyle(DromeTheme.ink)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Button(action: openJam) {
                Image(systemName: "shareplay")
                    .font(.system(size: 13, weight: .bold))
                    .frame(width: 28, height: 28)
                    .background(DromeTheme.elevated2, in: Circle())
            }
            .help(player.sharePlayActive ? "Jam" : "Start a Jam")
            .accessibilityLabel(player.sharePlayActive ? "Jam" : "Start Jam")
            .accessibilityIdentifier("drome.shareplay.queue-entry")
            Button { player.clearQueue() } label: {
                Text("Clear")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 11)
                    .frame(height: 28)
                    .background(DromeTheme.elevated2, in: Capsule())
            }
            .disabled(player.userQueue.isEmpty && player.contextQueue.isEmpty)
            .opacity(player.userQueue.isEmpty && player.contextQueue.isEmpty ? 0.45 : 1)
            .help("Clear Up Next")
            .accessibilityIdentifier("drome.queue.clear")
            if let closePane {
                Button(action: closePane) {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .frame(width: 28, height: 28)
                        .background(DromeTheme.elevated2, in: Circle())
                }
                .help("Hide Up Next")
                .accessibilityLabel("Hide Up Next")
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(DromeTheme.muted)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(DromeTheme.background)
    }

    private func openJam() {
        if player.jamPhase == .idle && !player.sharePlayActive && !player.isEligibleForSharePlay {
            player.startSharePlay()
        } else {
            showJamSheet = true
        }
    }

    private var sheetQueue: some View {
        NavigationStack(path: $songNavigator.path) {
            queueList
            .navigationTitle("Queue")
            .navigationBarTitleDisplayMode(.inline)
            // Root of a path stack still installs back-button accessibility.
            // Hiding it leaves the leading slot for Close. Pushed album and
            // artist pages keep their own Back button.
            .navigationBarBackButtonHidden(true)
            .accessibilityIdentifier("drome.queue.screen")
            .toolbar {
                // `.cancellationAction` on this path-based stack is bridged
                // as a system image bar item: the glass xmark is drawn, and
                // the SwiftUI button (frame, label, identifier) is dropped
                // from the accessibility tree. Leading placement does not
                // take that path. Sleep, EQ, and Connect stay on
                // `.cancellationAction` because their stacks are not path-based.
                ToolbarItem(placement: .topBarLeading) {
                    QueueSheetCloseButton { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        if player.jamPhase == .idle && !player.sharePlayActive && !player.isEligibleForSharePlay {
                            player.startSharePlay()
                        } else {
                            showJamSheet = true
                        }
                    } label: {
                        Image(systemName: "shareplay")
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel(player.sharePlayActive ? "Jam" : "Start Jam")
                    .accessibilityIdentifier("drome.shareplay.queue-entry")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Clear", role: .destructive) { player.clearQueue() }
                        .disabled(player.userQueue.isEmpty && player.contextQueue.isEmpty)
                        .accessibilityIdentifier("drome.queue.clear")
                }
            }
            .tint(.white)
            .sheet(isPresented: $showJamSheet) {
                JamSessionSheet()
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .navigationDestination(for: SongNavigation.AlbumRoute.self) { route in
                AlbumDetailView(albumID: route.albumId, placeholder: route.album)
            }
            .navigationDestination(for: SongNavigation.ArtistRoute.self) { route in
                ArtistDetailView(artistID: route.artistId, placeholderName: route.name)
            }
        }
        .environmentObject(songNavigator)
        .environment(\.songNavigator, songNavigator)
        .preferredColorScheme(.dark)
    }

    private var queueList: some View {
        List {
            if player.jamPhase != .idle || player.sharePlayActive || player.isEligibleForSharePlay {
                Section {
                    Button {
                        if player.jamPhase == .idle && !player.sharePlayActive {
                            player.startSharePlay()
                        } else {
                            showJamSheet = true
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "shareplay")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(player.sharePlayActive ? "Shared queue" : "Start a Jam")
                                    .font(.body.weight(.semibold))
                                Text(JamSessionReducer.bannerTitle(
                                    phase: player.jamPhase,
                                    participantCount: max(player.jamParticipants.count, player.sharePlayParticipantCount),
                                    startedHere: player.jamStartedHere,
                                    eligible: player.isEligibleForSharePlay,
                                    endedReason: player.jamPhase == .ended ? "Jam ended" : nil))
                                    .font(.caption)
                                    .foregroundStyle(DromeTheme.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                            JamAvatarStack(participants: player.jamParticipants)
                        }
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("drome.shareplay.queue-banner")
                    .listRowBackground(DromeTheme.elevated)
                }
            }

            if let current = player.current {
                Section("Now playing") {
                    HStack(spacing: 8) {
                        SongRow(song: current.song, showAlbum: true, enablesSwipeActions: false, playsOnTap: false)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if player.sharePlayActive || player.jamPhase == .synced || player.jamPhase == .reconnecting,
                           let initial = player.jamAddedByInitial(for: current.song) {
                            JamAddedByBadge(initial: initial, name: player.jamAddedByName(for: current.song))
                                .accessibilityIdentifier("drome.shareplay.added-by.now")
                        }
                    }
                    .listRowBackground(DromeTheme.elevated)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                }
            }

            if !player.userQueue.isEmpty {
                Section(player.sharePlayActive ? "Shared queue" : "Next in queue") {
                    ForEach(Array(player.userQueue.enumerated()), id: \.element.id) { index, item in
                        queueRow(item, index: index, inUserQueue: true)
                    }
                }
            }

            if !player.contextQueue.isEmpty {
                Section {
                    ForEach(Array(player.contextQueue.enumerated()), id: \.element.id) { index, item in
                        queueRow(item, index: index, inUserQueue: false, showsAutoplay: true)
                    }
                } header: {
                    Text(contextHeader)
                }
            }

            if player.userQueue.isEmpty && player.contextQueue.isEmpty {
                EmptyStateView(title: "Queue is empty",
                               message: player.sharePlayActive
                               ? "Anyone in the jam can add songs with Play Next."
                               : "Add songs with Play Next or Add to Queue.")
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(DromeTheme.background)
        .scrollDisabled(drag != nil)
    }

    @ViewBuilder
    private func queueRow(_ item: QueueItem, index: Int, inUserQueue: Bool,
                          showsAutoplay: Bool = false) -> some View {
        HStack(spacing: 4) {
            SongRow(
                song: item.song,
                showAlbum: true,
                trailing: showsAutoplay && item.isAutoplay
                    ? AnyView(Image(systemName: "infinity")
                        .font(.caption)
                        .foregroundStyle(DromeTheme.muted))
                    : nil,
                enablesSwipeActions: false
            ) {
                player.jump(to: item)
            }

            if player.sharePlayActive || player.jamPhase == .synced || player.jamPhase == .reconnecting,
               let initial = player.jamAddedByInitial(for: item.song) {
                JamAddedByBadge(initial: initial, name: player.jamAddedByName(for: item.song))
                    .accessibilityIdentifier("drome.shareplay.added-by.\(index)")
            }

            // The glyph is ~18pt. Medium detents scale the sheet by about 4%,
            // so a 46pt-wide slot measures at least 44pt on screen.
            Color.clear
                .frame(width: 46, height: 48)
                .overlay {
                    Image(systemName: "line.3.horizontal")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(DromeTheme.muted)
                        .accessibilityHidden(true)
                }
                .overlay {
                    QueueDragHandle(
                        onBegan: {
                            drag = HandleDrag(id: item.id, origin: index, inUserQueue: inUserQueue)
                        },
                        onChanged: { translationY in
                            guard let drag, drag.id == item.id else { return }
                            let count = drag.inUserQueue ? player.userQueue.count : player.contextQueue.count
                            guard count > 0 else { return }
                            let target = min(max(0, drag.origin + Int((translationY / 64).rounded())), count - 1)
                            player.moveQueueItem(id: drag.id, toIndex: target, inUserQueue: drag.inUserQueue)
                        },
                        onEnded: {
                            drag = nil
                        }
                    )
                }
                .contentShape(Rectangle())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Reorder")
                .accessibilityAddTraits(.isButton)
        }
        .opacity(drag?.id == item.id ? 0.72 : 1)
        .listRowBackground(DromeTheme.background)
        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 4))
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                player.removeFromQueue(item)
            } label: {
                Label("Remove", systemImage: "trash")
            }
            // The queue sheet tints everything white for its toolbar, which
            // turned this into a white-on-white button.
            .tint(.red)
        }
    }

    private var contextHeader: String {
        if player.sharePlayActive {
            return "Shared queue"
        }
        if let label = player.context?.label {
            return "Next from: \(label)"
        }
        return "Next"
    }
}

#if os(macOS)
/// Close for the queue sheet. The Mac has no navigation-bar bridging
/// quirks, so it is a plain SwiftUI button with the same label and id.
private struct QueueSheetCloseButton: View {
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 13, weight: .semibold))
        }
        .help("Close")
        .accessibilityLabel("Close")
        .accessibilityIdentifier("drome.queue.close")
    }
}

private struct HandleDrag {
    var id: UUID
    var origin: Int
    var inUserQueue: Bool
}

/// The grip reorders with a plain drag on the Mac: lists there scroll with
/// the wheel / trackpad, so a drag never competes with scrolling.
private struct QueueDragHandle: View {
    var onBegan: () -> Void
    var onChanged: (CGFloat) -> Void
    var onEnded: () -> Void
    @State private var dragging = false

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        if !dragging {
                            dragging = true
                            onBegan()
                        }
                        onChanged(value.translation.height)
                    }
                    .onEnded { _ in
                        dragging = false
                        onEnded()
                    })
    }
}
#else
/// Close for the queue sheet.
///
/// Sleep, EQ, and Connect use `DromeSheetCloseButton` on a plain
/// `NavigationStack`, so that control stays a SwiftUI button labeled
/// "Close" at 46×46. This sheet is `NavigationStack(path:)`. UIKit then
/// turns a single symbol `Button` — including one whose label is the
/// 46pt frame — into a system image bar item. The glass xmark still
/// draws (about 38pt), but the item is left out of the accessibility
/// tree, so the frame and the "Close" label never show up.
///
/// A `UIButton` is not a symbol button, so the stack hosts it instead of
/// replacing it. The bar still draws the glass circle. The button is the
/// accessibility element: label "Close", identifier `drome.queue.close`,
/// at least 46×46 before the medium detent's scale.
private struct QueueSheetCloseButton: UIViewRepresentable {
    var action: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    func makeUIView(context: Context) -> QueueCloseUIButton {
        let button = QueueCloseUIButton(frame: .zero)
        button.addTarget(context.coordinator, action: #selector(Coordinator.tap), for: .touchUpInside)
        return button
    }

    func updateUIView(_ button: QueueCloseUIButton, context: Context) {
        context.coordinator.action = action
        button.exposeInNavigationBar()
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: QueueCloseUIButton,
        context: Context
    ) -> CGSize? {
        _ = proposal
        return CGSize(width: QueueCloseUIButton.side, height: QueueCloseUIButton.side)
    }

    final class Coordinator: NSObject {
        var action: () -> Void

        init(action: @escaping () -> Void) {
            self.action = action
        }

        @objc func tap() {
            action()
        }
    }
}

/// 46×46 xmark. The navigation bar supplies the grey glass circle; this
/// view supplies the glyph and the accessibility element the bar item was
/// dropping.
private final class QueueCloseUIButton: UIButton {
    static let side: CGFloat = 46
    /// On-screen minimum. Layout is `side` so the medium detent's ~4% scale still clears this.
    static let minimumHit: CGFloat = 44

    override init(frame: CGRect) {
        super.init(frame: CGRect(x: 0, y: 0, width: Self.side, height: Self.side))
        let symbol = UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
        setImage(UIImage(systemName: "xmark", withConfiguration: symbol), for: .normal)
        tintColor = .white
        backgroundColor = .clear
        contentHorizontalAlignment = .center
        contentVerticalAlignment = .center
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
        isAccessibilityElement = true
        accessibilityLabel = "Close"
        accessibilityIdentifier = "drome.queue.close"
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: Self.side, height: Self.side)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        intrinsicContentSize
    }

    override var isAccessibilityElement: Bool {
        get { true }
        set { super.isAccessibilityElement = true }
    }

    override var accessibilityElementsHidden: Bool {
        get { false }
        set { }
    }

    override var accessibilityLabel: String? {
        get { "Close" }
        set { super.accessibilityLabel = "Close" }
    }

    override var accessibilityIdentifier: String? {
        get { "drome.queue.close" }
        set { super.accessibilityIdentifier = "drome.queue.close" }
    }

    override var accessibilityTraits: UIAccessibilityTraits {
        get { .button }
        set { super.accessibilityTraits = .button }
    }

    /// Screen frame XCUITest and VoiceOver use. A system image item was
    /// measuring about 38pt. Keep the circle's center and grow a short
    /// frame up to 44×44. A 46pt layout already clears that after the
    /// medium detent's scale, so this does not change that frame.
    override var accessibilityFrame: CGRect {
        get {
            guard window != nil else { return super.accessibilityFrame }
            let frame = UIAccessibility.convertToScreenCoordinates(bounds, in: self)
            guard frame.width > 1, frame.height > 1 else { return frame }
            let width = max(frame.width, Self.minimumHit)
            let height = max(frame.height, Self.minimumHit)
            guard width != frame.width || height != frame.height else { return frame }
            return CGRect(
                x: frame.midX - width / 2,
                y: frame.midY - height / 2,
                width: width,
                height: height)
        }
        set { super.accessibilityFrame = newValue }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        exposeInNavigationBar()
        guard window != nil, !didScheduleLateExpose else { return }
        didScheduleLateExpose = true
        DispatchQueue.main.async { [weak self] in
            self?.exposeInNavigationBar()
        }
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        exposeInNavigationBar()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        exposeInNavigationBar()
    }

    /// The glass platter around a custom bar item hides its contents from
    /// the accessibility tree. Clear that on the views between this button
    /// and the navigation bar. A short platter that publishes its own
    /// element list gets the default subview walk instead, so this button
    /// is included. The bar and the window are left alone.
    func exposeInNavigationBar() {
        guard window != nil, !isExposing else { return }
        isExposing = true
        defer { isExposing = false }

        var ancestor = superview
        var hops = 0
        while let view = ancestor, hops < 6 {
            hops += 1
            if view is UINavigationBar || view is UIWindow { break }
            if view.accessibilityElementsHidden {
                view.accessibilityElementsHidden = false
            }
            if view.bounds.height > 0, view.bounds.height < 200,
               let elements = view.accessibilityElements,
               !elements.contains(where: { ($0 as AnyObject) === self }) {
                view.accessibilityElements = nil
            }
            ancestor = view.superview
        }
    }

    private var isExposing = false
    private var didScheduleLateExpose = false
}

private struct HandleDrag {
    var id: UUID
    var origin: Int
    var inUserQueue: Bool
}

/// Vertical-only pan that beats the list scroll view, so the grip reorders
/// instead of scrolling. Horizontal pans fail immediately so swipe-to-delete
/// still works.
private struct QueueDragHandle: UIViewRepresentable {
    var onBegan: () -> Void
    var onChanged: (CGFloat) -> Void
    var onEnded: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onBegan: onBegan, onChanged: onChanged, onEnded: onEnded)
    }

    func makeUIView(context: Context) -> UIView {
        let view = AttachView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true
        view.isAccessibilityElement = false
        let pan = UIPanGestureRecognizer(target: context.coordinator,
                                         action: #selector(Coordinator.handlePan(_:)))
        pan.delegate = context.coordinator
        pan.cancelsTouchesInView = true
        pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)
        context.coordinator.pan = pan
        view.onAttached = { [weak pan] host in
            guard let pan else { return }
            var node: UIView? = host.superview
            while let current = node {
                if let scroll = current as? UIScrollView {
                    scroll.panGestureRecognizer.require(toFail: pan)
                    break
                }
                node = current.superview
            }
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onBegan = onBegan
        context.coordinator.onChanged = onChanged
        context.coordinator.onEnded = onEnded
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onBegan: () -> Void
        var onChanged: (CGFloat) -> Void
        var onEnded: () -> Void
        weak var pan: UIPanGestureRecognizer?

        init(onBegan: @escaping () -> Void,
             onChanged: @escaping (CGFloat) -> Void,
             onEnded: @escaping () -> Void) {
            self.onBegan = onBegan
            self.onChanged = onChanged
            self.onEnded = onEnded
        }

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            switch gesture.state {
            case .began:
                onBegan()
            case .changed:
                onChanged(gesture.translation(in: gesture.view).y)
            default:
                onEnded()
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let velocity = pan.velocity(in: pan.view)
            return abs(velocity.y) > abs(velocity.x)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            false
        }
    }
}

private final class AttachView: UIView {
    var onAttached: ((UIView) -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onAttached?(self)
        }
    }
}
#endif
