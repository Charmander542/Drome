import Foundation

enum LyricsWordTiming: String, Equatable {
    /// Enhanced LRC / measured word stamps from the file.
    case measured
    /// Line-synced LRC with paced word starts.
    case approximated
    /// Plain text or no usable timing.
    case none
}

struct LyricsDocument {
    var lines: [LRCParser.Line]
    var synced: Bool
    var source: String
    /// Extra shift applied after parse (Navidrome structured offset, duration
    /// scale residue, etc.) — informational for the UI.
    var timingOffsetMs: Int
    /// LRCLIB / sidecar duration used for scaling, when known.
    var matchedDurationSec: Int?
    /// Whether karaoke uses real word stamps or paced approximations.
    var wordTiming: LyricsWordTiming
    /// Companion `[drome-aligned:vN]` tag when present in the raw LRC.
    var alignedMarker: String?
    /// LRCLIB entry id when known (from live fetch or `[drome-lrclib-id:]`).
    var lrclibId: Int?
    /// Fingerprint of line starts + aligned marker + provenance — drives nudge reset.
    var timingStamp: String

    init(
        lines: [LRCParser.Line],
        synced: Bool,
        source: String,
        timingOffsetMs: Int = 0,
        matchedDurationSec: Int? = nil,
        wordTiming: LyricsWordTiming? = nil,
        alignedMarker: String? = nil,
        lrclibId: Int? = nil
    ) {
        self.lines = lines
        self.synced = synced
        self.source = source
        self.timingOffsetMs = timingOffsetMs
        self.matchedDurationSec = matchedDurationSec
        self.alignedMarker = alignedMarker
        self.lrclibId = lrclibId
        // Include duration + id so a wrong-cut cache entry invalidates nudge state.
        var marker = alignedMarker ?? ""
        if let matchedDurationSec {
            marker += "|dur:\(matchedDurationSec)"
        }
        if let lrclibId {
            marker += "|id:\(lrclibId)"
        }
        self.timingStamp = LRCParser.timingStamp(lines: lines, alignedMarker: marker.isEmpty ? nil : marker)
        if let wordTiming {
            self.wordTiming = wordTiming
        } else if !synced {
            self.wordTiming = .none
        } else if lines.contains(where: { $0.words.contains(where: \.measured) }) {
            self.wordTiming = .measured
        } else {
            self.wordTiming = .approximated
        }
    }
}

/// Lyrics lookup pipeline, in priority order:
/// 1. Offline download companion `.lrc` (written when a track is downloaded)
/// 2. Companion library sidecar (raw `.lrc` next to the file — keeps word stamps)
/// 3. Navidrome `getLyricsBySongId` when it has usable line timing
/// 4. LRCLIB public API (matched by artist/title/duration; prefers word-synced
///    `lyricsfile` → Enhanced LRC)
///
/// Line-only sidecar / Navidrome hits do **not** short-circuit when online —
/// LRCLIB Word Synced can still upgrade them to measured word karaoke.
/// Network hits stay in a small **session** memory cache — SQLite is not used.
/// The current song and the next one are fetched in full as soon as playback
/// reaches them, parsed locally, then dropped about 90s after they leave the
/// playhead. Offline downloads keep their own `.lrc` next to the audio file.
///
/// Timestamps are aligned to the local file: LRC `[offset:]` tags, OpenSubsonic
/// `offset`, and mild duration scaling when the matched master is a near-cut.
actor LyricsService {
    private let database: AppDatabase
    private let client: SubsonicClient
    private let lrclib: LRCLIBClient
    private let wishlist: DromeWishlistClient?
    private let serverKey: String
    /// Resolves a local offline `.lrc` path for a song id (DownloadManager).
    private let offlineLyricsURL: (@Sendable (String) -> URL?)?

    /// Bumped when matching / alignment rules change so old hits refetch once.
    /// v6: hard duration reject (~3s) + provenance stamps invalidate wrong cuts.
    private static let lrclibSource = "lrclib.v6"
    private static let navidromeSource = "navidrome.v6"
    private static let sidecarSource = "sidecar.v2"
    static let offlineSource = "offline.v2"

    private struct FetchedLyrics {
        var content: String
        var synced: Bool
        var source: String
        var structuredOffsetMs: Int = 0
        var matchedDurationSec: Int? = nil
        var lrclibId: Int? = nil
    }

    private enum MemoryEntry {
        case hit(LyricsDocument)
        case miss
    }

    /// Soft cap. Playback only needs the current song, the next one, and a
    /// couple just left — the rest expire.
    private static let memoryCap = 8
    /// How long a song that is no longer current or up next keeps its sheet.
    private static let staleAfter: TimeInterval = 90
    private var memory: [String: MemoryEntry] = [:]
    private var memoryOrder: [String] = []
    private var touched: [String: Date] = [:]
    /// Current song and the immediate next one. Never expired while pinned.
    private var pinned: Set<String> = []
    private var epochs: [String: Int] = [:]
    private var inflight: [String: (epoch: Int, task: Task<LyricsDocument?, Never>)] = [:]
    private var expiryTask: Task<Void, Never>?

    init(
        database: AppDatabase,
        client: SubsonicClient,
        serverKey: String,
        wishlist: DromeWishlistClient? = nil,
        offlineLyricsURL: (@Sendable (String) -> URL?)? = nil
    ) {
        self.database = database
        self.client = client
        self.lrclib = LRCLIBClient(session: client.session)
        self.wishlist = wishlist
        self.serverKey = serverKey
        self.offlineLyricsURL = offlineLyricsURL
        // Reclaim older on-disk lyrics / FTS rows for this server.
        try? database.clearLyrics(serverKey: serverKey)
    }

    /// Lyrics for the song, with swear words hidden while Clean mode is on.
    func lyrics(for song: Song, allowNetwork: Bool = true) async -> LyricsDocument? {
        guard let document = await unfilteredLyrics(for: song, allowNetwork: allowNetwork) else {
            return nil
        }
        return CleanMode.masksLyrics ? CleanMode.masked(document) : document
    }

    private func unfilteredLyrics(for song: Song, allowNetwork: Bool) async -> LyricsDocument? {
        if let entry = memory[song.id] {
            switch entry {
            case .hit(let document): return document
            case .miss: return nil
            }
        }

        let epoch = epochs[song.id, default: 0]
        if let running = inflight[song.id], running.epoch == epoch {
            return await running.task.value
        }
        let task = Task { await self.resolve(song: song, allowNetwork: allowNetwork, epoch: epoch) }
        inflight[song.id] = (epoch, task)
        let document = await task.value
        if inflight[song.id]?.epoch == epoch {
            inflight[song.id] = nil
        }
        return document
    }

    /// Fetch and parse the whole sheet for the song that just started, and the
    /// next one, so Now Playing reads a local document. Unpinned sheets expire
    /// `staleAfter` later.
    func noteNowPlaying(current: Song, upcoming: Song?) async {
        let now = Date()
        var pins: Set<String> = [current.id]
        if let upcoming, upcoming.id != current.id {
            pins.insert(upcoming.id)
        }
        for id in pinned where !pins.contains(id) {
            touched[id] = now
        }
        pinned = pins
        _ = await lyrics(for: current)
        if let upcoming, upcoming.id != current.id {
            _ = await lyrics(for: upcoming)
        }
        let fresh = Date()
        for id in pins {
            touched[id] = fresh
        }
        sweepExpired()
        armExpiry()
    }

    private func resolve(song: Song, allowNetwork: Bool, epoch: Int) async -> LyricsDocument? {
        if epochs[song.id, default: 0] != epoch { return nil }

        var lineOnlyOffline: LyricsDocument?
        if let offline = loadOffline(song: song) {
            // Keep measured offline karaoke. Line-only offline can still upgrade
            // via network when Word Synced lyricsfile is available.
            if offline.wordTiming == .measured || !allowNetwork {
                guard epochs[song.id, default: 0] == epoch else { return nil }
                remember(songId: song.id, document: offline)
                return offline
            }
            lineOnlyOffline = offline
        }

        guard allowNetwork else { return nil }
        let fresh = await fetch(song: song).map { payload in
            document(
                from: payload.content,
                synced: payload.synced,
                source: payload.source,
                songDuration: song.duration,
                structuredOffsetMs: payload.structuredOffsetMs,
                matchedDurationSec: payload.matchedDurationSec,
                lrclibId: payload.lrclibId)
        }
        guard epochs[song.id, default: 0] == epoch else { return nil }
        // A failed upgrade must not throw away a line-synced sheet already on disk.
        if fresh == nil, let lineOnlyOffline {
            remember(songId: song.id, document: lineOnlyOffline)
            return lineOnlyOffline
        }
        remember(songId: song.id, document: fresh)
        return fresh
    }

    /// True if this session already resolved lyrics (hit or miss) for the song.
    func isCached(_ song: Song) -> Bool {
        memory[song.id] != nil
    }

    /// Drops the session entry and refetches (for a "reload lyrics" affordance).
    func refetch(for song: Song) async -> LyricsDocument? {
        epochs[song.id, default: 0] += 1
        forget(songId: song.id)
        return await lyrics(for: song, allowNetwork: true)
    }

    /// Fetches lyrics (sidecar → Navidrome → LRCLIB) and writes raw LRC to `url`
    /// for offline Now Playing. Returns false when nothing usable was found.
    @discardableResult
    func persistOfflineLyrics(for song: Song, to url: URL) async -> Bool {
        if let existing = try? String(contentsOf: url, encoding: .utf8),
           !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           LRCLIBClient.hasWordSync(existing),
           LRCLIBClient.provenanceDurationMatchesTrack(existing, trackDurationSec: song.duration) {
            // Measured word karaoke already on disk for this cut.
            return true
        }
        guard let payload = await fetch(song: song) else {
            // Keep a previously written line-only file if fetch fails.
            if let existing = try? String(contentsOf: url, encoding: .utf8),
               !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            return false
        }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            try payload.content.write(to: url, atomically: true, encoding: .utf8)
            forget(songId: song.id)
            return true
        } catch {
            return false
        }
    }

    private func loadOffline(song: Song) -> LyricsDocument? {
        guard let url = offlineLyricsURL?(song.id),
              let content = try? String(contentsOf: url, encoding: .utf8),
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        // Wrong-cut offline LRC (e.g. 214s radio stamps on a 311s album file)
        // must not short-circuit measured karaoke.
        if LRCParser.isSynced(content),
           !LRCLIBClient.provenanceDurationMatchesTrack(content, trackDurationSec: song.duration) {
            return nil
        }
        let synced = LRCParser.isSynced(content)
        let matched = LRCLIBClient.parseProvenanceDurationSec(content).map { Int($0.rounded()) }
        let id = LRCLIBClient.parseProvenanceId(content)
        return document(
            from: content,
            synced: synced,
            source: Self.offlineSource,
            songDuration: song.duration,
            matchedDurationSec: matched,
            lrclibId: id)
    }

    private func fetch(song: Song) async -> FetchedLyrics? {
        // Unsynced Navidrome text used to short-circuit before LRCLIB — songs
        // with embedded plain lyrics (e.g. some Kanye tags) never got karaoke.
        // Line-synced sidecar / Navidrome also used to win before LRCLIB, which
        // blocked Word Synced `lyricsfile` upgrades — keep those as fallbacks.
        var unsyncedFallback: FetchedLyrics?
        var lineSyncedFallback: FetchedLyrics?

        // 1. Companion raw sidecar — accept immediately when it already has
        // Enhanced LRC word stamps *for this duration*; otherwise keep for after
        // LRCLIB (or drop if stamped for a different cut).
        if let wishlist,
           let sidecar = try? await wishlist.trackLyrics(
            title: song.title, artist: song.artist ?? ""),
           sidecar.found,
           let content = sidecar.content, !content.isEmpty {
            let synced = sidecar.synced || LRCParser.isSynced(content)
            let durationOk = LRCLIBClient.provenanceDurationMatchesTrack(
                content, trackDurationSec: song.duration)
            let matched = LRCLIBClient.parseProvenanceDurationSec(content).map { Int($0.rounded()) }
            let id = LRCLIBClient.parseProvenanceId(content)
            if synced, LRCLIBClient.hasWordSync(content), durationOk {
                return FetchedLyrics(
                    content: content,
                    synced: true,
                    source: Self.sidecarSource,
                    matchedDurationSec: matched,
                    lrclibId: id)
            }
            if synced, durationOk {
                lineSyncedFallback = FetchedLyrics(
                    content: content,
                    synced: true,
                    source: Self.sidecarSource,
                    matchedDurationSec: matched,
                    lrclibId: id)
            } else if !synced {
                unsyncedFallback = FetchedLyrics(
                    content: content, synced: false, source: Self.sidecarSource)
            }
            // Mismatched-duration word/line sidecar: fall through to LRCLIB.
        }

        // 2. Navidrome structured lyrics — prefer timed; defer plain to after LRCLIB.
        if let structured = try? await client.lyrics(songId: song.id),
           let best = preferTimed(structured),
           let lines = best.line, !lines.isEmpty {
            let hasTiming = lines.contains { $0.start != nil }
            let offsetMs = best.offset ?? 0
            let content = LRCParser.serialize(
                lines: lines.map { ($0.start, $0.value) },
                offsetMs: offsetMs)
            if hasTiming {
                // Structured lyrics are line-level — keep as fallback so LRCLIB
                // Word Synced can still upgrade to measured word karaoke.
                if lineSyncedFallback == nil {
                    lineSyncedFallback = FetchedLyrics(
                        content: content,
                        synced: true,
                        source: Self.navidromeSource,
                        structuredOffsetMs: offsetMs)
                }
            } else if unsyncedFallback == nil {
                unsyncedFallback = FetchedLyrics(
                    content: content,
                    synced: false,
                    source: Self.navidromeSource,
                    structuredOffsetMs: offsetMs)
            }
        }

        // 3. LRCLIB — Word Synced lyricsfile (as Enhanced LRC) wins; else line LRC.
        // Match uses song.duration (/api/get + ranked search); rejects Δ>~3s.
        if let artist = song.artist,
           let result = try? await lrclib.lyrics(
            artist: artist, title: song.title,
            album: song.album, duration: song.duration) {
            let matchedDuration = result.duration.map { Int($0.rounded()) }
            if let lrc = result.syncedLyrics, !lrc.isEmpty {
                if LRCLIBClient.hasWordSync(lrc) || lineSyncedFallback == nil {
                    return FetchedLyrics(
                        content: lrc,
                        synced: true,
                        source: Self.lrclibSource,
                        matchedDurationSec: matchedDuration,
                        lrclibId: result.id)
                }
            }
            if unsyncedFallback == nil,
               let plain = result.plainLyrics, !plain.isEmpty {
                unsyncedFallback = FetchedLyrics(
                    content: plain,
                    synced: false,
                    source: Self.lrclibSource,
                    matchedDurationSec: matchedDuration,
                    lrclibId: result.id)
            }
        }

        return lineSyncedFallback ?? unsyncedFallback
    }

    /// Prefer entries that actually carry line start times. A `synced: true`
    /// flag with nil starts is treated as unsynced so we can still ask LRCLIB.
    private func preferTimed(_ items: [StructuredLyrics]) -> StructuredLyrics? {
        items.first(where: { $0.line?.contains(where: { $0.start != nil }) == true })
            ?? items.first(where: { $0.synced == true })
            ?? items.first
    }

    private func remember(songId: String, document: LyricsDocument?) {
        if memory[songId] == nil {
            memoryOrder.append(songId)
        }
        memory[songId] = document.map { .hit($0) } ?? .miss
        touched[songId] = Date()
        if let document {
            CleanMode.noteLyrics(document, songId: songId)
        }
        while memoryOrder.count > Self.memoryCap {
            guard let idx = memoryOrder.firstIndex(where: { !pinned.contains($0) }) else { break }
            let evicted = memoryOrder.remove(at: idx)
            memory.removeValue(forKey: evicted)
            touched.removeValue(forKey: evicted)
        }
    }

    private func forget(songId: String) {
        memory.removeValue(forKey: songId)
        memoryOrder.removeAll { $0 == songId }
        touched.removeValue(forKey: songId)
    }

    private func sweepExpired() {
        let now = Date()
        let stale = memory.keys.filter { id in
            !pinned.contains(id)
                && now.timeIntervalSince(touched[id] ?? .distantPast) >= Self.staleAfter
        }
        for id in stale {
            forget(songId: id)
        }
    }

    private func armExpiry() {
        expiryTask?.cancel()
        expiryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.staleAfter * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            await self.sweepExpired()
        }
    }

    private func document(
        from content: String,
        synced: Bool,
        source: String,
        songDuration: Int?,
        structuredOffsetMs: Int = 0,
        matchedDurationSec: Int? = nil,
        lrclibId: Int? = nil
    ) -> LyricsDocument {
        // Embedded `[offset:]` is applied inside the parser. Structured offset
        // is also written into the serialized LRC when caching from Navidrome.
        let parsed = LRCParser.parseDetailed(content, applyEmbeddedOffset: true)
        var lines = parsed.lines
        let resolvedId = lrclibId ?? LRCLIBClient.parseProvenanceId(content)
        let resolvedMatched = matchedDurationSec
            ?? LRCLIBClient.parseProvenanceDurationSec(content).map { Int($0.rounded()) }

        // Duration scale only when we know the remote master's length (LRCLIB).
        // Never invent a scale from the last lyric stamp — sidecar / embedded
        // LRC is already timed for this file and stretching it causes mid-song drift.
        //
        // After scaling, record the timebase stamps now live on (`songDuration`)
        // so LyricsView’s playhead realign applies a *delta* scale instead of
        // stretching from the LRCLIB master a second time (mid-song drift).
        var alignedDurationSec = resolvedMatched
        if synced,
           let songDuration, songDuration > 0,
           let fromSec = resolvedMatched, fromSec > 0 {
            let scaled = LRCParser.scale(
                lines,
                fromDurationMs: fromSec * 1000,
                toDurationMs: songDuration * 1000)
            if scaled.map(\.startMs) != lines.map(\.startMs) {
                lines = scaled
                alignedDurationSec = songDuration
            }
        }

        return LyricsDocument(
            lines: lines,
            synced: synced,
            source: source,
            timingOffsetMs: structuredOffsetMs,
            matchedDurationSec: alignedDurationSec,
            alignedMarker: parsed.alignedMarker,
            lrclibId: resolvedId)
    }
}

/// The per-song lyrics sync the listener sets in the player ("Sync",
/// listen-to-align). Shared so Karaoke lights lines when the player would.
enum LyricsSyncOffsets {
    static func offsetKey(serverKey: String, songId: String) -> String {
        "drome.lyricsSyncOffset.\(serverKey).\(songId)"
    }

    static func loadOffset(
        serverKey: String,
        songId: String,
        source: String?,
        stamp: String
    ) -> Int {
        let key = offsetKey(serverKey: serverKey, songId: songId)
        guard let stored = UserDefaults.standard.dictionary(forKey: key) else {
            // Legacy unscoped Int — migrate once, then drop.
            let legacyKey = "drome.lyricsSyncOffset.\(songId)"
            let legacy = UserDefaults.standard.integer(forKey: legacyKey)
            if legacy != 0 {
                saveOffset(
                    legacy,
                    serverKey: serverKey,
                    songId: songId,
                    source: source,
                    stamp: stamp)
                UserDefaults.standard.removeObject(forKey: legacyKey)
            }
            return legacy
        }
        let ms = stored["ms"] as? Int ?? 0
        guard ms != 0 else { return 0 }
        if let savedStamp = stored["stamp"] as? String {
            // Reset only when the stamp fingerprint changes (companion rewrite).
            if savedStamp != stamp {
                return 0
            }
            return ms
        }
        // Migrated {ms, source} without stamp — keep once, then persist stamp.
        saveOffset(ms, serverKey: serverKey, songId: songId, source: source, stamp: stamp)
        return ms
    }

    static func saveOffset(
        _ ms: Int,
        serverKey: String,
        songId: String,
        source: String?,
        stamp: String?
    ) {
        let key = offsetKey(serverKey: serverKey, songId: songId)
        if ms == 0 {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            var payload: [String: Any] = ["ms": ms]
            if let source {
                payload["source"] = source
            }
            if let stamp, !stamp.isEmpty {
                payload["stamp"] = stamp
            }
            UserDefaults.standard.set(payload, forKey: key)
        }
    }
}

extension LyricsDocument {
    /// LRCLIB stamps re-timed once to the length of the file actually
    /// playing, when LRCLIB's timed master is a slightly different cut.
    ///
    /// `matchedDurationSec` is the timebase the stamps already live on
    /// (master, or an earlier library-duration align), so this never
    /// re-stretches from the raw LRCLIB length after `LyricsService` scaled.
    func realigned(toDurationSec toSec: Int) -> LyricsDocument {
        guard source.hasPrefix("lrclib"),
              let fromSec = matchedDurationSec, fromSec > 0,
              toSec > 0, toSec != fromSec
        else { return self }
        let scaled = LRCParser.scale(lines, fromDurationMs: fromSec * 1000, toDurationMs: toSec * 1000)
        guard scaled.map(\.startMs) != lines.map(\.startMs) else {
            // Within the no-op band: still remember the live duration so a
            // later duration refine doesn't scale from a stale master.
            var copy = self
            copy.matchedDurationSec = toSec
            return copy
        }
        return LyricsDocument(
            lines: scaled,
            synced: synced,
            source: source,
            timingOffsetMs: timingOffsetMs,
            matchedDurationSec: toSec,
            wordTiming: wordTiming,
            alignedMarker: alignedMarker,
            lrclibId: lrclibId)
    }
}
