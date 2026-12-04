import SwiftUI

/// Opt in to sharing what you play with housemates, and see / hide what's shared.
struct HousemateSettingsView: View {
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var injectedSession: AppSession

    /// Saving a companion URL swaps in a new session while Settings is open;
    /// always talk to the live one.
    private var session: AppSession { env.session ?? injectedSession }

    @State private var sharing = false
    @State private var hidden = 0
    @State private var plays: [SharedPlay] = []
    @State private var isLoading = true
    @State private var isSaving = false
    @State private var error: String?

    var body: some View {
        List {
            Section {
                Toggle(isOn: Binding(get: { sharing }, set: { on in Task { await setSharing(on) } })) {
                    Text("Share what I play")
                }
                .tint(DromeTheme.accent)
                .disabled(isLoading || isSaving)
            } footer: {
                Text("Your last 50 plays from the past week show on Home for other people on this server who share too, and each of you gets a daily mixtape made from both your plays. You only see theirs while you share yours. Turning this off deletes what you've shared.")
            }
            .listRowBackground(DromeTheme.elevated)

            if let error {
                Section {
                    Text(error)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                }
                .listRowBackground(DromeTheme.elevated)
            }

            if sharing {
                Section {
                    if plays.isEmpty {
                        Text("Nothing shared yet. Songs show up here once you've listened for 30 seconds.")
                            .font(.subheadline)
                            .foregroundStyle(DromeTheme.muted)
                    } else {
                        ForEach(plays, id: \.song.id) { play in
                            sharedRow(play)
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button("Hide", systemImage: "eye.slash") {
                                        Task { await hide(play.song) }
                                    }
                                    .tint(.gray)
                                }
                                .contextMenu {
                                    Button("Hide from Housemates", systemImage: "eye.slash") {
                                        Task { await hide(play.song) }
                                    }
                                }
                        }
                    }
                } header: {
                    Text("What you're sharing")
                } footer: {
                    if !plays.isEmpty {
                        Text("Swipe a song to hide it. Hidden songs stay out of what you share, now and later.")
                    }
                }
                .listRowBackground(DromeTheme.elevated)

                if hidden > 0 {
                    Section {
                        Button("Share Hidden Songs Again (\(hidden))") {
                            Task { await unhideAll() }
                        }
                        .foregroundStyle(DromeTheme.accent)
                    }
                    .listRowBackground(DromeTheme.elevated)
                }
            }
        }
        .settingsListPage()
        .navigationTitle("Housemates")
        .task { await load() }
        .refreshable { await load() }
    }

    private func sharedRow(_ play: SharedPlay) -> some View {
        HStack(spacing: 12) {
            RemoteImage(url: session.artworkURL(for: play.song, size: 96))
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(play.song.title)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(play.song.displayArtist)
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private func load() async {
        error = nil
        if let settings = await HousemateSync.shared.refreshSettings(session) {
            sharing = settings.sharing
            hidden = settings.hidden
        } else {
            sharing = HousemateSync.shared.isSharing(session)
            error = "Couldn't reach the companion."
        }
        isLoading = false
        if sharing, let client = session.wishlist {
            await HousemateSync.shared.flush(session)
            plays = (try? await client.mySharedPlays()) ?? plays
        } else {
            plays = []
        }
    }

    private func setSharing(_ on: Bool) async {
        isSaving = true
        error = nil
        defer { isSaving = false }
        do {
            let settings = try await HousemateSync.shared.setSharing(on, session)
            sharing = settings.sharing
            hidden = settings.hidden
            plays = []
        } catch {
            DromeDiagnostics.log("housemates set sharing failed: \(error)")
            self.error = error.localizedDescription
        }
    }

    private func hide(_ song: Song) async {
        guard let client = session.wishlist else { return }
        let before = plays
        plays.removeAll { $0.song.id == song.id }
        do {
            try await client.hideSharedSong(id: song.id)
            hidden += 1
        } catch {
            plays = before
            self.error = error.localizedDescription
        }
    }

    private func unhideAll() async {
        guard let client = session.wishlist else { return }
        do {
            try await client.unhideAllSharedSongs()
            hidden = 0
            // The companion keeps hidden songs' plays, so they're back now.
            plays = (try? await client.mySharedPlays()) ?? plays
        } catch {
            self.error = error.localizedDescription
        }
    }
}
