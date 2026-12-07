import SwiftUI

/// Save a book, meditation pack or session to the phone. Nothing is stored
/// until you tap this; until then it streams. Shows progress while saving
/// (tap to cancel) and offers to remove the copy once it's there.
struct ListenDownloadButton: View {
    let songs: [Song]
    let albumID: String
    let albumName: String
    var tint: Color = .white

    @EnvironmentObject private var downloads: DownloadManager

    var body: some View {
        DownloadStateView(songs: songs, albumID: albumID, albumName: albumName,
                          tint: tint, progress: downloads.liveProgress)
    }
}

private struct DownloadStateView: View {
    let songs: [Song]
    let albumID: String
    let albumName: String
    let tint: Color
    @ObservedObject var progress: DownloadProgressStore
    @EnvironmentObject private var downloads: DownloadManager
    @State private var confirmRemove = false

    private var done: Bool { !songs.isEmpty && songs.allSatisfy { downloads.isDownloaded($0.id) } }
    private var busy: [Song] { songs.filter { progress.contains($0.id) } }

    var body: some View {
        Group {
            if done {
                Button {
                    confirmRemove = true
                } label: {
                    Label("Downloaded", systemImage: "checkmark.circle.fill")
                }
            } else if !busy.isEmpty {
                Button {
                    downloads.cancel(songIds: songs.map(\.id))
                } label: {
                    HStack(spacing: 8) {
                        ZStack {
                            Circle().stroke(tint.opacity(0.3), lineWidth: 2.5)
                            Circle()
                                .trim(from: 0, to: max(0.03, fraction))
                                .stroke(tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                        }
                        .frame(width: 16, height: 16)
                        Text("Downloading")
                    }
                }
                .accessibilityLabel("Downloading, \(Int(fraction * 100)) percent. Tap to cancel.")
            } else {
                Button {
                    downloads.download(songs, albumId: albumID, albumName: albumName)
                } label: {
                    Label("Download", systemImage: "arrow.down.circle")
                }
            }
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(tint)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Capsule().fill(tint.opacity(0.16)))
        .buttonStyle(.plain)
        .confirmationDialog("Remove the download?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove from Phone", role: .destructive) {
                for song in songs { downloads.remove(songId: song.id) }
            }
        } message: {
            Text("It will stream from your server instead.")
        }
    }

    /// Finished files count as 1, in-flight ones as their fraction.
    private var fraction: Double {
        guard !songs.isEmpty else { return 0 }
        let total = songs.reduce(0.0) { sum, song in
            if downloads.isDownloaded(song.id) { return sum + 1 }
            return sum + (progress.values[song.id] ?? 0)
        }
        return total / Double(songs.count)
    }
}
