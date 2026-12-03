import SwiftUI

/// Songs other people sent you, newest first, each with who sent it and their note.
struct HandoffInboxView: View {
    @ObservedObject var inbox: HandoffInbox

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var player: PlayerEngine

    var body: some View {
        List {
            Section {
                ForEach(Array(inbox.items.enumerated()), id: \.element.id) { index, handoff in
                    VStack(alignment: .leading, spacing: 6) {
                        sender(handoff)
                        SongRow(
                            song: handoff.song,
                            showAlbum: true,
                            onPlay: { play(from: index) },
                            onRemoveFromPlaylist: {
                                Task { await inbox.dismiss(handoff, client: session.wishlist) }
                            },
                            removeFromPlaylistTitle: "Remove from Inbox")
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 12))
                }
            } header: {
                Text("Songs people on your server sent you. They stay here for 30 days.")
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
                    .textCase(nil)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(DromeTheme.background)
        .overlay {
            if inbox.items.isEmpty {
                EmptyStateView(
                    title: "Nothing here",
                    message: "When someone sends you a song, it shows up here.")
            }
        }
        .navigationTitle("Sent to You")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await inbox.refresh(session.wishlist, sessionKey: session.account.userKey)
        }
        .task { await inbox.markAllSeen(session.wishlist) }
    }

    private func sender(_ handoff: Handoff) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if !handoff.seen {
                    Circle()
                        .fill(DromeTheme.accent)
                        .frame(width: 7, height: 7)
                        .accessibilityLabel("New")
                }
                Text(handoff.fromName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                if let date = handoff.createdDate {
                    Text(date, format: .relative(presentation: .named))
                        .font(.caption)
                        .foregroundStyle(DromeTheme.muted)
                }
            }
            if !handoff.note.isEmpty {
                Text(handoff.note)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func play(from index: Int) {
        let songs = inbox.items.map(\.song)
        guard songs.indices.contains(index) else { return }
        player.play(songs, startAt: index,
                    context: PlaybackContext(label: "Sent to You", kind: .search))
    }
}
