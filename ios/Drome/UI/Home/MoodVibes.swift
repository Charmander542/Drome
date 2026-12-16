import SwiftUI

@MainActor
enum MoodPlayer {
    /// Songs from recent vibe Plays — skipped on the next refill so Play feels new.
    private static var recentVibeSongIDs: [String] = []
    private static let recentCap = 160

    /// The artist a Play opens with: the one pictured on the Vibe Tuner.
    struct Opener {
        var artistId: String?
        var name: String
        /// Their songs that fit the vibe, best first, for when the mix has
        /// none of theirs.
        var songs: [Song]

        func wrote(_ song: Song) -> Bool {
            if let artistId, song.artistId == artistId { return true }
            return song.artist?.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    @discardableResult
    static func play(_ vibe: MoodVibe, session: AppSession, opener: Opener? = nil) async -> Bool {
        let player = session.player
        let rotation = session.rotation.excludedIDs
        // Prefer not to open on the track already under the playhead.
        let current: Set<String> = player.current.map { [$0.song.id] } ?? []
        // Tiny libraries: if recent exclusions empty the mix, the builder
        // retries without them.
        var picked = await VibeMixBuilder.build(
            vibe,
            session: session,
            excluded: rotation.union(recentVibeSongIDs).union(current),
            relaxedExcluded: rotation.union(current))
        guard !picked.isEmpty else { return false }
        if let opener {
            picked = opening(picked, with: opener, avoiding: rotation.union(current))
        }

        remember(picked)
        session.ratings.ingest(picked)
        // Always start the vibe — Play is a station button, not "queue for later".
        // adoptUpcomingMix left unrelated music/podcast audio running and only
        // rewrote Up Next, which felt like the tuner was broken.
        player.play(
            picked,
            startAt: 0,
            context: PlaybackContext(label: vibe.title, kind: .mix))
        return true
    }

    /// `mix` opening on the opener's first song in it, or on one of their own
    /// songs when the mix left them out.
    static func opening(_ mix: [Song], with opener: Opener, avoiding: Set<String>) -> [Song] {
        var mix = mix
        if let i = mix.firstIndex(where: opener.wrote) {
            mix.insert(mix.remove(at: i), at: 0)
        } else if let song = opener.songs.first(where: { !avoiding.contains($0.id) }) {
            mix.insert(song, at: 0)
        }
        return mix
    }

    private static func remember(_ songs: [Song]) {
        recentVibeSongIDs.append(contentsOf: songs.map(\.id))
        if recentVibeSongIDs.count > recentCap {
            recentVibeSongIDs = Array(recentVibeSongIDs.suffix(recentCap))
        }
    }

    /// Genre-scoped candidate pool for a vibe from the whole library: Lucky,
    /// a fresh account with nothing to seed from, and topping up a thin mix
    /// (see `VibeMixBuilder`).
    static func gatherPool(vibe: MoodVibe, session: AppSession) async -> [Song] {
        let client = session.client
        if vibe == .lucky {
            // Two pulls so Lucky doesn't recycle the same random page.
            async let a = (try? await client.randomSongs(size: 100)) ?? []
            async let b = (try? await client.randomSongs(size: 100)) ?? []
            return (await a + b).uniquedByID()
        }

        return await gatherPool(taste: VibeEngine.taste(for: vibe), session: session)
    }

    /// Genre pulls for any taste (a station's, or a Made for you season /
    /// weather card's): the library's own tags for its genres first.
    static func gatherPool(taste: VibeEngine.Taste, session: AppSession) async -> [Song] {
        let client = session.client
        let tags = await resolvedFetchTags(for: taste, client: client)
        var pool: [Song] = []

        // Genre-scoped pulls only — untagged randoms used to flood the pool and
        // made Hype/Chill/Focus sound like plain Shuffle All.
        await withTaskGroup(of: [Song].self) { group in
            for tag in tags.prefix(8) {
                group.addTask {
                    var batch = (try? await client.randomSongs(size: 50, genre: tag)) ?? []
                    if batch.count < 20 {
                        batch += (try? await client.songsByGenre(tag, count: 50)) ?? []
                    }
                    return batch
                }
            }
            for await batch in group {
                pool.append(contentsOf: batch)
            }
        }

        // Still thin? Retry remaining tags, then a last-resort untagged pull that
        // pick() will still filter by prefer/avoid.
        if pool.count < 24 {
            let more = Array(tags.dropFirst(8).prefix(6))
            await withTaskGroup(of: [Song].self) { group in
                for tag in more {
                    group.addTask {
                        var batch = (try? await client.songsByGenre(tag, count: 60)) ?? []
                        if batch.isEmpty {
                            batch = (try? await client.randomSongs(size: 40, genre: tag)) ?? []
                        }
                        return batch
                    }
                }
                for await batch in group {
                    pool.append(contentsOf: batch)
                }
            }
        }
        if pool.count < 12 {
            pool += (try? await client.randomSongs(size: 120)) ?? []
        }
        return pool.uniquedByID()
    }

    /// Prefer the library's real genre strings that map into this vibe, then
    /// fall back to the curated fetch list (Cool Jazz, Trap, …).
    private static func resolvedFetchTags(
        for taste: VibeEngine.Taste,
        client: SubsonicClient
    ) async -> [String] {
        var ordered: [String] = []
        var seen = Set<String>()

        func append(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { return }
            ordered.append(trimmed)
        }

        let serverGenres = (try? await client.genres()) ?? []
        let grouped = GenreNormalizer.shared.groupedGenres(serverGenres)
            .filter { taste.prefer.contains($0.displayName) }
            .sorted { $0.songCount > $1.songCount }

        for group in grouped {
            // Raw tags first — Navidrome matches getSongsByGenre / getRandomSongs
            // on the exact library string, not the curated display name.
            for raw in group.rawTags {
                append(raw)
            }
            append(group.displayName)
        }

        for tag in taste.fetch {
            append(tag)
        }
        return ordered
    }
}

struct MoodVibeRail: View {
    @EnvironmentObject private var session: AppSession

    @State private var spinning: MoodVibe?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("What's the vibe?")
                        .font(DromeTheme.headlineFont)
                    Text("The mood stays put. Songs lean toward what you play.")
                        .font(.caption)
                        .foregroundStyle(DromeTheme.muted)
                }
                Spacer()
            }
            .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 16) {
                    ForEach(MoodVibe.spectrum) { vibe in
                        Button {
                            Task { await start(vibe) }
                        } label: {
                            MoodVibeCard(vibe: vibe, isSpinning: spinning == vibe)
                        }
                        .buttonStyle(.plain)
                        .disabled(spinning != nil)
                    }
                }
                .padding(.horizontal, 16)
            }
            .dromeIgnoreMiniPlayerScrollMargin()

            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 16)
            }
        }
    }

    private func start(_ vibe: MoodVibe) async {
        error = nil
        spinning = vibe
        defer { spinning = nil }
        let ok = await MoodPlayer.play(vibe, session: session)
        if !ok {
            error = "Couldn't find tracks for that vibe — try another, or add more music."
        }
    }
}

/// Circular station chip — deliberately not a 148pt square mix tile.
struct MoodVibeCard: View {
    let vibe: MoodVibe
    var isSpinning: Bool = false

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(vibe.wash)
                    .overlay {
                        Circle().stroke(vibe.ink.opacity(0.35), lineWidth: 1.5)
                    }
                Circle()
                    .stroke(vibe.ink.opacity(0.18), lineWidth: 8)
                    .padding(10)
                if isSpinning {
                    ProgressView()
                        .controlSize(.large)
                        .tint(vibe.ink)
                } else {
                    Image(systemName: vibe.symbol)
                        .font(.title.weight(.semibold))
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        .foregroundStyle(vibe.ink)
                }
            }
            .frame(width: 88, height: 88)
            .shadow(color: vibe.ink.opacity(0.22), radius: 10, y: 4)

            VStack(spacing: 2) {
                Text(isSpinning ? "Mixing…" : vibe.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(isSpinning ? "Building mix" : vibe.dialHint)
                    .font(.caption2)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(1)
            }
        }
        .frame(width: 100)
        #if !os(tvOS)
        .hoverEffectDisabled()
        #endif
    }
}

/// Square vibe tile for Recently Played — same footprint as album art cards.
struct MoodVibeTile: View {
    let vibe: MoodVibe
    var isSpinning: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(vibe.wash)
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(vibe.ink.opacity(0.35), lineWidth: 1)
                Image(systemName: vibe.symbol)
                    .font(.system(size: 52, weight: .bold))
                    .foregroundStyle(vibe.ink)
                if isSpinning {
                    ZStack {
                        Color.black.opacity(0.35)
                        VStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.large)
                                .tint(.white)
                            Text("Mixing…")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
            .aspectRatio(1, contentMode: .fit)

            Text(isSpinning ? "Building mix" : vibe.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            Text(isSpinning ? "Starting mix…" : vibe.blurb)
                .font(.caption)
                .foregroundStyle(DromeTheme.muted)
                .lineLimit(1)
        }
        // Used as a plain-style button label: the whole tile takes the tap.
        .contentShape(Rectangle())
        #if !os(tvOS)
        .hoverEffectDisabled()
        #endif
        .scaleEffect(isSpinning ? 0.97 : 1)
        .animation(.easeInOut(duration: 0.15), value: isSpinning)
    }
}
