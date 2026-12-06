import Combine
import Foundation

extension Notification.Name {
    /// PlayerEngine gave up on an instrumental (it failed or stalled) and
    /// went back to the normal track. userInfo: songID, reason.
    static let dromeSingAlongAbandoned = Notification.Name("dromeSingAlongAbandoned")
}

/// Companion answer for one song's instrumental.
struct SingAlongStatus: Decodable, Equatable {
    /// ready | queued | processing | failed | none | unavailable
    var state: String
    /// Vocal levels (percent) the companion premixed, when ready. 0 = instrumental.
    var levels: [Int]?
    var progress: Double?
    var ahead: Int?
    var error: String?
    /// The companion has the unchanged song on the mixes' timeline (vocals=100).
    var original: Bool?
    /// The companion has a singing timeline for the song.
    var activity: Bool?
}

/// Karaoke mode: plays instrumentals (vocals removed by the companion's
/// Demucs queue) in place of the normal track. Lives on the session so it
/// survives leaving the Lyrics tab; deliberately not saved across launches.
///
/// While on, it follows the playing song. The song it was turned on for is
/// separated by the companion (polled until ready); the URL goes to
/// PlayerEngine, which swaps sources at the same position. Later songs stay
/// karaoke only if their karaoke version already exists — otherwise karaoke
/// turns itself off rather than queueing a separation for every song.
///
/// Vocal level: the companion premixes a few levels per song (e.g. 0/20/45%);
/// 100 means the normal track. Changing it swaps to that mix at the same spot.
@MainActor
final class SingAlongController: ObservableObject {
    enum Phase: Equatable {
        case off
        /// Asking the companion whether it can make instrumentals.
        case checking
        /// Queued (`ahead` songs first) or separating (`progress` 0…1).
        case preparing(progress: Double?, ahead: Int)
        /// The instrumental is playing (or about to).
        case on
        /// This song can't be done; karaoke stays on for the next one.
        case songFailed(String)
        /// Karaoke can't run at all right now (turned itself off).
        case unavailable(String)
    }

    @Published private(set) var isEnabled = false
    @Published private(set) var phase: Phase = .off
    /// Percent of the original vocals to keep; 100 = the normal track.
    @Published private(set) var vocalLevel: Int
    /// Stops for the vocal control: the companion's levels plus 100.
    @Published private(set) var levelStops: [Int] = [0, 100]

    /// When someone is singing, per song, for the lyrics' word fill and
    /// break dots. Filled for songs whose companion timeline is ready.
    @Published private(set) var activity: [String: [VocalSegment]] = [:]

    static let originalLevel = 100
    private static let vocalLevelKey = "drome.karaoke.vocalLevel"
    /// Songs known to be ready, with the levels the companion made for them.
    private var readyLevels: [String: [Int]] = [:]
    /// Ready songs the companion also has the unchanged original of.
    private var originals: Set<String> = []
    private var activityFetches: Set<String> = []
    /// Polls for a song's original + timeline being backfilled.
    private var extrasTask: Task<Void, Never>?
    /// After turning off mid-song on the original: put the next song back
    /// on its normal source.
    private var lingerObserver: AnyCancellable?

    private unowned let session: AppSession
    private var player: PlayerEngine { session.player }
    private var followTask: Task<Void, Never>?
    private var currentObserver: AnyCancellable?
    private var abandonObserver: AnyCancellable?
    private var serverAvailable: Bool?
    /// Songs karaoke has asked the companion to separate this session: the
    /// one it was turned on for plus the next `lookahead` in the queue. A
    /// song outside this set (you jumped somewhere new) stays karaoke only
    /// if it's already done; otherwise karaoke turns itself off.
    private var requestedSongIDs: Set<String> = []
    /// How many upcoming songs to queue for separation while karaoke is on.
    static let lookahead = 5
    /// Clears the "karaoke turned off" note after a few seconds.
    private var noticeTask: Task<Void, Never>?
    private var followingSongID: String?

    init(session: AppSession) {
        self.session = session
        vocalLevel = UserDefaults.standard.object(forKey: Self.vocalLevelKey) as? Int ?? 0
    }

    /// Move the vocal control; applies to the playing song (swap at the same
    /// spot) and the prepared next one.
    func setVocalLevel(_ level: Int) {
        guard level != vocalLevel else { return }
        vocalLevel = level
        UserDefaults.standard.set(level, forKey: Self.vocalLevelKey)
        DromeDiagnostics.logPlayer("karaoke vocals \(level)%")
        guard isEnabled, let client = session.wishlist else { return }
        for id in readyLevels.keys {
            player.setSingAlongSource(sourceURL(for: id, client: client), for: id)
        }
    }

    /// The mix to play for a ready song at the current vocal level (nil =
    /// the normal track). A level this song wasn't made with falls back to
    /// the nearest one below it.
    ///
    /// "Original" plays the companion's copy of the unchanged song when it has
    /// one: switching from a mix to the normal stream mid-song lands in the
    /// wrong place when Navidrome is transcoding (it can't resume mid-song),
    /// and the copy shares the mixes' timeline exactly.
    private func sourceURL(for songID: String, client: DromeWishlistClient) -> URL? {
        guard let levels = readyLevels[songID] else { return nil }
        if vocalLevel >= Self.originalLevel {
            return originals.contains(songID)
                ? client.singAlongAudioURL(songId: songID, vocals: Self.originalLevel)
                : nil
        }
        let level = levels.filter { $0 <= vocalLevel }.max() ?? 0
        return client.singAlongAudioURL(songId: songID, vocals: level)
    }

    private func noteReady(_ songID: String, status: SingAlongStatus, client: DromeWishlistClient) {
        let made = (status.levels?.isEmpty == false ? status.levels! : [0])
            .filter { $0 < Self.originalLevel }
            .sorted()
        readyLevels[songID] = made.isEmpty ? [0] : made
        if status.original == true { originals.insert(songID) }
        let stops = readyLevels[songID]! + [Self.originalLevel]
        if stops != levelStops { levelStops = stops }
        if status.activity == true { fetchActivity(songID, client: client) }
    }

    private func fetchActivity(_ songID: String, client: DromeWishlistClient) {
        guard activity[songID] == nil, !activityFetches.contains(songID) else { return }
        activityFetches.insert(songID)
        Task { [weak self] in
            let segments = try? await client.singAlongActivity(songId: songID)
            guard let self else { return }
            self.activityFetches.remove(songID)
            guard let segments, self.isEnabled else { return }
            self.activity[songID] = segments
            // Keep a few songs' worth; they're small but sessions are long.
            if self.activity.count > 8 {
                let keep = Set([self.player.current?.song.id, self.nextSongID].compactMap { $0 })
                for id in self.activity.keys where !keep.contains(id) && self.activity.count > 8 {
                    self.activity[id] = nil
                }
            }
        }
    }

    private var nextSongID: String? {
        (player.userQueue.first ?? player.contextQueue.first)?.song.id
    }

    /// The companion makes the original + timeline for songs separated before
    /// those existed when asked about them (a few seconds). Look again a few
    /// times while the song plays so they're picked up without a replay.
    private func awaitExtras(_ songID: String, client: DromeWishlistClient) {
        extrasTask?.cancel()
        extrasTask = Task { [weak self] in
            for _ in 0..<30 {
                try? await Task.sleep(for: .seconds(4))
                guard let self, !Task.isCancelled, self.isEnabled,
                      self.player.current?.song.id == songID,
                      let reply = try? await client.singAlongStatus(songId: songID),
                      !Task.isCancelled, reply.state == "ready" else { return }
                self.noteReady(songID, status: reply, client: client)
                if reply.original == true, self.vocalLevel >= Self.originalLevel {
                    self.player.setSingAlongSource(self.sourceURL(for: songID, client: client), for: songID)
                }
                if reply.original == true, reply.activity == true { return }
            }
        }
    }

    func toggle() {
        isEnabled ? turnOff() : turnOn()
    }

    func turnOn() {
        guard !isEnabled else { return }
        if let reason = blockingReason() {
            phase = .unavailable(reason)
            return
        }
        isEnabled = true
        phase = .checking
        lingerObserver = nil
        noticeTask?.cancel()
        requestedSongIDs = Set([player.current?.song.id].compactMap { $0 })
        if serverAvailable == false { serverAvailable = nil } // maybe set up since
        DromeDiagnostics.logPlayer("karaoke mode on")
        currentObserver = player.$current
            .map { $0?.song.id }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.followCurrentSong() }
        abandonObserver = NotificationCenter.default
            .publisher(for: .dromeSingAlongAbandoned)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self, self.isEnabled,
                      let id = note.userInfo?["songID"] as? String,
                      id == self.player.current?.song.id else { return }
                self.phase = .songFailed("The karaoke track wouldn't play, so this song has its vocals.")
            }
    }

    /// Mid-song, the playing song finishes on the companion's original
    /// rather than jumping back to the normal stream: a Navidrome transcode
    /// can't resume mid-song (it restarts from the top while the player
    /// thinks it's at the old spot, so lyrics drift by the whole position).
    /// The next song plays normally.
    func turnOff() {
        guard isEnabled else { return }
        isEnabled = false
        phase = .off
        followTask?.cancel()
        followTask = nil
        extrasTask?.cancel()
        extrasTask = nil
        followingSongID = nil
        currentObserver = nil
        abandonObserver = nil
        requestedSongIDs.removeAll()

        let playing = player.current?.song.id
        var keep: String?
        if let playing, originals.contains(playing), player.accurateElapsed() > 1,
           let client = session.wishlist,
           let url = client.singAlongAudioURL(songId: playing, vocals: Self.originalLevel) {
            keep = playing
            player.setSingAlongSource(url, for: playing)
        }
        readyLevels.removeAll()
        originals.removeAll()
        activity.removeAll()
        player.clearSingAlongSources(keeping: keep)
        if let keep {
            lingerObserver = player.$current
                .map { $0?.song.id }
                .removeDuplicates()
                .filter { $0 != keep }
                .first()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self, !self.isEnabled else { return }
                    self.player.clearSingAlongSources()
                    self.lingerObserver = nil
                }
        }
        DromeDiagnostics.logPlayer("karaoke mode off\(keep != nil ? " (song finishes on the original)" : "")")
    }

    /// Why karaoke can't start, if it can't.
    private func blockingReason() -> String? {
        if session.wishlist == nil {
            return "Karaoke needs a companion server. Add one in Settings."
        }
        if session.connect?.isRemote == true {
            return "Karaoke only works when this phone is playing."
        }
        if player.sharePlayActive {
            return "Karaoke is off during SharePlay so everyone hears the same thing."
        }
        return nil
    }

    private func followCurrentSong() {
        guard isEnabled else { return }
        let song = player.current?.song
        guard song?.id != followingSongID || followTask == nil else { return }
        followTask?.cancel()
        followingSongID = song?.id
        guard let song else {
            phase = .checking
            followTask = nil
            return
        }
        if requestedSongIDs.isEmpty { requestedSongIDs.insert(song.id) } // turned on with nothing playing
        followTask = Task { [weak self] in
            await self?.follow(song)
        }
    }

    private func follow(_ song: Song) async {
        guard let client = session.wishlist else {
            stop(because: "Karaoke needs a companion server. Add one in Settings.")
            return
        }
        if serverAvailable == nil {
            phase = .checking
            do {
                serverAvailable = try await client.singAlongAvailable()
            } catch {
                if Task.isCancelled { return }
                stop(because: "Couldn't reach the companion server.")
                return
            }
        }
        guard !Task.isCancelled, isEnabled else { return }
        guard serverAvailable == true else {
            stop(because: "Karaoke isn't set up on your companion server.")
            return
        }
        if let preview = song.preview, !preview.isEmpty {
            phase = .songFailed("Previews can't do karaoke.")
            return
        }

        var failures = 0
        var status: SingAlongStatus?
        if !requestedSongIDs.contains(song.id) {
            // A song we never queued: only carry on if its karaoke version
            // already exists — don't start a separation nobody asked for.
            let reply = try? await client.singAlongStatus(songId: song.id)
            guard !Task.isCancelled, isEnabled, player.current?.song.id == song.id else { return }
            guard reply?.state == "ready" else {
                if reply?.state == "unavailable" { serverAvailable = false }
                DromeDiagnostics.logPlayer("karaoke: \(song.id) not ready (\(reply?.state ?? "no answer")) → off")
                stopBriefly(because: "Karaoke off: this song doesn't have a karaoke version yet.")
                return
            }
            status = reply
        } else {
            do {
                // Queued earlier as a prefetch (or the first song): bump it
                // to the front now that it's playing.
                status = try await client.requestSingAlong(songId: song.id, now: true)
            } catch {
                failures += 1
            }
        }
        // Line up the next few behind this one so karaoke keeps going.
        await prefetchUpcoming(client: client)
        while !Task.isCancelled, isEnabled, player.current?.song.id == song.id {
            if let reply = status {
                switch reply.state {
                case "ready":
                    noteReady(song.id, status: reply, client: client)
                    player.setSingAlongSource(sourceURL(for: song.id, client: client), for: song.id)
                    phase = .on
                    if reply.original != true || reply.activity != true {
                        awaitExtras(song.id, client: client)
                    }
                    await awaitNext(song, client: client)
                    return
                case "queued", "processing":
                    phase = .preparing(progress: reply.progress, ahead: reply.ahead ?? 0)
                case "failed":
                    DromeDiagnostics.logPlayer("karaoke \(song.id) failed: \(reply.error ?? "?")")
                    phase = .songFailed("Couldn't remove the vocals from this song.")
                    await awaitNext(song, client: client)
                    return
                case "unavailable":
                    serverAvailable = false
                    stop(because: reply.error ?? "Karaoke isn't set up on your companion server.")
                    return
                default: // "none": dropped from a full queue — ask again
                    status = try? await client.requestSingAlong(songId: song.id, now: true)
                    continue
                }
            }
            if failures >= 4 {
                phase = .songFailed("Lost the companion server.")
                return
            }
            let processing = status?.state == "processing"
            try? await Task.sleep(for: .seconds(processing ? 2 : 4))
            if Task.isCancelled { return }
            do {
                status = try await client.singAlongStatus(songId: song.id)
                failures = 0
            } catch {
                failures += 1
                status = nil
            }
        }
    }

    /// Ask the companion to separate the next `lookahead` songs (at the back
    /// of its queue, behind whatever is playing anywhere).
    private func prefetchUpcoming(client: DromeWishlistClient) async {
        let upcoming = (player.userQueue + player.contextQueue)
            .map(\.song)
            .filter { $0.preview?.isEmpty ?? true }
            .prefix(Self.lookahead)
        for next in upcoming where !requestedSongIDs.contains(next.id) {
            guard !Task.isCancelled, isEnabled else { return }
            requestedSongIDs.insert(next.id)
            _ = try? await client.requestSingAlong(songId: next.id, now: false)
        }
    }

    /// While `song` plays, keep checking whether the next one has finished
    /// separating, and hand it to the engine as soon as it has so it starts
    /// as karaoke instead of switching a moment in.
    private func awaitNext(_ song: Song, client: DromeWishlistClient) async {
        while !Task.isCancelled, isEnabled, player.current?.song.id == song.id {
            if await prepareNext(client: client) { return }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    /// True when there's nothing more to wait for: the next song is ready
    /// (and handed over), failed, or was never queued.
    private func prepareNext(client: DromeWishlistClient) async -> Bool {
        guard let next = (player.userQueue.first ?? player.contextQueue.first)?.song,
              next.preview?.isEmpty ?? true
        else { return true }
        guard let status = try? await client.singAlongStatus(songId: next.id) else { return false }
        guard !Task.isCancelled, isEnabled,
              (player.userQueue.first ?? player.contextQueue.first)?.song.id == next.id
        else { return true }
        switch status.state {
        case "ready":
            noteReady(next.id, status: status, client: client)
            player.setSingAlongSource(sourceURL(for: next.id, client: client), for: next.id)
            return true
        case "queued", "processing":
            return false
        case "none" where requestedSongIDs.contains(next.id):
            // Dropped from a full queue — ask again.
            _ = try? await client.requestSingAlong(songId: next.id, now: false)
            return false
        default:
            return true
        }
    }

    private func stop(because reason: String) {
        turnOff()
        phase = .unavailable(reason)
    }

    /// `stop`, with the note going away by itself after a few seconds.
    private func stopBriefly(because reason: String) {
        stop(because: reason)
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, !Task.isCancelled, !self.isEnabled,
                  self.phase == .unavailable(reason) else { return }
            self.phase = .off
        }
    }

    static func label(forLevel level: Int) -> String {
        switch level {
        case 0: return "No vocals"
        case originalLevel: return "Original"
        default: return "\(level)% vocals"
        }
    }

    /// One line for the lyrics header, or nil when there's nothing to say.
    var statusLine: String? {
        switch phase {
        case .off, .on:
            return nil
        case .checking:
            return "Karaoke: getting ready…"
        case let .preparing(progress, ahead):
            if let progress, progress > 0 {
                return "Removing vocals… \(Int((progress * 100).rounded()))%"
            }
            if ahead > 0 {
                return "Removing vocals… (\(ahead) ahead)"
            }
            return "Removing vocals…"
        case let .songFailed(message), let .unavailable(message):
            return message
        }
    }
}
