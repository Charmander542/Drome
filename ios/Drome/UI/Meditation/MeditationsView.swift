import SwiftUI

/// Listen → Meditate: a greeting with your practice numbers, then Continue,
/// Sleep, and every pack. Search covers pack and session titles, teachers
/// and genres.
struct MeditationsView: View {
    @EnvironmentObject private var library: MeditationLibrary
    @EnvironmentObject private var player: MeditationPlayer
    @Environment(\.dromeAccent) private var accent
    @State private var query = ""

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if library.packs.isEmpty {
                    if library.isRefreshing || library.source == .unknown {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 80)
                    } else {
                        setupState
                    }
                } else if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                    searchResults
                } else {
                    header
                    let resume = library.continueSessions
                    if !resume.isEmpty {
                        sessionRail("Continue", resume)
                    }
                    let sleep = library.packs.filter(\.isSleep)
                    let day = library.packs.filter { !$0.isSleep }
                    if !sleep.isEmpty && !day.isEmpty {
                        packRail("Sleep", sleep)
                        packGrid("Meditate", day)
                    } else {
                        packGrid(sleep.isEmpty ? "All Meditations" : "Sleep", library.packs)
                    }
                }
            }
            .padding(.bottom, DromeTheme.Space.xl)
        }
        .refreshable { await library.refresh() }
        .modifier(MeditationSearch(enabled: !library.packs.isEmpty, query: $query))
        .navigationTitle("Meditate")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { library.refreshIfNeeded() }
    }

    // MARK: Header

    private var greeting: String {
        let hour = Calendar.current.component(.hour, from: Date())
        switch hour {
        case 5..<12: return "Good morning"
        case 12..<17: return "Good afternoon"
        case 17..<22: return "Good evening"
        default: return "Time to rest"
        }
    }

    private var header: some View {
        let stats = library.stats
        return VStack(alignment: .leading, spacing: 14) {
            Text(greeting)
                .font(.system(.largeTitle, design: .rounded).weight(.bold))
            HStack(spacing: 10) {
                StatBubble(value: "\(stats.totalMinutes)", label: "minutes")
                StatBubble(value: "\(stats.streak())", label: "day streak")
                StatBubble(value: "\(stats.sessionsFinished)", label: "sessions")
            }
            if let pick = suggestion {
                suggestionCard(pick)
            }
        }
        .padding(.horizontal, DromeTheme.Space.screen)
        .padding(.top, DromeTheme.Space.lg)
    }

    /// Evenings suggest something for sleep; otherwise an unfinished session.
    private var suggestion: MeditationSession? {
        let hour = Calendar.current.component(.hour, from: Date())
        let all = library.allSessions
        guard !all.isEmpty else { return nil }
        let night = hour >= 20 || hour < 5
        let pool = all.filter { $0.isSleep == night }
        let candidates = (pool.isEmpty ? all : pool).filter { !library.isFinished($0) }
        let list = candidates.isEmpty ? (pool.isEmpty ? all : pool) : candidates
        // Same pick all day; a new one tomorrow.
        let day = Calendar.current.ordinality(of: .day, in: .era, for: Date()) ?? 0
        return list[day % list.count]
    }

    private func suggestionCard(_ session: MeditationSession) -> some View {
        let palette = MeditationPalette.forSession(session)
        return Button {
            player.play(session)
        } label: {
            HStack(spacing: 14) {
                MeditationArtwork(session: session, cornerRadius: 14, pixelSize: 300)
                    .frame(width: 76, height: 76)
                VStack(alignment: .leading, spacing: 4) {
                    Text(session.isSleep ? "TONIGHT" : "TODAY")
                        .font(.caption2.weight(.heavy))
                        .tracking(1.5)
                        .opacity(0.8)
                    Text(session.title)
                        .font(.headline)
                        .lineLimit(2)
                    Text(session.lengthText + (session.isLayered ? " · Voice + music" : ""))
                        .font(.caption.weight(.medium))
                        .opacity(0.8)
                }
                .foregroundStyle(.white)
                Spacer(minLength: 0)
                Image(systemName: "play.fill")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(palette.backdrop)
                    .frame(width: 46, height: 46)
                    .background(Circle().fill(Color.white))
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(palette.backdrop))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Play \(session.title)")
    }

    // MARK: Sections

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(DromeTheme.headlineFont)
            .padding(.horizontal, DromeTheme.Space.screen)
            .padding(.top, DromeTheme.Space.xl)
            .padding(.bottom, DromeTheme.Space.md)
    }

    private func sessionRail(_ title: String, _ sessions: [MeditationSession]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionTitle(title)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: DromeTheme.Space.rail) {
                    ForEach(sessions.prefix(12)) { session in
                        Button {
                            player.play(session)
                        } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                ZStack(alignment: .bottomLeading) {
                                    MeditationArtwork(session: session, cornerRadius: 18, pixelSize: 400)
                                        .frame(width: 150, height: 150)
                                    if let progress = library.progress(for: session), progress.duration > 0 {
                                        ProgressCapsule(fraction: progress.position / progress.duration, tint: .white)
                                            .frame(height: 4)
                                            .padding(10)
                                    }
                                }
                                Text(session.title)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(2)
                                    .frame(width: 150, alignment: .leading)
                                Text(remainingText(session))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
            }
            .dromeIgnoreMiniPlayerScrollMargin()
        }
    }

    private func remainingText(_ session: MeditationSession) -> String {
        guard let progress = library.progress(for: session) else { return session.lengthText }
        return MeditationFormat.minutes(max(60, progress.duration - progress.position)) + " left"
    }

    private func packRail(_ title: String, _ packs: [MeditationPack]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionTitle(title)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: DromeTheme.Space.rail) {
                    ForEach(packs) { pack in
                        NavigationLink {
                            MeditationPackView(pack: pack)
                        } label: {
                            PackCard(pack: pack, width: 150)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
            }
            .dromeIgnoreMiniPlayerScrollMargin()
        }
    }

    private func packGrid(_ title: String, _ packs: [MeditationPack]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionTitle(title)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)],
                      alignment: .leading, spacing: 18) {
                ForEach(packs) { pack in
                    NavigationLink {
                        MeditationPackView(pack: pack)
                    } label: {
                        PackCard(pack: pack, width: nil)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, DromeTheme.Space.screen)
        }
    }

    // MARK: Search

    @ViewBuilder
    private var searchResults: some View {
        let results = library.search(query)
        if results.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("Nothing matches “\(query)”.")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 60)
        } else {
            if !results.packs.isEmpty {
                packGrid("Packs", results.packs)
            }
            if !results.sessions.isEmpty {
                sectionTitle("Sessions")
                VStack(spacing: 4) {
                    ForEach(results.sessions) { session in
                        SessionRow(session: session, showPack: true)
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
            }
        }
    }

    // MARK: Setup

    private var setupState: some View {
        VStack(spacing: 18) {
            MeditationScene(seed: "setup", palette: .forSeed("setup-day", night: false))
                .frame(width: 140, height: 140)
                .clipShape(Circle())
            Text("Add Meditations")
                .font(.title2.weight(.bold))
            VStack(alignment: .leading, spacing: 10) {
                setupStep(1, "Put each pack or course in its own folder; each file is a session.")
                setupStep(2, "In Navidrome → Settings → Libraries, add the folder as a library named “Meditation” (or “Sleep”, “Mindfulness”).")
                setupStep(3, "For a session with separate voice and music, name the files “Title (Vocals)” and “Title (Background)”. You'll get a voice slider.")
            }
            .padding(.horizontal, 28)
            Text("Or tag albums with the genre “Meditation” or “Sleep” in your music library.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            if let error = library.lastError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red.opacity(0.85))
                    .padding(.horizontal, 32)
            }
            Button {
                Task { await library.refresh() }
            } label: {
                Text("Check Again")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DromeTheme.contrastingInk(on: accent))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(accent))
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    private func setupStep(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)")
                .font(.caption.weight(.heavy))
                .foregroundStyle(DromeTheme.contrastingInk(on: accent))
                .frame(width: 20, height: 20)
                .background(accent, in: Circle())
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct MeditationSearch: ViewModifier {
    let enabled: Bool
    @Binding var query: String

    func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $query,
                               placement: .navigationBarDrawer(displayMode: .automatic),
                               prompt: "Sleep, breathing, a teacher…")
        } else {
            content
        }
    }
}

struct PackCard: View {
    let pack: MeditationPack
    let width: CGFloat?
    @EnvironmentObject private var library: MeditationLibrary

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            MeditationArtwork(pack: pack, cornerRadius: 18, pixelSize: 500)
                .aspectRatio(1, contentMode: .fit)
                .frame(width: width)
            Text(pack.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)
                .frame(width: width, alignment: .leading)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: width, alignment: .leading)
        }
        .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
    }

    private var detail: String {
        let sessions = library.sessionsByPack[pack.id]
        let count = sessions?.count ?? pack.trackCount ?? 0
        let length = MeditationFormat.minutes(TimeInterval(pack.duration ?? 0))
        if count <= 1 { return length }
        return "\(count) sessions"
    }
}

/// One session in a list: number or check, title, length, voice badge.
struct SessionRow: View {
    let session: MeditationSession
    var showPack = false
    @EnvironmentObject private var library: MeditationLibrary
    @EnvironmentObject private var player: MeditationPlayer
    @EnvironmentObject private var downloads: DownloadManager

    private var downloaded: Bool { session.songs.allSatisfy { downloads.isDownloaded($0.id) } }

    var body: some View {
        let palette = MeditationPalette.forSession(session)
        let current = player.session?.id == session.id
        let finished = library.isFinished(session)
        Button {
            if current { player.playPause() } else { player.play(session) }
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(finished ? palette.backdrop : Color.white.opacity(0.08))
                    if current && player.isPlaying {
                        Image(systemName: "waveform")
                            .symbolEffect(.variableColor.iterative, isActive: true)
                            .foregroundStyle(finished ? .white : palette.backdrop)
                    } else if finished {
                        Image(systemName: "checkmark").font(.subheadline.weight(.bold)).foregroundStyle(.white)
                    } else {
                        Image(systemName: "play.fill").font(.caption.weight(.bold)).foregroundStyle(palette.backdrop)
                    }
                }
                .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text(session.title)
                        .font(DromeTheme.rowTitle)
                        .foregroundStyle(current ? palette.backdrop : .primary)
                        .lineLimit(2)
                    HStack(spacing: 6) {
                        if downloaded {
                            Image(systemName: "arrow.down.circle.fill")
                                .accessibilityLabel("Downloaded")
                        }
                        Text(showPack ? "\(session.packTitle) · \(session.lengthText)" : session.lengthText)
                        if session.isLayered {
                            Label("Voice + music", systemImage: "slider.horizontal.3")
                                .labelStyle(.titleAndIcon)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if downloaded {
                Button(role: .destructive) {
                    for song in session.songs { downloads.remove(songId: song.id) }
                } label: {
                    Label("Remove Download", systemImage: "trash")
                }
            } else {
                Button {
                    downloads.download(session.songs, albumId: session.packID, albumName: session.packTitle)
                } label: {
                    Label("Download", systemImage: "arrow.down.circle")
                }
            }
            if library.progress(for: session) != nil {
                Button {
                    library.resetProgress(session)
                } label: {
                    Label(finished ? "Mark Not Done" : "Start Over Next Time", systemImage: "arrow.counterclockwise")
                }
            }
        }
    }
}
