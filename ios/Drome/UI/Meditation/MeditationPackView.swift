import SwiftUI

/// A pack: big art over its own color, a Play button for the next session
/// you haven't finished, then every session.
struct MeditationPackView: View {
    let pack: MeditationPack

    @EnvironmentObject private var library: MeditationLibrary
    @EnvironmentObject private var player: MeditationPlayer
    @State private var sessions: [MeditationSession] = []
    @State private var loading = true
    @State private var error: String?

    private var palette: MeditationPalette { .forPack(pack) }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                header
                VStack(alignment: .leading, spacing: 4) {
                    if loading && sessions.isEmpty {
                        ProgressView().frame(maxWidth: .infinity).padding(.vertical, 40)
                    } else if let error, sessions.isEmpty {
                        Text(error).font(.footnote).foregroundStyle(.red).padding(.vertical, 20)
                    } else if sessions.isEmpty {
                        Text("The server didn't list any tracks in this album. Pull down to try again.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .multilineTextAlignment(.center)
                            .padding(.vertical, 20)
                    } else {
                        ForEach(sessions) { session in
                            SessionRow(session: session)
                        }
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.top, 16)
                .padding(.bottom, DromeTheme.Space.xl)
            }
        }
        .background(DromeTheme.background)
        .navigationTitle(pack.title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load(force: true) }
    }

    private var header: some View {
        VStack(spacing: 14) {
            MeditationArtwork(pack: pack, cornerRadius: 28, pixelSize: 900)
                .frame(width: 220, height: 220)
                .shadow(color: .black.opacity(0.25), radius: 20, y: 10)
                .padding(.top, 20)
            Text(pack.title)
                .font(.system(.title2, design: .rounded).weight(.bold))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Text(detailLine)
                .font(.subheadline.weight(.medium))
                .opacity(0.8)
            if let next = nextSession {
                Button {
                    player.play(next)
                } label: {
                    Label(playLabel(next), systemImage: "play.fill")
                        .font(.headline)
                        .foregroundStyle(palette.backdrop)
                        .padding(.horizontal, 28)
                        .padding(.vertical, 14)
                        .background(Capsule().fill(Color.white))
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
                ListenDownloadButton(
                    songs: sessions.flatMap(\.songs),
                    albumID: pack.id,
                    albumName: pack.title)
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity)
        .padding(.bottom, 24)
        .background(
            LinearGradient(colors: [palette.backdrop, palette.backdrop.opacity(0.55), DromeTheme.background],
                           startPoint: .top, endPoint: .bottom))
    }

    private var detailLine: String {
        var parts: [String] = []
        if let teacher = pack.displayTeacher { parts.append(teacher) }
        if sessions.count > 1 { parts.append("\(sessions.count) sessions") }
        let total = sessions.isEmpty ? TimeInterval(pack.duration ?? 0) : sessions.reduce(0) { $0 + $1.duration }
        if total > 0 { parts.append(MeditationFormat.minutes(total)) }
        return parts.joined(separator: " · ")
    }

    /// First unfinished session, else the first one.
    private var nextSession: MeditationSession? {
        sessions.first { !library.isFinished($0) } ?? sessions.first
    }

    private func playLabel(_ session: MeditationSession) -> String {
        if sessions.count <= 1 { return "Play" }
        if let progress = library.progress(for: session), !progress.finished, progress.position > 30 {
            return "Continue Session \(session.index + 1)"
        }
        return session.index == 0 ? "Start" : "Play Session \(session.index + 1)"
    }

    private func load(force: Bool = false) async {
        loading = true
        defer { loading = false }
        do {
            sessions = force ? try await library.loadSessions(for: pack) : try await library.sessions(for: pack)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}
