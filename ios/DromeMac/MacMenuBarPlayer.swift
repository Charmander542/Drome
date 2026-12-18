import AppKit
import SwiftUI

/// What's playing, from the menu bar: the cover, the song, the transport and
/// a way back to the window. After Aura's `MacMenuBarPlayer` (adrbn/aura,
/// GPL-3.0), in Boop's colours.
struct MacMenuBarPlayer: View {
    @ObservedObject var env: AppEnvironment
    @ObservedObject private var accentStore = AccentStore.shared

    var body: some View {
        Group {
            if let session = env.session {
                MenuBarPlayerContent(session: session, player: session.player)
            } else {
                VStack(spacing: 10) {
                    BoopWordmark(size: 20)
                    Text("Sign in to Boop in its window.")
                        .font(.callout)
                        .foregroundStyle(DromeTheme.muted)
                    OpenBoopButton()
                }
                .padding(18)
            }
        }
        .frame(width: 300)
        .background(DromeTheme.background)
        .tint(accentStore.color)
        .environment(\.dromeAccent, accentStore.color)
        .preferredColorScheme(.dark)
    }
}

private struct MenuBarPlayerContent: View {
    let session: AppSession
    @ObservedObject var player: PlayerEngine
    @Environment(\.dromeAccent) private var accent

    var body: some View {
        VStack(spacing: 14) {
            if let song = player.current?.song {
                HStack(spacing: 12) {
                    RemoteImage(url: session.artworkURL(for: song, size: 200), holdImageWhileLoading: true)
                        .frame(width: 64, height: 64)
                        .background(DromeTheme.elevated2)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(song.title.isEmpty ? "Unknown Title" : song.title)
                            .font(.headline)
                            .foregroundStyle(DromeTheme.ink)
                            .lineLimit(2)
                        Text(song.displayArtist)
                            .font(.subheadline)
                            .foregroundStyle(DromeTheme.muted)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                MenuBarProgress(clock: player.clock)
                transport
            } else {
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(DromeTheme.elevated2)
                        .frame(width: 64, height: 64)
                        .overlay { BoopMark().fill(DromeTheme.muted.opacity(0.5)).padding(16) }
                    Text("Nothing playing")
                        .font(.headline)
                        .foregroundStyle(DromeTheme.muted)
                    Spacer(minLength: 0)
                }
            }
            Divider().overlay(DromeTheme.divider)
            OpenBoopButton()
        }
        .padding(16)
    }

    private var transport: some View {
        HStack(spacing: 26) {
            Button {
                player.shuffleMode = player.shuffleMode == .off ? .smart : .off
            } label: {
                Image(systemName: "shuffle")
                    .foregroundStyle(player.shuffleMode == .off ? DromeTheme.muted : accent)
            }
            .help("Shuffle")
            Button { player.previous() } label: {
                Image(systemName: "backward.fill")
            }
            .help("Previous")
            Button { player.playPause() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: 40, height: 40)
                    .background(DromeTheme.ink, in: Circle())
            }
            .help(player.isPlaying ? "Pause" : "Play")
            Button { player.next() } label: {
                Image(systemName: "forward.fill")
            }
            .help("Next")
            Button { player.cycleRepeatMode() } label: {
                Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                    .foregroundStyle(player.repeatMode == .off ? DromeTheme.muted : accent)
            }
            .help("Repeat")
        }
        .font(.system(size: 16, weight: .semibold))
        .foregroundStyle(DromeTheme.ink)
        .buttonStyle(.plain)
    }
}

private struct MenuBarProgress: View {
    @ObservedObject var clock: PlaybackClock

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let duration = max(clock.duration, 0)
            let elapsed = min(clock.displayElapsed(at: context.date), duration)
            VStack(spacing: 4) {
                ProgressView(value: duration > 0 ? elapsed / duration : 0)
                    .progressViewStyle(.linear)
                    .tint(DromeTheme.ink)
                HStack {
                    Text(WidePlayerBar.time(elapsed))
                    Spacer()
                    Text(WidePlayerBar.time(duration))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(DromeTheme.muted)
            }
        }
    }
}

/// Brings the main window forward (or back, if it was closed).
private struct OpenBoopButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button {
            openWindow(id: "main")
            NSApp.activate()
        } label: {
            Label("Open Boop", systemImage: "macwindow")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
    }
}
