import SwiftUI

/// Download control for one episode row: download, progress (tap to stop),
/// retry after a failure, or downloaded (tap to remove).
struct PodcastEpisodeDownloadButton: View {
    let episode: PodcastEpisode
    var show: PodcastShow?

    @EnvironmentObject private var downloads: PodcastDownloadManager
    @Environment(\.dromeAccent) private var accent
    @State private var confirmRemove = false

    var body: some View {
        let state = downloads.state(for: episode)
        Button {
            switch state {
            case .none, .failed: downloads.download(episode, show: show)
            case .downloading: downloads.cancel(episode)
            case .downloaded: confirmRemove = true
            }
        } label: {
            icon(for: state)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label(for: state))
        .accessibilityIdentifier("podcast.episode.download")
        .confirmationDialog("Remove this download?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove Download", role: .destructive) {
                downloads.remove(episode)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You can download it again any time.")
        }
    }

    @ViewBuilder
    private func icon(for state: PodcastDownloadManager.State) -> some View {
        switch state {
        case .none:
            Image(systemName: "arrow.down.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
        case .downloading:
            PodcastDownloadRing(
                key: PodcastDownloadManager.key(for: episode),
                progress: downloads.progress,
                tint: accent)
        case .downloaded:
            Image(systemName: "arrow.down.circle.fill")
                .font(.title3)
                .foregroundStyle(accent)
        case .failed:
            Image(systemName: "exclamationmark.arrow.circlepath")
                .font(.title3)
                .foregroundStyle(.orange)
        }
    }

    private func label(for state: PodcastDownloadManager.State) -> String {
        switch state {
        case .none: return "Download episode"
        case .downloading: return "Stop download"
        case .downloaded: return "Downloaded. Remove download"
        case .failed: return "Download failed. Try again"
        }
    }
}

/// Context-menu entries matching the episode's download state.
struct PodcastDownloadMenuButtons: View {
    let episode: PodcastEpisode
    var show: PodcastShow?

    @EnvironmentObject private var downloads: PodcastDownloadManager

    var body: some View {
        switch downloads.state(for: episode) {
        case .none, .failed:
            Button {
                downloads.download(episode, show: show)
            } label: {
                Label("Download Episode", systemImage: "arrow.down.circle")
            }
        case .downloading:
            Button {
                downloads.cancel(episode)
            } label: {
                Label("Stop Download", systemImage: "xmark.circle")
            }
        case .downloaded:
            Button(role: .destructive) {
                downloads.remove(episode)
            } label: {
                Label("Remove Download", systemImage: "trash")
            }
        }
    }
}

/// Small determinate ring with a stop square, like Apple Podcasts.
struct PodcastDownloadRing: View {
    let key: String
    @ObservedObject var progress: PodcastDownloadProgress
    var tint: Color
    var side: CGFloat = 22

    var body: some View {
        let value = progress.values[key] ?? 0
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.15), lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: max(0.03, value))
                .stroke(tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(tint)
                .frame(width: side * 0.32, height: side * 0.32)
        }
        .frame(width: side, height: side)
        .animation(.linear(duration: 0.25), value: value)
        .accessibilityElement()
        .accessibilityLabel("Downloading")
        .accessibilityValue("\(Int((value * 100).rounded())) percent")
    }
}

/// A saved episode in the Downloads list. Plays from the phone.
struct DownloadedEpisodeRow: View {
    let item: PodcastDownload
    var trailing: AnyView?

    @EnvironmentObject private var downloads: PodcastDownloadManager
    @EnvironmentObject private var podcastManager: PodcastManager
    @EnvironmentObject private var podcastPlayer: PodcastPlayer
    @Environment(\.dromeAccent) private var accent

    private var isCurrent: Bool {
        podcastPlayer.currentEpisode.map(PodcastDownloadManager.key(for:)) == item.key
    }

    var body: some View {
        Button {
            if isCurrent {
                podcastPlayer.playPause()
            } else {
                podcastPlayer.play(item.episode, resumeFromSaved: true)
            }
        } label: {
            HStack(spacing: 12) {
                RemoteImage(
                    url: downloads.artURL(for: item),
                    placeholderSymbol: "headphones",
                    holdImageWhileLoading: true)
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.episode.title)
                        .font(DromeTheme.rowTitle)
                        .foregroundStyle(isCurrent ? accent : .white)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(DromeTheme.muted)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let trailing {
                    trailing
                } else {
                    Image(systemName: isCurrent && podcastPlayer.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.title2)
                        .foregroundStyle(isCurrent ? accent : DromeTheme.muted)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("drome.downloads.episode")
    }

    private var subtitle: String {
        var parts: [String] = []
        if let show = item.showTitle, !show.isEmpty { parts.append(show) }
        var episode = item.episode
        episode.playbackPosition = podcastManager.playbackPosition(for: item.episode)
        if episode.isFullyPlayed {
            parts.append("Played")
        } else if episode.playbackPosition > 30, let left = episode.remainingText {
            parts.append(left)
        } else if episode.duration != nil {
            parts.append(episode.durationText)
        }
        return parts.joined(separator: " · ")
    }
}

/// An unfinished episode download in the Downloads "In progress" list.
struct UnfinishedEpisodeRow: View {
    let item: PodcastDownload

    @EnvironmentObject private var downloads: PodcastDownloadManager
    @Environment(\.dromeAccent) private var accent

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.episode.title)
                    .font(DromeTheme.rowTitle)
                    .lineLimit(1)
                Text(item.failed ? "Failed" : (item.showTitle ?? "Podcast"))
                    .font(.caption)
                    .foregroundStyle(item.failed ? .orange : DromeTheme.muted)
                    .lineLimit(1)
            }
            Spacer()
            if item.failed {
                Button {
                    downloads.download(item.episode)
                } label: {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .foregroundStyle(DromeTheme.muted)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Try download again")
            } else {
                PodcastDownloadRing(key: item.key, progress: downloads.progress, tint: accent, side: 20)
            }
            Button {
                downloads.cancel(key: item.key)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(DromeTheme.muted)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Cancel download")
        }
    }
}
