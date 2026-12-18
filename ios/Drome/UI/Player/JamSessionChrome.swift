import SwiftUI

#if os(iOS) || os(macOS)

/// FaceTime jam chrome: who's listening, who added a song, and whether the
/// group is connecting, synced, reconnecting, or done.
struct JamSessionPill: View {
    @EnvironmentObject private var player: PlayerEngine
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var showSheet: Bool

    var body: some View {
        let stacked = dynamicTypeSize >= .xxxLarge
        Group {
            if stacked {
                VStack(alignment: .leading, spacing: 8) {
                    statusRow
                    actionRow
                }
            } else {
                HStack(spacing: 8) {
                    statusRow
                    Spacer(minLength: 4)
                    actionRow
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background(pillFill, in: Capsule())
        .padding(.horizontal, 20)
        .opacity(dimmed ? 0.45 : 1)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("drome.shareplay.banner")
    }

    private var statusRow: some View {
        Button {
            primaryTap()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "shareplay")
                    .font(.caption.weight(.bold))
                    .accessibilityHidden(true)
                if !player.jamParticipants.isEmpty {
                    JamAvatarStack(participants: player.jamParticipants)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                        .minimumScaleFactor(0.8)
                        .multilineTextAlignment(.leading)
                        .accessibilityIdentifier(statusIdentifier)
                    if player.jamParticipants.contains(where: \.isCatchingUp) {
                        Text("Catching up")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.8))
                            .accessibilityIdentifier("drome.shareplay.catching-up")
                    }
                }
            }
            .foregroundStyle(.white)
            .frame(maxWidth: stackedWidth, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(dimmed)
        .accessibilityLabel(accessibilityName)
        .accessibilityAddTraits(.isButton)
    }

    private var actionRow: some View {
        HStack(spacing: 4) {
            if player.jamPhase == .ended {
                Button("Close") { player.dismissJamEnded() }
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("drome.shareplay.dismiss-ended")
            } else if player.sharePlayActive || player.jamPhase == .reconnecting || player.jamPhase == .connecting {
                Button("Leave") { player.leaveSharePlay() }
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("drome.shareplay.leave")
            }
        }
    }

    private var stackedWidth: CGFloat? {
        dynamicTypeSize >= .xxxLarge ? .infinity : nil
    }

    private var title: String {
        JamSessionReducer.bannerTitle(
            phase: player.jamPhase,
            participantCount: max(player.jamParticipants.count, player.sharePlayParticipantCount),
            startedHere: player.jamStartedHere,
            eligible: player.isEligibleForSharePlay,
            endedReason: player.jamPhase == .ended ? (player.sharePlayNotice ?? "Jam ended") : nil)
    }

    private var accessibilityName: String {
        switch player.jamPhase {
        case .idle:
            return player.isEligibleForSharePlay ? "Join Jam" : "Start Jam"
        case .connecting, .synced, .reconnecting:
            return "Jam"
        case .ended:
            return "Jam ended"
        }
    }

    private var statusIdentifier: String {
        switch player.jamPhase {
        case .ended: return "drome.shareplay.ended"
        case .reconnecting: return "drome.shareplay.reconnecting"
        case .connecting, .synced: return "drome.shareplay.banner-title"
        case .idle:
            return player.isEligibleForSharePlay ? "drome.shareplay.join" : "drome.shareplay.start"
        }
    }

    private var pillFill: Color {
        switch player.jamPhase {
        case .ended:
            return Color.white.opacity(0.16)
        case .reconnecting, .connecting:
            return DromeTheme.accent.opacity(0.55)
        case .synced:
            return DromeTheme.accent.opacity(0.85)
        case .idle:
            return player.isEligibleForSharePlay ? DromeTheme.accent.opacity(0.85) : Color.white.opacity(0.16)
        }
    }

    private var dimmed: Bool {
        player.current == nil && player.jamPhase == .idle && !player.isEligibleForSharePlay && !player.sharePlayActive
    }

    private func primaryTap() {
        switch player.jamPhase {
        case .ended:
            showSheet = true
        case .connecting, .synced, .reconnecting:
            showSheet = true
        case .idle:
            player.startSharePlay()
        }
    }
}

struct JamAvatarStack: View {
    var participants: [JamParticipant]
    private let shown = 3

    var body: some View {
        HStack(spacing: -6) {
            ForEach(Array(participants.prefix(shown))) { person in
                JamInitialCircle(initial: person.initial, host: person.isHost)
            }
            if participants.count > shown {
                Text("+\(participants.count - shown)")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.leading, 8)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(participants.map(\.displayName).joined(separator: ", "))
        .accessibilityIdentifier("drome.shareplay.participants")
    }
}

struct JamInitialCircle: View {
    var initial: String
    var host: Bool = false
    @ScaledMetric(relativeTo: .caption) private var diameter: CGFloat = 22

    var body: some View {
        Text(initial)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.white)
            .frame(minWidth: diameter, minHeight: diameter)
            .background(host ? Color.white.opacity(0.28) : Color.black.opacity(0.25), in: Circle())
            .overlay {
                Circle().strokeBorder(Color.white.opacity(host ? 0.9 : 0.35), lineWidth: host ? 1.5 : 1)
            }
    }
}

struct JamAddedByBadge: View {
    var initial: String
    var name: String?
    @ScaledMetric(relativeTo: .caption) private var diameter: CGFloat = 22

    var body: some View {
        Text(initial)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.white)
            .frame(minWidth: max(diameter, 22), minHeight: max(diameter, 22))
            .background(DromeTheme.accent.opacity(0.9), in: Circle())
            .accessibilityLabel(name.map { "Added by \($0)" } ?? "Added by \(initial)")
    }
}

struct JamReactionBurst: View {
    @EnvironmentObject private var player: PlayerEngine

    var body: some View {
        if !player.jamReactions.isEmpty {
            HStack(spacing: 8) {
                ForEach(player.jamReactions) { reaction in
                    Text(reaction.emoji)
                        .font(.title3)
                        .padding(6)
                        .background(.ultraThinMaterial, in: Capsule())
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Reactions")
            .accessibilityIdentifier("drome.shareplay.reactions")
            .allowsHitTesting(false)
            .padding(.top, 8)
        }
    }
}

struct JamSessionSheet: View {
    @EnvironmentObject private var player: PlayerEngine
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private let reactions = ["🔥", "❤️", "🙌", "😂"]

    var body: some View {
        sheetContent.macSheetSize()
    }

    @ViewBuilder
    private var sheetContent: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(statusLine)
                            .font(.headline)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("drome.shareplay.status")
                        Text(detailLine)
                            .font(.subheadline)
                            .foregroundStyle(DromeTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                    .listRowBackground(DromeTheme.elevated)
                }

                if !player.jamParticipants.isEmpty {
                    Section("Listening") {
                        ForEach(player.jamParticipants) { person in
                            HStack(spacing: 12) {
                                JamInitialCircle(initial: person.initial, host: person.isHost)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(person.displayName)
                                        .font(.body.weight(.semibold))
                                        .lineLimit(2)
                                    if person.isHost {
                                        Text("Host")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(DromeTheme.accent)
                                    }
                                    if person.isCatchingUp {
                                        Text("Catching up")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(DromeTheme.muted)
                                            .accessibilityIdentifier("drome.shareplay.catching-up.\(person.id)")
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: 44)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("drome.shareplay.participant.\(person.id)")
                            .listRowBackground(DromeTheme.elevated)
                        }
                    }
                }

                if player.sharePlayActive {
                    Section {
                        Toggle(isOn: Binding(
                            get: { player.jamAllowsGuestControl },
                            set: { player.setJamAllowsGuestControl($0) }
                        )) {
                            Text("Let others control playback")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .disabled(!player.jamIsHost)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("drome.shareplay.guest-control")
                        .listRowBackground(DromeTheme.elevated)
                    } footer: {
                        Text(player.jamIsHost
                             ? "Everyone can add songs. Turn this off to keep play, pause, and skip with you."
                             : (player.jamAllowsGuestControl
                                ? "You can add songs and control playback."
                                : "You can add songs. The host has playback locked."))
                    }

                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Stream quality")
                                .font(.body.weight(.semibold))
                            Text("Only this phone. A slower link uses a smaller transcode so the song can start with everyone.")
                                .font(.caption)
                                .foregroundStyle(DromeTheme.muted)
                                .fixedSize(horizontal: false, vertical: true)
                            JamStreamQualityPicker()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                        .listRowBackground(DromeTheme.elevated)
                    }

                    Section("React") {
                        HStack(spacing: 8) {
                            ForEach(reactions, id: \.self) { emoji in
                                Button {
                                    player.sendJamReaction(emoji)
                                } label: {
                                    Text(emoji)
                                        .font(.title2)
                                        .frame(maxWidth: .infinity, minHeight: 44)
                                        .background(DromeTheme.elevated2, in: RoundedRectangle(cornerRadius: 12))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(reactionName(emoji))
                                .accessibilityIdentifier(reactionID(emoji))
                            }
                        }
                        .listRowBackground(Color.clear)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(DromeTheme.background)
            .navigationTitle("Jam")
            .navigationBarTitleDisplayMode(.inline)
            .accessibilityIdentifier("drome.shareplay.sheet")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .frame(minHeight: 44)
                }
                ToolbarItem(placement: .confirmationAction) {
                    primaryToolbar
                }
            }
            .tint(.white)
        }
        .preferredColorScheme(.dark)
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
    }

    @ViewBuilder
    private var primaryToolbar: some View {
        switch player.jamPhase {
        case .connecting, .synced, .reconnecting:
            Button("Leave") {
                player.leaveSharePlay()
                dismiss()
            }
            .frame(minHeight: 44)
            .accessibilityIdentifier("drome.shareplay.sheet-leave")
        case .ended:
            Button("Done") {
                player.dismissJamEnded()
                dismiss()
            }
            .frame(minHeight: 44)
            .accessibilityIdentifier("drome.shareplay.dismiss-ended")
        case .idle:
            Button(player.isEligibleForSharePlay ? "Join" : "Start") {
                player.startSharePlay()
                dismiss()
            }
            .frame(minHeight: 44)
            .disabled(player.current == nil && !player.isEligibleForSharePlay)
            .accessibilityIdentifier(player.isEligibleForSharePlay ? "drome.shareplay.join" : "drome.shareplay.start")
        }
    }

    private var statusLine: String {
        JamSessionReducer.bannerTitle(
            phase: player.jamPhase,
            participantCount: max(player.jamParticipants.count, player.sharePlayParticipantCount),
            startedHere: player.jamStartedHere,
            eligible: player.isEligibleForSharePlay,
            endedReason: player.jamPhase == .ended ? "Jam ended" : nil)
    }

    private var detailLine: String {
        switch player.jamPhase {
        case .connecting:
            return "Each phone plays from its own library. You’ll catch the shared queue in a moment."
        case .synced:
            return player.jamParticipants.count > 1
                ? "Everyone hears the same song on their own phone."
                : "Waiting for someone on the FaceTime call to tap Join."
        case .reconnecting:
            return "Boop is finding the jam again. Playback stays on this phone."
        case .ended:
            return "The jam is over. Your queue stays on this phone."
        case .idle:
            return player.isEligibleForSharePlay
                ? "This FaceTime call has a jam. Join to share the queue."
                : "Start a FaceTime call, then start a jam. Friends add songs from their own library."
        }
    }

    private func reactionName(_ emoji: String) -> String {
        switch emoji {
        case "🔥": return "Fire reaction"
        case "❤️": return "Love reaction"
        case "🙌": return "Cheer reaction"
        case "😂": return "Laugh reaction"
        default: return "Reaction"
        }
    }

    private func reactionID(_ emoji: String) -> String {
        switch emoji {
        case "🔥": return "drome.shareplay.reaction.fire"
        case "❤️": return "drome.shareplay.reaction.heart"
        case "🙌": return "drome.shareplay.reaction.hands"
        case "😂": return "drome.shareplay.reaction.laugh"
        default: return "drome.shareplay.reaction"
        }
    }
}

struct JamStreamQualityPicker: View {
    @State private var quality: JamStreamQuality = .auto

    var body: some View {
        HStack(spacing: 8) {
            ForEach(JamStreamQuality.allCases) { option in
                Button {
                    quality = option
                    PlaybackPreferences.jamStreamQuality = option
                } label: {
                    Text(option.title)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(
                            quality == option ? DromeTheme.accent.opacity(0.9) : DromeTheme.elevated2,
                            in: RoundedRectangle(cornerRadius: 12))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(option.title), \(option.detail)")
                .accessibilityAddTraits(quality == option ? .isSelected : AccessibilityTraits())
                .accessibilityIdentifier(option.accessibilityID)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("drome.shareplay.quality")
        .onAppear { quality = PlaybackPreferences.jamStreamQuality }
    }
}

#endif
