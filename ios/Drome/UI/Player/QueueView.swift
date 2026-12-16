import SwiftUI
import UIKit

struct QueueView: View {
    @EnvironmentObject private var player: PlayerEngine
    @Environment(\.dismiss) private var dismiss
    @StateObject private var songNavigator = SongNavigator()
    @State private var drag: HandleDrag?
    @State private var showJamSheet = false

    var body: some View {
        NavigationStack(path: $songNavigator.path) {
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
            .navigationTitle("Queue")
            .navigationBarTitleDisplayMode(.inline)
            .accessibilityIdentifier("drome.queue.screen")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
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

/// Close for the queue sheet.
///
/// Sleep, EQ, and Connect use `DromeSheetCloseButton`. This path-based
/// `NavigationStack` turns that control (`Button` + `systemImage` +
/// `iconOnly`) into a system image item: about 41×42pt and absent from the
/// accessibility tree. A `Button` whose label is the 46pt frame stays the
/// hit target and is exposed with the label "Close".
private struct QueueSheetCloseButton: View {
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 46, height: 46)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .fixedSize()
        .accessibilityLabel("Close")
        .accessibilityAddTraits(.isButton)
        .accessibilityRespondsToUserInteraction(true)
    }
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
