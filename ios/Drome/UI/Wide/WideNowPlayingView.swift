import SwiftUI

/// Now Playing for iPad and Mac: the cover large on the left over a wash of
/// its colour, lyrics (or Up Next) beside it. The transport stays in the
/// player bar below, so nothing is drawn twice. Narrow windows stack the two.
/// Layout after Aura's `MacNowPlayingView` and its iPad landscape player
/// (adrbn/aura, GPL-3.0), with Boop's lyrics and queue.
struct WideNowPlayingView: View {
    enum Panel: String, CaseIterable, Identifiable {
        case lyrics = "Lyrics"
        case queue = "Up Next"
        var id: String { rawValue }
    }

    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var session: AppSession
    @Environment(\.dromeAccent) private var accent
    @Binding var panel: Panel
    var close: () -> Void

    var body: some View {
        GeometryReader { geo in
            let sideBySide = geo.size.width >= 820
            ZStack {
                DromeTheme.background
                if let song = player.current?.song {
                    ArtworkCanvas(
                        coverURL: session.artworkURL(for: song, size: 300),
                        cacheKey: song.albumId ?? song.id,
                        height: geo.size.height)
                        .opacity(0.85)
                    if sideBySide {
                        HStack(alignment: .center, spacing: 44) {
                            artColumn(song, side: min(geo.size.height - 220, geo.size.width * 0.36))
                                .frame(width: geo.size.width * 0.40)
                            panelColumn(song)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .padding(.horizontal, 48)
                        .padding(.top, 72)
                        .padding(.bottom, 20)
                    } else {
                        VStack(spacing: 18) {
                            artColumn(song, side: min(geo.size.width * 0.5, geo.size.height * 0.32))
                            panelColumn(song)
                        }
                        .padding(.horizontal, 28)
                        .padding(.top, 64)
                        .padding(.bottom, 12)
                    }
                } else {
                    Text("Nothing is playing")
                        .font(DromeTheme.sectionFont)
                        .foregroundStyle(DromeTheme.muted)
                }
            }
            .overlay(alignment: .topLeading) { closeButton }
        }
        .accessibilityAddTraits(.isModal)
    }

    private var closeButton: some View {
        Button(action: close) {
            Image(systemName: "chevron.down")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(DromeTheme.ink)
                .frame(width: 36, height: 36)
                .background(DromeTheme.elevated2.opacity(0.85), in: Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .help("Close Now Playing")
        .accessibilityLabel("Close Now Playing")
        .padding(.leading, 20)
        .padding(.top, 18)
    }

    private func artColumn(_ song: Song, side: CGFloat) -> some View {
        let edge = max(side, 160)
        return VStack(spacing: 18) {
            ZStack {
                RoundedRectangle(cornerRadius: DromeTheme.Radius.hero, style: .continuous)
                    .fill(DromeTheme.elevated)
                RemoteImage(url: session.artworkURL(for: song, size: 1000), holdImageWhileLoading: true)
            }
            .frame(width: edge, height: edge)
            .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.hero, style: .continuous))
            .shadow(color: .black.opacity(0.45), radius: 30, y: 14)

            VStack(spacing: 4) {
                Text(song.title.isEmpty ? "Unknown Title" : song.title)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(DromeTheme.ink)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                Text(song.displayArtist)
                    .font(.headline)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(1)
                if let album = song.album, !album.isEmpty {
                    Text(album)
                        .font(.subheadline)
                        .foregroundStyle(DromeTheme.muted.opacity(0.8))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: edge + 40)
        }
    }

    private func panelColumn(_ song: Song) -> some View {
        VStack(spacing: 12) {
            Picker("Show", selection: $panel) {
                ForEach(Panel.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 260)

            Group {
                switch panel {
                case .lyrics:
                    LyricsView(song: song)
                        .environment(\.lyricsVisible, true)
                        .id(song.id)
                case .queue:
                    QueueView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous))
        }
    }
}

/// Up Next as a pane on the right of the window, as the sidebar is on the
/// left: it slides in from the queue button and the page narrows beside it.
struct WideQueuePanel: View {
    var close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Up Next")
                    .font(DromeTheme.sectionFont)
                    .foregroundStyle(DromeTheme.ink)
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(DromeTheme.muted)
                        .frame(width: 28, height: 28)
                        .background(DromeTheme.elevated2, in: Circle())
                }
                .buttonStyle(.plain)
                .help("Hide Up Next")
                .accessibilityLabel("Hide Up Next")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            QueueView()
        }
        .background(DromeTheme.background)
        .overlay(alignment: .leading) {
            Rectangle().fill(DromeTheme.divider).frame(width: 1)
        }
    }
}
