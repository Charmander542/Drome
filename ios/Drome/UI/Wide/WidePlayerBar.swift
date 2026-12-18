import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// The transport across the foot of the iPad / Mac window: what's playing on
/// the left (click it for Now Playing), the controls and the scrubber in the
/// middle, lyrics and Up Next on the right. It belongs to the window, not to
/// a page, so it stays put while pages push and pop. After Aura's
/// `MacPlayerBar` (adrbn/aura, GPL-3.0), in Boop's colours.
struct WidePlayerBar: View {
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var clock: PlaybackClock
    @EnvironmentObject private var session: AppSession
    @Environment(\.dromeAccent) private var accent

    var nowPlayingShown: Bool
    var queueShown: Bool
    var openNowPlaying: () -> Void
    var openLyrics: () -> Void
    var toggleQueue: () -> Void

    /// The scrubber's value while it's being dragged; nil follows the clock.
    @State private var scrubbing: Double?

    static let height: CGFloat = 80

    private var remote: Bool { session.connect?.isRemote == true }

    private var playing: Bool {
        remote ? session.connect?.remoteSession?.isPlaying == true : player.isPlaying
    }

    var body: some View {
        HStack(spacing: 16) {
            nowPlaying
                .frame(minWidth: 150, idealWidth: 260, maxWidth: 320, alignment: .leading)
                .layoutPriority(1)
            Spacer(minLength: 0)
            VStack(spacing: 4) {
                transport
                scrubber
            }
            .frame(minWidth: 260, idealWidth: 480, maxWidth: 560)
            .layoutPriority(2)
            Spacer(minLength: 0)
            trailing
                .frame(minWidth: 110, idealWidth: 260, maxWidth: 320, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .frame(height: Self.height)
        .background(DromeTheme.elevated.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) {
            Rectangle().fill(DromeTheme.divider).frame(height: 1)
        }
    }

    // MARK: - What's playing

    @ViewBuilder
    private var nowPlaying: some View {
        if let song = player.current?.song {
            Button(action: openNowPlaying) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(DromeTheme.elevated2)
                        RemoteImage(url: session.artworkURL(for: song, size: 160), holdImageWhileLoading: true)
                    }
                    .frame(width: 54, height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(song.title.isEmpty ? "Unknown Title" : song.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DromeTheme.ink)
                            .lineLimit(1)
                        Text(song.displayArtist)
                            .font(.caption)
                            .foregroundStyle(DromeTheme.muted)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Show Now Playing")
            .accessibilityLabel("\(song.title), \(song.displayArtist)")
            .accessibilityHint("Opens Now Playing")
            .accessibilityIdentifier("boop.bar.open")
        } else {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(DromeTheme.elevated2)
                    .frame(width: 54, height: 54)
                    .overlay {
                        BoopMark().fill(DromeTheme.muted.opacity(0.5)).padding(14)
                    }
                Text("Not playing")
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
            }
        }
    }

    // MARK: - Transport

    private var transport: some View {
        HStack(spacing: 22) {
            Button {
                player.shuffleMode = player.shuffleMode == .off ? .smart : .off
            } label: {
                Image(systemName: "shuffle")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(player.shuffleMode == .off ? DromeTheme.muted : accent)
            }
            .help(player.shuffleMode == .off ? "Shuffle" : "Shuffle is on")
            .accessibilityLabel("Shuffle")
            .accessibilityValue(player.shuffleMode == .off ? "Off" : "On")

            Button {
                if remote {
                    Task { await session.connect?.sendRemote(ConnectCommandType.previous) }
                } else {
                    player.previous()
                }
            } label: {
                Image(systemName: "backward.fill").font(.system(size: 18, weight: .semibold))
            }
            .help("Previous")
            .accessibilityLabel("Previous")

            Button {
                if remote {
                    Task {
                        await session.connect?.sendRemote(playing ? ConnectCommandType.pause : ConnectCommandType.play)
                    }
                } else {
                    player.playPause()
                }
            } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: 38, height: 38)
                    .background(DromeTheme.ink, in: Circle())
            }
            .help(playing ? "Pause" : "Play")
            .accessibilityLabel(playing ? "Pause" : "Play")
            .accessibilityIdentifier("boop.bar.play")

            Button {
                if remote {
                    Task { await session.connect?.sendRemote(ConnectCommandType.next) }
                } else {
                    player.next()
                }
            } label: {
                Image(systemName: "forward.fill").font(.system(size: 18, weight: .semibold))
            }
            .help("Next")
            .accessibilityLabel("Next")

            Button {
                player.cycleRepeatMode()
            } label: {
                Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(player.repeatMode == .off ? DromeTheme.muted : accent)
            }
            .help("Repeat")
            .accessibilityLabel("Repeat")
            .accessibilityValue(repeatDescription)
        }
        .buttonStyle(.plain)
        .foregroundStyle(DromeTheme.ink)
        .disabled(player.current == nil)
    }

    private var repeatDescription: String {
        switch player.repeatMode {
        case .off: return "Off"
        case .all: return "All"
        case .one: return "One"
        }
    }

    // MARK: - Scrubber

    private var scrubber: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let duration = max(clock.duration, 0)
            let elapsed = min(scrubbing ?? clock.displayElapsed(at: context.date), max(duration, 0))
            HStack(spacing: 8) {
                Text(Self.time(elapsed))
                    .frame(width: 44, alignment: .trailing)
                Slider(
                    value: Binding(
                        get: { elapsed },
                        set: { scrubbing = $0 }
                    ),
                    in: 0...max(duration, 1),
                    onEditingChanged: { editing in
                        guard !editing, let target = scrubbing else { return }
                        player.seek(to: target)
                        scrubbing = nil
                    }
                )
                .controlSize(.small)
                .tint(DromeTheme.ink)
                .disabled(player.current == nil || duration <= 0)
                .accessibilityLabel("Position")
                Text(Self.time(duration))
                    .frame(width: 44, alignment: .leading)
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(DromeTheme.muted)
        }
    }

    static func time(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    // MARK: - Lyrics, queue, output

    private var trailing: some View {
        HStack(spacing: 18) {
            songPanels
            // Speakers, headphones and AirPlay: the system's own picker, live
            // with nothing playing too.
            AirPlayRoutePicker(tintColor: UIColor(DromeTheme.ink), activeTintColor: UIColor(accent))
                .frame(width: 26, height: 26)
                .help("AirPlay and audio output")
                .accessibilityLabel("Audio output")
        }
    }

    private var songPanels: some View {
        HStack(spacing: 18) {
            Button(action: openLyrics) {
                Image(systemName: "quote.bubble")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(nowPlayingShown ? accent : DromeTheme.ink)
            }
            .help("Lyrics")
            .accessibilityLabel("Lyrics")

            Button(action: toggleQueue) {
                Image(systemName: "list.bullet")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(queueShown ? accent : DromeTheme.ink)
            }
            .help(queueShown ? "Hide Up Next" : "Up Next")
            .accessibilityLabel("Up Next")
            .accessibilityValue(queueShown ? "Shown" : "Hidden")
        }
        .buttonStyle(.plain)
        .disabled(player.current == nil)
    }
}
