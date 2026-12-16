import SwiftUI

/// Mini player for audiobooks — same pill as the music / podcast minis.
///
/// Follows the full player's CHAPTER / BOOK switch: in chapter mode the line
/// fills across the current chapter and the chapter is the title; in book
/// mode it spans the whole book and the book is the title.
struct AudiobookMiniPlayerBar: View {
    var onOpen: () -> Void

    @EnvironmentObject private var player: AudiobookPlayer
    @EnvironmentObject private var session: AppSession
    /// Set by the full player's scrubber.
    @AppStorage("audiobook.wholeBookScrubber") private var wholeBookScrubber = false

    var body: some View {
        if let loaded = player.loaded {
            let hasChapters = loaded.chapters.count > 1
            let chapter = hasChapters ? player.currentChapter : nil
            let chapterMode = chapter != nil && !wholeBookScrubber
            MiniPill(
                title: chapterMode ? (chapter?.title ?? loaded.book.title) : loaded.book.title,
                subtitle: chapterMode ? loaded.book.title : (chapter?.title ?? loaded.book.displayAuthor),
                artworkURL: session.client.coverArtURL(id: loaded.book.coverArt, size: 200),
                placeholder: "book.closed.fill",
                isPlaying: player.isPlaying,
                isLoading: player.isLoading,
                secondarySymbol: skipSymbol,
                secondaryLabel: "Forward \(Int(player.skipForwardSeconds)) seconds",
                live: false,
                onOpen: onOpen,
                onPlayPause: { player.playPause() },
                onSecondary: { player.skipForward() },
                clock: player.clock,
                progressRange: chapterMode ? chapter.map { $0.start...max($0.end, $0.start + 0.1) } : nil)
                .accessibilityIdentifier("audiobook-mini-player")
        }
    }

    private var skipSymbol: String {
        let n = Int(player.skipForwardSeconds)
        return [5, 10, 15, 30, 45, 60, 75, 90].contains(n) ? "goforward.\(n)" : "goforward"
    }
}

/// Mini player for live radio.
struct RadioMiniPlayerBar: View {
    var onOpen: () -> Void

    @EnvironmentObject private var radio: RadioPlayer

    var body: some View {
        if let station = radio.current {
            MiniPill(
                title: radio.streamTitle ?? station.name,
                subtitle: radio.streamTitle == nil ? "Live radio" : station.name,
                artworkURL: nil,
                placeholder: "dot.radiowaves.left.and.right",
                monogram: station.monogram,
                isPlaying: radio.isPlaying,
                isLoading: radio.isBuffering,
                secondarySymbol: "stop.fill",
                secondaryLabel: "Stop radio",
                live: true,
                onOpen: onOpen,
                onPlayPause: { radio.playPause() },
                onSecondary: { radio.stop() },
                clock: nil,
                artOverride: AnyView(StationTile(station: station, cornerRadius: 6)))
                .accessibilityIdentifier("radio-mini-player")
        }
    }
}

/// Mini player for meditation sessions.
struct MeditationMiniPlayerBar: View {
    var onOpen: () -> Void

    @EnvironmentObject private var player: MeditationPlayer
    @EnvironmentObject private var session: AppSession

    var body: some View {
        if let current = player.session {
            MiniPill(
                title: current.title,
                subtitle: player.isPreparing
                    ? "Loading…"
                    : (current.title == current.packTitle ? (current.isSleep ? "Sleep" : "Meditation") : current.packTitle),
                artworkURL: session.client.coverArtURL(id: current.coverArt, size: 200),
                placeholder: "leaf.fill",
                isPlaying: player.isPlaying,
                isLoading: player.isPreparing,
                secondarySymbol: "goforward.15",
                secondaryLabel: "Forward 15 seconds",
                live: false,
                onOpen: onOpen,
                onPlayPause: { player.playPause() },
                onSecondary: { player.skipForward() },
                clock: player.clock,
                artOverride: AnyView(MeditationArtwork(session: current, cornerRadius: 6, pixelSize: 200)))
                .accessibilityIdentifier("meditation-mini-player")
        }
    }
}

/// Shared mini pill chrome (matches `PodcastMiniPlayerBar`).
private struct MiniPill: View {
    let title: String
    let subtitle: String
    let artworkURL: URL?
    let placeholder: String
    var monogram: String? = nil
    let isPlaying: Bool
    let isLoading: Bool
    let secondarySymbol: String
    let secondaryLabel: String
    let live: Bool
    let onOpen: () -> Void
    let onPlayPause: () -> Void
    let onSecondary: () -> Void
    let clock: PlaybackClock?
    /// Custom art (meditation's generated scenes) in place of the cover.
    var artOverride: AnyView? = nil
    /// The stretch of the clock the line spans (a book's current chapter);
    /// nil spans the whole duration.
    var progressRange: ClosedRange<TimeInterval>? = nil

    @Environment(\.dromeAccent) private var accent

    var body: some View {
        AccessibilityCappedMetric(base: 48) { side in
            HStack(spacing: 12) {
                Button(action: onOpen) {
                    HStack(spacing: 12) {
                        art(side: side)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                if live { LiveBadge() }
                                Text(subtitle)
                                    .font(.caption)
                                    .foregroundStyle(Color.white.opacity(0.65))
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open now playing")

                Button(action: onPlayPause) {
                    Group {
                        if isLoading && !isPlaying {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                .font(.body.weight(.bold))
                        }
                    }
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isPlaying ? "Pause" : "Play")

                Button(action: onSecondary) {
                    Image(systemName: secondarySymbol)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(secondaryLabel)
            }
            .padding(.leading, 8)
            .padding(.trailing, 6)
            .padding(.vertical, 8)
            .background {
                ZStack(alignment: .bottom) {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(DromeTheme.elevated)
                    if let clock {
                        MiniProgressLine(clock: clock, range: progressRange)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .padding(.bottom, 2)
            .accessibilityElement(children: .contain)
        }
    }

    @ViewBuilder
    private func art(side: CGFloat) -> some View {
        if let artOverride {
            artOverride
                .frame(width: side, height: side)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else if let monogram {
            StationTile(monogram: monogram, cornerRadius: 6)
                .frame(width: side, height: side)
        } else {
            RemoteImage(url: artworkURL, placeholderSymbol: placeholder, holdImageWhileLoading: true)
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }
}

private struct MiniProgressLine: View {
    @ObservedObject var clock: PlaybackClock
    var range: ClosedRange<TimeInterval>? = nil

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 15.0, paused: !clock.isPlaying)) { context in
            GeometryReader { geo in
                let start = range?.lowerBound ?? 0
                let total = range.map { $0.upperBound - $0.lowerBound } ?? clock.duration
                let elapsed = clock.displayElapsed(at: context.date) - start
                let fraction = total > 0 ? min(1, max(0, elapsed / total)) : 0
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.white.opacity(0.14))
                    Rectangle().fill(Color.white.opacity(0.92)).frame(width: geo.size.width * fraction)
                }
            }
        }
        .frame(height: 2)
        .opacity(clock.duration > 0 ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Red "LIVE" pill.
struct LiveBadge: View {
    var body: some View {
        Text("LIVE")
            .font(.system(size: 9, weight: .heavy))
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.red))
            .accessibilityLabel("Live")
    }
}

/// Generated station artwork: monogram on an accent gradient.
struct StationTile: View {
    let monogram: String
    var cornerRadius: CGFloat = DromeTheme.Radius.sm
    /// When set, the station's logo (looked up online) covers the monogram.
    var station: InternetRadioStation? = nil
    var directoryFavicon: String? = nil
    @Environment(\.dromeAccent) private var accent
    @State private var logo: UIImage?

    init(monogram: String, cornerRadius: CGFloat = DromeTheme.Radius.sm) {
        self.monogram = monogram
        self.cornerRadius = cornerRadius
    }

    init(station: InternetRadioStation, cornerRadius: CGFloat = DromeTheme.Radius.sm,
         directoryFavicon: String? = nil) {
        monogram = station.monogram
        self.cornerRadius = cornerRadius
        self.station = station
        self.directoryFavicon = directoryFavicon
        _logo = State(initialValue: RadioLogos.shared.cachedLogo(for: station))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let logo {
                    // Logos are often transparent or not square: center on white.
                    Color.white
                    Image(uiImage: logo)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .padding(geo.size.width * 0.08)
                } else {
                    monogramTile(geo)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .accessibilityHidden(true)
        // The directory logo can arrive after the tile (Easy add resolves
        // its stations in the background), so it's part of the id.
        .task(id: "\(station?.streamUrl ?? "")|\(directoryFavicon ?? "")") {
            guard let station, logo == nil else { return }
            if let found = await RadioLogos.shared.logo(for: station, directoryFavicon: directoryFavicon),
               !Task.isCancelled {
                withAnimation(.easeOut(duration: 0.2)) { logo = found }
            }
        }
    }

    @ViewBuilder
    private func monogramTile(_ geo: GeometryProxy) -> some View {
            ZStack {
                LinearGradient(
                    colors: [accent.opacity(0.95), accent.opacity(0.45), Color.black.opacity(0.85)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing)
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: geo.size.width * 0.5, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.08))
                    .offset(x: geo.size.width * 0.18, y: geo.size.height * 0.18)
                Text(monogram)
                    .font(.system(size: geo.size.width * 0.34, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                    .padding(geo.size.width * 0.1)
            }
    }
}
