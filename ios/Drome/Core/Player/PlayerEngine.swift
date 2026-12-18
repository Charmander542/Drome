import Foundation
import AVFoundation
import Combine
import MediaPlayer
import QuartzCore
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import GroupActivities
#if os(iOS)
import CallKit
#endif

/// The playback engine. Owns an AVQueuePlayer used as a sliding window
/// (current + next two items preloaded) so track transitions are gapless,
/// while the full queue lives in this class:
///
/// - `userQueue` — tracks explicitly queued by the user ("Next in queue"),
///   always played before the context continues.
/// - `contextQueue` — the rest of the album/playlist the current track came
///   from ("Next from: …"), reordered when shuffle modes change.
///
/// When both run dry and Infinite Shuffle is on, the autoplay provider
/// extends the context automatically.
@MainActor
final class PlayerEngine: ObservableObject {
    // MARK: Published state

    @Published private(set) var current: QueueItem?
    /// What's actually playing (e.g. `MP3 · 192 kbps` on Funnel), not just library tags.
    @Published private(set) var activeStreamBadge: String?
    @Published private(set) var userQueue: [QueueItem] = []
    @Published private(set) var contextQueue: [QueueItem] = []
    @Published private(set) var history: [QueueItem] = []
    @Published private(set) var context: PlaybackContext?
    @Published private(set) var isPlaying = false {
        didSet {
            guard oldValue != isPlaying else { return }
            clock.setPlaying(isPlaying)
        }
    }
    /// Sticky transport intent. AVPlayer briefly reports paused / waiting while
    /// skipping tracks — UI follows this so the play/pause button does not flash.
    private var wantsToPlay = false
    /// Connect must not tear down AVQueuePlayer while this device is producing audio.
    var isLocalPlaybackEngaged: Bool { wantsToPlay || isPlaying }
    /// Playhead lives on `clock` for SwiftUI; these mirrors are for engine logic.
    private(set) var elapsed: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    let clock = PlaybackClock()
    @Published var repeatMode: RepeatMode = .off {
        didSet { resyncUpcomingWindow() }
    }
    @Published var shuffleMode: ShuffleMode = .off {
        didSet {
            guard oldValue != shuffleMode, !suppressShuffleReorder else { return }
            reorderContextForShuffleChange()
            persistSessionSoon()
        }
    }
    /// When true, assigning `shuffleMode` does not reshuffle the existing queue
    /// (used when starting a fresh Play or restoring a saved session).
    private var suppressShuffleReorder = false
    /// When true, the next `play` / `playShuffled` keeps `userQueue` instead of clearing it.
    private var preserveUserQueueOnce = false
    @Published var autoplayEnabled: Bool = UserDefaults.standard.object(forKey: "drome.autoplay") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(autoplayEnabled, forKey: "drome.autoplay")
            if autoplayEnabled { maybeExtendWithAutoplay() } else { removeAutoplayTail() }
        }
    }
    @Published private(set) var sharePlayActive = false
    @Published private(set) var sharePlayParticipantCount = 0
    @Published private(set) var isEligibleForSharePlay = false
    @Published var sharePlayNotice: String?
    /// Jam connection: idle, connecting, synced, reconnecting, ended.
    @Published private(set) var jamPhase: JamPhase = .idle
    @Published private(set) var jamParticipants: [JamParticipant] = []
    @Published private(set) var jamIsHost = false
    @Published private(set) var jamStartedHere = false
    @Published private(set) var jamAllowsGuestControl = true
    @Published private(set) var jamReactions: [JamReaction] = []
    @Published private(set) var jamUnplayableContentIDs: [String] = []
    /// Fraction of the track loaded ahead of the playhead (0…1) for the scrubber buffer.
    @Published private(set) var bufferProgress: Double = 0
    /// Waiting on the network / decoder — drives a quiet scrubber pulse.
    @Published private(set) var isBuffering: Bool = false
    /// True while the first-buffer ladder is stuck with no playable bytes —
    /// UI should show "Slow connection" instead of auto-skipping.
    @Published private(set) var isSlowConnection: Bool = false

    var autoplayProvider: AutoplayProvider?
    /// True while the active context is the Made for you / Nonstop endless station.
    var isNonstop: Bool {
        context?.kind == .mix && context?.label == NonstopEngine.label
    }
    /// Fired when a track becomes current (explicit `setCurrent` or gapless advance).
    var onTrackStarted: ((Song) -> Void)?
    /// A song the player chose (shuffle, autoplay, a mix) skipped in its first
    /// seconds — feeds the listener's taste profile.
    var onEarlySkip: ((Song) -> Void)?
    /// The queue item the listener picked themselves (tapped, or Play Next /
    /// Add to Queue). Skipping it says nothing about taste.
    private var handPickedItemID: UUID?
    /// Called before music audio starts so podcast can yield the session.
    var onWillStartPlayback: (() -> Void)?
    /// Sleep timer “end of track”: return `true` to pause instead of advancing.
    var shouldPauseAtNaturalTrackEnd: (() -> Bool)?
    /// Sleep timer is set to stop after this song (read-only peek, unlike
    /// `shouldPauseAtNaturalTrackEnd`): don't line up the next song gaplessly.
    var holdsNaturalTrackEnd: (() -> Bool)?
    /// Connect gate: run `action` immediately and return `true`, or defer and return `false`.
    var localPlaybackGate: ((@escaping () -> Void) -> Bool)?

    // MARK: Private state

    /// Captured across AVAudioSession interruptions so only the engine that
    /// was actually playing resumes after Bluetooth connect/disconnect.
    private var resumeAfterInterruption = false
    /// Output ports when the current interruption began.
    private var interruptedOutputs: [String] = []
    private var interruptionBeganAt: Date?
    private var interruptionInvolvedCall = false
    private var interruptionRouteDisconnected = false
    #if os(iOS)
    private let callObserver = CXCallObserver()
    #endif
    private var lastMeterRenderedMs: UInt64?
    private var tapIdleTicks = 0
    private var silentOutputLoggedSongID: String?
    /// True between interruption `.began` and `.ended` / route restore.
    /// Blocks stall recovery kicks during phone calls; AirPods flaps often
    /// never deliver `.ended`, so route/foreground clears this too.
    private var audioSessionInterrupted = false
    private var lastForegroundReseatAt: Date?
    private var slowConnectionRetryTask: Task<Void, Never>?
    /// Main queue player. Swapped during overlap crossfade so the outgoing
    /// track can keep playing on `fadingPlayer` (Aura dual-player handoff).
    private var player = AVQueuePlayer()
    /// Parallel bookkeeping of which AVPlayerItem belongs to which queue item.
    private var window: [(playerItem: AVPlayerItem, queueItem: QueueItem)] = []
    /// Original (unshuffled) order of the remaining context, for un-shuffling.
    private var originalContextOrder: [QueueItem] = []
    /// The full source collection, used for repeat-all wraparound.
    private var fullContextSongs: [Song] = []
    private var isRebuilding = false
    /// Nested rebuilds (AirPlay flip mid-advance) must not clear this early.
    private var rebuildDepth = 0
    /// Supersedes in-flight `rebuildWindowStreaming` Tasks. Nested depth used to
    /// leave `isRebuilding=true` forever when an older Task never finished
    /// (cold-start base-URL flip + tap-play: ready item, rate=0, depth=1).
    private var rebuildWindowGeneration = 0
    /// Abandons a rebuild whose Task never finishes. Every recovery path bails
    /// while `isRebuilding` is set, so a hung await means silence forever.
    private var rebuildWatchdogTask: Task<Void, Never>?
    /// Consecutive watchdog fires; a paused player only retries once.
    private var rebuildWatchdogFires = 0
    /// Insert dry (no EQ tap) for the rest of this track — a late step of the
    /// paused-wanting ladder, in case the tap is what AVPlayer rejects.
    private var skipEqualizerForTrack = false
    /// Album vs track ReplayGain for the playing song (see currentReplayGainVolume):
    /// the album's songs around it when it plays as part of that album, else nil.
    private var albumGainDecision: (itemID: UUID, albumRun: [Song]?)?
    /// Last `setActive` failure, so a stuck loop logs it once, not every tick.
    private var lastAudioSessionActivationError: String?
    /// Last "forceEngage refused" detail, so repeats don't flood the report.
    private var lastForceEngageRefusal: String?
    /// Tracks given up on in a row with nothing playing in between.
    private var consecutiveUnplayableSkips = 0
    /// Prevents didPlayToEndTime + currentItem KVO from both advancing the queue.
    private var isHandlingTrackEnd = false
    #if !os(tvOS)
    /// Queue row tied to the active AVPlayerItem — ignores stale end notifications.
    private var iosActivePlaybackItemID: UUID?
    #endif
    /// Natural end arrived while a rebuild was in flight — flush when safe.
    private var pendingAdvanceAfterRebuild = false
    /// Coalesced Next taps while a rebuild is in flight (one setCurrent later).
    private var pendingNextCount = 0
    /// Connect takeControl / transfer while a rebuild was in flight.
    private var pendingConnectApply: (snap: PlaybackSessionSnapshot, startPlaying: Bool, recordPlay: Bool)?
    /// Invalidates in-flight item-ready KVO / timeouts across rebuilds.
    private var itemReadyGeneration = 0
    /// Bumped on every hard stop so a stale `play()` / ready callback cannot
    /// resume an outgoing item after we've already started the next track.
    private var playbackGeneration = 0
    /// Bumped to cancel in-flight ReplayGain / crossfade volume ramps.
    private var volumeFadeGeneration = 0
    /// Outgoing AVQueuePlayer kept alive during an overlap crossfade.
    private var fadingPlayer: AVPlayer?
    private var crossfadeTask: Task<Void, Never>?
    /// Incoming gain during overlap: 0…1. Multiplies ReplayGain volume.
    private var fadeInGain: Float = 1
    /// True while `beginOverlapCrossfade` is swapping players + calling setCurrent.
    private var overlapHandoffInProgress = false
    /// First-buffer ladder attempt for the current item (0 = baseline).
    private var firstBufferLadderAttempt = 0
    /// Override bitrate for the next direct-HTTP rebuild (first-buffer ladder).
    private var forcedStreamBitRate: Int?
    /// Wall-clock when the current item was inserted (first-byte watchdog).
    private var itemInsertedAt: Date?
    /// Separate from decode stalls — no loaded ranges yet.
    private var awaitingFirstByte = false
    private var firstByteWatchTask: Task<Void, Never>?
    /// KVO / time-observer bindings for the current `player` instance only.
    private var playerInstanceCancellables = Set<AnyCancellable>()
    private var seekEpoch = 0
    private var appliedSeekEpoch = 0
    /// `CACurrentMediaTime()` when the latest seek callback applied — karaoke
    /// ignores a brief post-seek AV zero while decode catches up.
    private var lastSeekAppliedAt: CFTimeInterval = -.infinity
    /// Requested seek seconds while `isSeekInFlight` — karaoke highlights this
    /// immediately so lyric taps / scrub don't stick on the old line.
    private var pendingSeekTarget: TimeInterval?
    /// Bumped when a seek finishes so paused lyrics can clear scrub-suppress
    /// without waiting for the next playhead tick.
    @Published private(set) var seekSettledToken: Int = 0
    private var autoplayTask: Task<Void, Never>?
    /// Bumped whenever in-flight autoplay work is cancelled so stale
    /// `nextBatch` results cannot rebuild the player window.
    private var autoplayGeneration = 0
    /// Session bans for the current Nonstop run (Aura Nonstop skip/dislike).
    private var nonstopSession = NonstopEngine.Session()
    private var cancellables = Set<AnyCancellable>()
    private var timeObserver: Any?
    /// Delayed lookahead insert so the current stream wins bandwidth first.
    private var prefetchTask: Task<Void, Never>?
    /// Wait for `readyToPlay` / a short buffer before `play()` so skips don't
    /// underrun the HDMI HAL (grain + FigFilePlayer -12864).
    private var itemReadyCancellable: AnyCancellable?
    private var itemReadyTimeout: Task<Void, Never>?
    #if os(tvOS)
    private let tvCache: TVPlaybackCache
    private let tvAudio = TVNowPlayingAudio()
    private var tvUsingAudioPlayer = false
    private var tvRebuildGeneration = 0
    private var tvLoadTask: Task<Void, Never>?
    /// Queue row that owns the active tvAudio session — ignores stale finish callbacks.
    private var tvActivePlaybackItemID: UUID?
    #endif
    private var lastPublishedElapsed: TimeInterval = -1
    /// Async precise-duration probe for local files (never on the play hot path).
    private var durationRefineTask: Task<Void, Never>?
    private var durationObservation: AnyCancellable?
    /// Tracks AirPlay so we only rebuild when the route actually flips.
    private var lastAirPlayActive = false
    private var pendingAirPlayRebuild = false
    /// Bluetooth / car audio — FLAC over A2DP often goes silent after the
    /// initial buffer (~45–60s); we switch to MP3 like AirPlay.
    private var lastBluetoothRoute = false
    private var pendingBluetoothRebuild = false
    #if !os(tvOS)
    /// Coalesce AirPlay / A2DP routeConfigurationChange storms before rebuilding.
    private var routeSampleTask: Task<Void, Never>?
    #endif
    /// Cellular / remote resilient stream format.
    private var lastCellularCompressed = false
    private var pendingNetworkRebuild = false
    /// Karaoke ("sing-along"): instrumental URLs from the companion, by song
    /// ID. Set by SingAlongController; playbackURL prefers them over every
    /// other source. Not to be confused with the karaoke *lyrics* highlight.
    private var singAlongSources: [String: URL] = [:]
    /// Songs whose instrumental failed to play this session — normal audio.
    private var singAlongAbandoned: Set<String> = []
    /// Karaoke turned on/off for the playing song — always rebuild, even if
    /// the route-format check thinks nothing changed.
    private var pendingSingAlongRebuild = false
    private var singAlongSwapTask: Task<Void, Never>?
    /// Format rebuild (BT↔phone / AirPlay) must seek before play — skip the
    /// normal rebuildWindow auto-kick that would restart the song at 0:00.
    private var deferRebuildPlayback = false
    /// Allow recovery seeks as soon as the new item is ready during a format
    /// swap (Content-Length streams) instead of waiting on seekable growth.
    private var eagerFormatRebuildSeek = false
    #if !os(tvOS)
    /// Downloads every streamed song to disk; AVPlayer reads from there and
    /// never touches the network itself (see TrackStreamLoader).
    private let trackLoader: TrackStreamLoader
    /// The saved copy the current queue item reads, so a mid-song rebuild
    /// keeps the same file instead of switching formats partway.
    private var currentLoaderBinding: (itemID: UUID, variant: String)?
    /// Songs whose original wouldn't decode: always fetch an MP3 copy.
    private var loaderForceTranscode: Set<String> = []
    private var loaderTargetsTask: Task<Void, Never>?
    /// Fallback when a queued successor never took over at a track end.
    private var gaplessEndWatchTask: Task<Void, Never>?
    private var eqLateAttachTask: Task<Void, Never>?
    /// Debounced attempt to line up the next song for a gapless hand-off.
    private var successorTask: Task<Void, Never>?
    private var lastLoaderStallLogAt: Date = .distantPast
    /// Coalesce stall recoveries so we don't rebuild in a loop.
    private var stallRecoveryTask: Task<Void, Never>?
    /// Escalation to rebuild — kept separate so soft seeks can't cancel it.
    private var stallRebuildTask: Task<Void, Never>?
    private var lastStallRecoveryAt: Date = .distantPast
    private var stallStartedAt: Date?
    /// Soft seeks attempted for the current stall episode.
    private var stallSoftSeekCount = 0
    /// Force-play attempts for paused-wanting before allowing a rebuild.
    private var pausedWantingForcePlayCount = 0
    /// `stallRebuildTask` currently holds a gentle paused-wanting retry (not
    /// the rebuild escalation), so the escalation may replace it.
    private var pausedWantingRetryPending = false
    /// Rebuilds attempted for the current track — circuit-breaks infinite thrash.
    private var stallRebuildCountForTrack = 0
    /// Counts consecutive "playing but playhead stuck + empty buffer" ticks.
    private var silentBufferTicks = 0
    /// Last time the playhead meaningfully advanced (health / silence detector).
    private var lastPlayheadAdvanceAt: Date = .distantPast
    private var lastObservedPlayhead: TimeInterval = -1
    /// Ignore stall/silence recovery until this date (after seek/rebuild).
    private var recoveryQuietUntil: Date = .distantPast
    /// Throttle setCategory — reconfiguring every recover glitches A2DP.
    private var lastAudioSessionConfigAt: Date = .distantPast
    /// Wall-clock health probe — AVPlayer's timebase stops ticking when frozen,
    /// so the periodic time observer alone can't detect true BT silence.
    private var healthProbeCancellable: AnyCancellable?
    #endif
    /// After a stall rebuild, keep using MP3/cache until the next track.
    /// Lives outside the iOS-only stall block: tvOS reads it (always false)
    /// from lossless-upgrade checks that are compiled for every platform.
    private var stallForcedResilient = false
    /// Waits for seekable ranges before honoring a mid-track recovery seek.
    /// Outside the iOS-only stall block for the same reason: the shared
    /// recovery-seek helpers below (commitRecoverySeek / recoveryElapsed /
    /// isAwaitingRecoverySeek) compile on tvOS too. Always nil there.
    private var deferredRecoverySeekTask: Task<Void, Never>?
    /// Sticky resume target while a mid-track stall/format rebuild seeks.
    /// Keeps health / time-observer from treating the post-rebuild AV 0:00 as
    /// the real playhead (live report: Not Just On Christmas 119s → 0s).
    /// Also read by the shared recovery helpers, so it lives here, not in
    /// the iOS-only block. Always nil on tvOS.
    private var pendingRecoveryResumeAt: TimeInterval?
    private let groupStateObserver = GroupStateObserver()
    private var sharePlaySession: GroupSession<DromeListenTogether>?
    private var sharePlayMessenger: GroupSessionMessenger?
    private var sharePlaySessionTasks: [Task<Void, Never>] = []
    /// True while this phone is adopting someone else's state (don't echo).
    private var applyingSharePlay = false
    /// This phone started the jam, so its queue seeds everyone once the session arrives.
    private var jamWantsSeed = false
    private var jam = JamSessionState()
    private var jamDisplayName = "Listener"
    private var lastFlashedJamNotice: String?
    private var pendingJamSnapshot: JamPlaybackSnapshot?
    private var pendingJamSnapshotSeek = false
    private var sharePlaySendTask: Task<Void, Never>?
    private var sharePlaySeekTask: Task<Void, Never>?
    private var jamHeartbeatTask: Task<Void, Never>?
    private var jamElectionTask: Task<Void, Never>?
    private var jamReactionPruneTask: Task<Void, Never>?
    private var jamRejoinTimeoutTask: Task<Void, Never>?
    /// Open Now Playing once per join, not on every shared track change.
    private var jamOpenedNowPlaying = false
    /// Output is paused until the shared start instant. `wantsToPlay` stays true.
    private var jamGateHolding = false
    private var jamGateTask: Task<Void, Never>?
    private var jamGatePollTask: Task<Void, Never>?
    private var jamStartTask: Task<Void, Never>?
    /// Gate revision we already catch-up-seeked, so a buffer tick can't seek again.
    private var jamCatchUpRevision: UInt64?

    private var sharePlayDidSync: Bool { jam.phase == .synced }
    /// True while AVPlayer is mid tear-down / buffer-wait — Connect/SharePlay must wait.
    private var isPlayerTransitioning: Bool {
        isRebuilding || isHandlingTrackEnd || rebuildDepth > 0 || itemReadyCancellable != nil
    }

    private let client: SubsonicClient
    private let ratings: RatingsStore
    private let rotation: RotationManager
    private let downloads: DownloadManager
    private let nowPlaying = NowPlayingCenter()
    private var sessionStore: PlaybackSessionStore?
    private var persistTask: Task<Void, Never>?
    /// Snapshots of queues displaced by an accidental `play` / `playShuffled`.
    /// Art-swipe previous restores these when in-queue history is empty.
    private var sessionUndoStack: [PlaybackSessionSnapshot] = []
    private let maxSessionUndo = 8
    /// When another Connect device is playing, drive UI playhead from its session.
    private var remotePlayheadAnchor: (elapsed: TimeInterval, at: Date, playing: Bool)?

    // MARK: Init

    init(client: SubsonicClient, ratings: RatingsStore, rotation: RotationManager,
         downloads: DownloadManager) {
        self.client = client
        self.ratings = ratings
        self.rotation = rotation
        self.downloads = downloads
        #if os(tvOS)
        self.tvCache = TVPlaybackCache(client: client)
        #else
        self.trackLoader = TrackStreamLoader(client: client)
        #endif

        // Prefer stalling briefly over underrunning / glitching on hiccups.
        player.automaticallyWaitsToMinimizeStalling = true
        #if os(tvOS)
        tvAudio.onFinished = { [weak self] in
            Task { @MainActor in
                await Task.yield()
                self?.handleTVTrackEnded()
            }
        }
        #endif
        configurePlayerInstance(player)

        configureAudioSession()
        configureRemoteCommands()
        observePlayer()
        observeAppLifecycle()
        observeNetworkStreamChanges()
        #if !os(tvOS)
        startPlaybackHealthProbe()
        trackLoader.onCompleted = { [weak self] key in
            Task { @MainActor [weak self] in self?.loaderDidComplete(key: key) }
        }
        #endif
        lastAirPlayActive = isAirPlayRouteActive
        lastBluetoothRoute = isBluetoothRouteActive
        lastCellularCompressed = shouldUseResilientStream

        #if os(iOS)
        groupStateObserver.$isEligibleForGroupSession
            .receive(on: RunLoop.main)
            .sink { [weak self] eligible in
                self?.isEligibleForSharePlay = eligible
            }
            .store(in: &cancellables)
        #endif
        jamArmRejoinIfBookmarked()
    }

    /// Apply Drome defaults to a (possibly freshly swapped) AVQueuePlayer.
    private func configurePlayerInstance(_ queuePlayer: AVQueuePlayer) {
        #if os(tvOS)
        queuePlayer.allowsExternalPlayback = false
        #endif
        // Always pause at end and advance ourselves. AVQueuePlayer `.advance` into
        // an empty lookahead (typical for remote streams) races rebuildWindow and
        // was crashing on next / natural end.
        queuePlayer.actionAtItemEnd = .pause
    }

    /// Wire per-account persistence for Recently Played + cold-start resume.
    func attachSessionStore(_ store: PlaybackSessionStore) {
        sessionStore = store
        DromeDiagnostics.logPlayer("session store attached")
    }

    /// One-line player state for the diagnostics log.
    func diagnosticStateLine() -> String {
        let song = current?.song
        let item = player.currentItem
        let tcs: String = {
            switch player.timeControlStatus {
            case .playing: return "playing"
            case .paused: return "paused"
            case .waitingToPlayAtSpecifiedRate: return "waiting"
            @unknown default: return "unknown"
            }
        }()
        var parts = [
            "track=\(song?.id ?? "nil")",
            "«\(song?.title ?? "—")»",
            "\(String(format: "%.1f", elapsed))/\(Int(duration))s",
            "want=\(wantsToPlay)",
            "ui=\(isPlaying)",
            "tcs=\(tcs)",
            "rate=\(String(format: "%.2f", player.rate))",
            "rebuild:\(isRebuilding)/d:\(rebuildDepth)",
            "pendingNext:\(pendingNextCount)",
            "pendingAdvance:\(pendingAdvanceAfterRebuild)",
            "handlingEnd:\(isHandlingTrackEnd)",
            "window:\(window.count)",
            "resilient:\(shouldUseResilientStream)",
            "airPlay:\(isAirPlayRouteActive)",
            "bt:\(isBluetoothRouteActive)",
            "sharePlay:\(sharePlayActive)/\(sharePlayParticipantCount)",
        ]
        if let item {
            let status: String = {
                switch item.status {
                case .unknown: return "unknown"
                case .readyToPlay: return "ready"
                case .failed: return "failed"
                @unknown default: return "?"
                }
            }()
            parts.append("item=\(status)")
            parts.append("bufEmpty=\(item.isPlaybackBufferEmpty)")
            parts.append("keepUp=\(item.isPlaybackLikelyToKeepUp)")
        } else {
            parts.append("item=nil")
        }
        #if !os(tvOS)
        parts.append("path:\(ConnectivityMonitor.lastInterfaceSummary)")
        if let key = loaderKey(of: item), let load = trackLoader.status(key: key) {
            let mb = { (bytes: Int64) in String(format: "%.1f", Double(bytes) / 1_048_576) }
            let starved = load.starvedSince.map { String(format: " starved%.0fs", Date().timeIntervalSince($0)) } ?? ""
            parts.append(
                "load:\(TrackStreamLoader.variant(fromKey: key) ?? "?") \(mb(load.downloadedBytes))/\(load.totalBytes.map(mb) ?? "?")MB"
                    + "\(load.isComplete ? " saved" : "")\(load.attempt > 0 ? " try\(load.attempt)" : "")\(starved)")
        }
        parts.append("stallRebuilds:\(stallRebuildCountForTrack)")
        parts.append("softSeek:\(stallSoftSeekCount)")
        parts.append("forcedMP3:\(stallForcedResilient)")
        parts.append("quiet:\(isInRecoveryQuietPeriod)")
        #endif
        return parts.joined(separator: " ")
    }

    /// Multi-line dump for the copy-paste support report.
    func diagnosticReportLines(note: String) -> [String] {
        let song = current?.song
        let item = player.currentItem
        let assetURL = (item?.asset as? AVURLAsset)?.url
        let urlKind: String = {
            guard let assetURL else { return "none" }
            if assetURL.isFileURL { return "localFile" }
            #if !os(tvOS)
            if TrackStreamLoader.isLoaderURL(assetURL) { return "loader" }
            #endif
            return "http"
        }()
        var lines: [String] = [
            "report(\(note))",
            "  track id=\(song?.id ?? "nil") title=«\(song?.title ?? "—")» artist=«\(song?.displayArtist ?? "—")»",
            "  format suffix=\(song?.suffix ?? "?") contentType=\(song?.contentType ?? "?") duration=\(song?.duration.map(String.init) ?? "?")s bitRate=\(song?.bitRate.map(String.init) ?? "?")",
            "  playhead elapsed=\(String(format: "%.2f", elapsed)) accurate=\(String(format: "%.2f", accurateElapsed())) duration=\(String(format: "%.2f", duration))",
            "  intent wantsToPlay=\(wantsToPlay) isPlaying=\(isPlaying) rate=\(String(format: "%.2f", player.rate)) tcs=\(player.timeControlStatus.rawValue)",
            "  volume player=\(String(format: "%.3f", player.volume)) fadeIn=\(String(format: "%.3f", fadeInGain)) replayGain=\(String(format: "%.3f", currentReplayGainVolume())) albumGain=\(albumGainDecision?.albumRun != nil)",
            "  queues user=\(userQueue.count) context=\(contextQueue.count) history=\(history.count) window=\(window.count) contextLabel=\(context?.label ?? "nil")",
            "  transport rebuild=\(isRebuilding) depth=\(rebuildDepth) handlingEnd=\(isHandlingTrackEnd) pendingNext=\(pendingNextCount) pendingAdvance=\(pendingAdvanceAfterRebuild)",
            "  seek epoch=\(seekEpoch)/applied=\(appliedSeekEpoch)",
            "  routes airPlay=\(isAirPlayRouteActive) bluetooth=\(isBluetoothRouteActive) compressed=\(prefersCompressedStream)",
            "  sharePlay active=\(sharePlayActive) participants=\(sharePlayParticipantCount) synced=\(sharePlayDidSync)",
            "  source kind=\(urlKind) url=\(DromeDiagnostics.redactedURL(assetURL))",
        ]
        if let item {
            let err = item.error.map { "\($0.localizedDescription)" } ?? "nil"
            lines.append("  item status=\(item.status.rawValue) bufEmpty=\(item.isPlaybackBufferEmpty) keepUp=\(item.isPlaybackLikelyToKeepUp) error=\(err)")
            let loaded = item.loadedTimeRanges
                .map(\.timeRangeValue)
                .map { r -> String in
                    let s = CMTimeGetSeconds(r.start)
                    let d = CMTimeGetSeconds(r.duration)
                    return String(format: "%.1f+%.1f", s, d)
                }
                .joined(separator: ",")
            lines.append("  loadedRanges=[\(loaded)]")
        } else {
            lines.append("  item=nil")
        }
        #if !os(tvOS)
        lines.append(
            "  stall rebuilds=\(stallRebuildCountForTrack) softSeek=\(stallSoftSeekCount) forcedResilient=\(stallForcedResilient) quiet=\(isInRecoveryQuietPeriod) silentTicks=\(silentBufferTicks)")
        lines.append(
            "  stallStarted=\(stallStartedAt.map { String(format: "%.1fsAgo", Date().timeIntervalSince($0)) } ?? "nil") lastRecover=\(String(format: "%.1fsAgo", Date().timeIntervalSince(lastStallRecoveryAt)))")
        let meter = EqualizerProcessor.shared.meter
        lines.append(
            "  output tap=\(player.currentItem?.audioMix != nil) silentRun=\(meter.silentRunMs)ms rendered=\(meter.renderedMs / 1000)s srcErrors=\(meter.sourceErrors) eqSilentRun=\(EqualizerProcessor.shared.eqMeter.silentRunMs)ms eqResets=\(EqualizerProcessor.shared.eqMeter.resets)")
        var loadKeys: [String] = []
        if let key = loaderKey(of: item) { loadKeys.append(key) }
        for entry in window.dropFirst() {
            if let key = loaderKey(of: entry.playerItem) { loadKeys.append("\(key)") }
        }
        for upcoming in peekUpcoming(limit: 2) {
            if let source = loaderSource(for: upcoming.song), !loadKeys.contains(source.key) {
                loadKeys.append(source.key)
            }
        }
        lines.append(contentsOf: trackLoader.diagnosticLines(keys: loadKeys))
        lines.append("  gapless window=\(window.count) actionAtEnd=\(player.actionAtItemEnd == .advance ? "advance" : "pause")")
        #endif
        let session = AVAudioSession.sharedInstance()
        let outs = session.currentRoute.outputs
            .map { "\($0.portType.rawValue):\($0.portName)" }
            .joined(separator: ",")
        lines.append("  audioSession category=\(session.category.rawValue) mode=\(session.mode.rawValue) outputs=[\(outs)]")
        lines.append("  audioFocus=\(AudioFocus.shared.owner == .music ? "music" : AudioFocus.shared.owner == .podcast ? "podcast" : "none")")
        return lines
    }

    /// Rebuild the last listening session after launch (paused) so the mini
    /// player can offer Continue without auto-playing.
    @discardableResult
    func restorePersistedSessionIfNeeded() -> Bool {
        guard current == nil else { return false }
        guard var snap = sessionStore?.latest() else { return false }
        DromeDiagnostics.logPlayer("restore session track=\(snap.currentSong.id) elapsed=\(Int(snap.elapsed))")
        // After song-end crashes we often saved the *next* track with the
        // previous playhead (~⅓). Cold launch always starts that track at 0.
        snap.elapsed = 0
        restore(snap, seeking: false, startPlaying: false, recordPlay: false)
        return true
    }

    /// Debounce AirPlay / A2DP route flaps, then rebuild only when the stable
    /// route needs a different stream format (FLAC ↔ AirPlay/A2DP MP3).
    private func scheduleRouteFormatSample(reassertPlay: Bool = false) {
        #if os(tvOS)
        // tvOS has no AirPlay/A2DP format swap — only soft-reseat when asked.
        if reassertPlay, wantsToPlay {
            activateAudioSession()
            playCurrentWhenReady()
        }
        #else
        routeSampleTask?.cancel()
        routeSampleTask = Task { @MainActor [weak self] in
            // AirPlay fires several routeConfigurationChange events in a few
            // hundred ms while negotiating. Wait for a stable sample.
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard let self, !Task.isCancelled else { return }
            self.commitRouteFormatIfNeeded(reassertPlay: reassertPlay)
        }
        #endif
    }

    private func commitRouteFormatIfNeeded(reassertPlay: Bool) {
        #if os(tvOS)
        return
        #else
        let airPlay = isAirPlayRouteActive
        let bluetooth = isBluetoothRouteActive
        let airFlip = airPlay != lastAirPlayActive
        let btFlip = bluetooth != lastBluetoothRoute
        guard airFlip || btFlip || reassertPlay else { return }

        if airFlip {
            DromeDiagnostics.logPlayer(
                "airPlay route stable → \(airPlay) outputs=\(Self.routeSummary)")
            lastAirPlayActive = airPlay
        }
        if btFlip {
            DromeDiagnostics.logIncident(
                "bluetooth route stable → \(bluetooth) outputs=\(Self.routeSummary)",
                player: self)
            lastBluetoothRoute = bluetooth
            configureAudioSession()
        }

        if airFlip || btFlip {
            // Bluetooth never changes the format any more (the phone decodes
            // the saved file either way), so only AirPlay can land here.
            if currentStreamNeedsFormatRebuild() {
                if shouldDeferRouteFormatChange() {
                    // AirPlay ended mid-song: the server MP3 plays fine on the
                    // phone too — move to the saved-file path at the next song
                    // instead of tearing the playhead down now.
                    DromeDiagnostics.logPlayer("route format change deferred → next track")
                } else {
                    let pending: ReferenceWritableKeyPath<PlayerEngine, Bool> =
                        airFlip ? \.pendingAirPlayRebuild : \.pendingBluetoothRebuild
                    scheduleStreamFormatRebuild(pending: pending)
                    return
                }
            } else {
                DromeDiagnostics.logPlayer(
                    "route flipped but stream format already matches — skip rebuild")
            }
        }

        // Soft re-seat after a handoff that didn't need a new URL.
        // AirPods reconnect often arrives as a route flip without
        // interruption.ended — clear that gate first, otherwise just kick play.
        if btFlip || airFlip || reassertPlay {
            if audioSessionInterrupted || resumeAfterInterruption {
                clearInterruptedAndResumeIfNeeded(
                    reason: btFlip ? "bt-route" : (airFlip ? "airplay-route" : "route-reassert"))
            } else if wantsToPlay, !isRebuilding {
                activateAudioSession()
                playCurrentWhenReady()
            }
        }
        #endif
    }

    #if !os(tvOS)
    /// The live item streams straight from the server and the route no
    /// longer needs that (AirPlay ended): keep it until the next song unless
    /// it's already in trouble.
    private func shouldDeferRouteFormatChange() -> Bool {
        guard !isAirPlayRouteActive,
              let item = player.currentItem,
              let url = (item.asset as? AVURLAsset)?.url,
              !url.isFileURL, !TrackStreamLoader.isLoaderURL(url) else { return false }
        return item.status != .failed && !stallForcedResilient
    }
    #endif

    /// True when the live item's source class differs from what
    /// `playbackSource` would pick for the current route.
    private func currentStreamNeedsFormatRebuild() -> Bool {
        guard let song = current?.song else { return false }
        let desired = desiredStreamFormatSignature(for: song)
        guard let current = currentStreamFormatSignature() else { return true }
        return current != desired
    }

    private func desiredStreamFormatSignature(for song: Song) -> String {
        if song.isPreview { return "preview" }
        if singAlongURL(for: song) != nil { return "singalong" }
        #if os(tvOS)
        return "tv"
        #else
        // AirPlay receivers fetch a plain server MP3 themselves.
        if isAirPlayRouteActive { return "server-mp3-320" }
        if downloads.localURL(songId: song.id) != nil { return "local" }
        if trackLoader.isUsable { return "loader" }
        return prefersCompressedStream ? "server-mp3-\(resilientMaxBitRate)" : "server-raw"
        #endif
    }

    private func currentStreamFormatSignature() -> String? {
        guard let song = current?.song,
              let url = (player.currentItem?.asset as? AVURLAsset)?.url else {
            return nil
        }
        if song.isPreview { return "preview" }
        if Self.isSingAlongURL(url) { return "singalong" }
        #if !os(tvOS)
        if TrackStreamLoader.isLoaderURL(url) { return "loader" }
        #endif
        if url.isFileURL {
            return downloads.localURL(songId: song.id) == url ? "local" : "file"
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let format = items.first(where: { $0.name == "format" })?.value ?? "raw"
        if format == "mp3" {
            let br = items.first(where: { $0.name == "maxBitRate" })?.value ?? "?"
            return "server-mp3-\(br)"
        }
        if format == "raw" { return "server-raw" }
        return "server-\(format)"
    }


    /// Whether the live AVPlayer item is a compressed stream (nil if unknown).
    private func currentStreamIsCompressed() -> Bool? {
        guard let url = (player.currentItem?.asset as? AVURLAsset)?.url else { return nil }
        #if !os(tvOS)
        if let key = TrackStreamLoader.key(fromAssetURL: url) {
            return TrackStreamLoader.variant(fromKey: key) != TrackStreamLoader.rawVariant
        }
        #endif
        if url.isFileURL {
            // Local downloads are the original format.
            return false
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let format = (items.first(where: { $0.name == "format" })?.value ?? "raw").lowercased()
        if format == "flac" || format == "raw" { return false }
        if format == "mp3" || format == "aac" || format == "m4a" { return true }
        let s = url.absoluteString.lowercased()
        if s.hasSuffix(".flac") { return false }
        if s.hasSuffix(".mp3") || s.hasSuffix(".m4a") || s.hasSuffix(".aac") { return true }
        return nil
    }

    private func logRebuildReason(_ reason: String) {
        DromeDiagnostics.logPlayer("rebuild reason=\(reason) \(diagnosticStateLine())")
    }

    private func handlePossibleCellularStreamChange(regained: Bool = false) {
        let compressed = prefersCompressedStream
        if compressed != lastCellularCompressed {
            lastCellularCompressed = compressed
            // The playing song keeps the copy it's already saving (or the
            // stream it's on); the new network's format starts with the next
            // song, so nothing tears down mid-song.
            DromeDiagnostics.logPlayer("compressed stream → \(compressed) (from next track)")
        }
        #if !os(tvOS)
        if ConnectivityMonitor.lastIsOnline {
            // Downloads waiting out a backoff reconnect right away.
            trackLoader.retryNow(reason: regained ? "network regained" : "network changed")
        }
        if regained, wantsToPlay {
            DromeDiagnostics.logPlayer("network regained → stall check \(diagnosticStateLine())")
            // Pierce quiet period — we may have been mid-rebuild when the path died.
            scheduleStallRecovery(reason: "network-regained", force: true)
        }
        updateLoaderTargets()
        #endif
    }

    /// User toggled Compress / resilient prefs.
    private func rebuildForStreamPreferenceChange() {
        lastCellularCompressed = prefersCompressedStream
        #if !os(tvOS)
        if isLoaderItem(player.currentItem) || itemPlaysFromDisk(player.currentItem) {
            // Swapping mid-song would restart the download at 0:00 and stall;
            // the new quality starts with the next song instead.
            DromeDiagnostics.logPlayer("stream preference changed → applies from next track")
            updateLoaderTargets()
            return
        }
        #endif
        DromeDiagnostics.logPlayer("stream preference changed → rebuild")
        scheduleStreamFormatRebuild(pending: \.pendingNetworkRebuild)
    }

    /// Home ↔ away flip after reachability re-probe. Local downloads keep
    /// playing; downloads move to the new address; direct HTTP items rebuild.
    private func handleServerBaseURLChanged() {
        guard let current else { return }
        if downloads.localURL(songId: current.song.id) != nil {
            DromeDiagnostics.logPlayer(
                "server base URL changed — keeping local download \(diagnosticStateLine())")
            return
        }
        #if !os(tvOS)
        // Fresh URLs for the playing / upcoming downloads; running ones
        // reconnect to the new address at the byte they reached.
        pushLoaderTargets()
        trackLoader.retryNow(reason: "server address changed")
        if isLoaderItem(player.currentItem) {
            DromeDiagnostics.logPlayer(
                "server base URL changed — download continues on the new address \(diagnosticStateLine())")
            return
        }
        #endif
        let playingFile = (player.currentItem?.asset as? AVURLAsset)?.url.isFileURL == true
        if playingFile {
            DromeDiagnostics.logPlayer(
                "server base URL changed — keeping file item \(diagnosticStateLine())")
            return
        }
        DromeDiagnostics.logPlayer("server base URL changed → rebuild \(diagnosticStateLine())")
        if wantsToPlay {
            #if !os(tvOS)
            scheduleStallRecovery(reason: "server-base-changed", force: true)
            #else
            scheduleStreamFormatRebuild(pending: \.pendingNetworkRebuild)
            #endif
        } else {
            scheduleStreamFormatRebuild(pending: \.pendingNetworkRebuild)
        }
    }

    private func scheduleStreamFormatRebuild(
        pending: ReferenceWritableKeyPath<PlayerEngine, Bool>
    ) {
        guard current != nil else { return }
        // Never rebuild mid song-end / buffer-wait — schedule for after.
        if isPlayerTransitioning {
            self[keyPath: pending] = true
            return
        }
        // Hold off while a prior rebuild's quiet period is still cooling —
        // route sampling already debounce flaps before we get here.
        #if !os(tvOS)
        if isInRecoveryQuietPeriod {
            self[keyPath: pending] = true
            return
        }
        #endif
        performStreamFormatRebuild()
    }

    private func performStreamFormatRebuild() {
        pendingAirPlayRebuild = false
        pendingNetworkRebuild = false
        pendingBluetoothRebuild = false
        pendingSingAlongRebuild = false
        guard current != nil else { return }
        // Align last* with the live route so a flap mid-rebuild doesn't
        // immediately queue the opposite format.
        lastAirPlayActive = isAirPlayRouteActive
        #if !os(tvOS)
        lastBluetoothRoute = isBluetoothRouteActive
        #endif
        DromeDiagnostics.logPlayer("stream format rebuild \(diagnosticStateLine())")
        configureAudioSession(force: true)
        let resume = wantsToPlay
        #if !os(tvOS)
        // Capture before silence+clear zeros the transport clock.
        let position = recoveryElapsed()
        if position > 0.5 {
            setPlayhead(elapsed: position)
            pendingRecoveryResumeAt = position
        } else {
            pendingRecoveryResumeAt = nil
        }
        // Shorter quiet than stall recovery — format swaps should feel snappy.
        beginRecoveryQuietPeriod(2.0)
        // rebuildWindowStreaming finishes asynchronously (EQ attach). Keep
        // deferRebuildPlayback true across that Task so its completion cannot
        // kick at 0:00 before the resume seek — clearing it synchronously was
        // the Bluetooth↔phone reset bug.
        deferRebuildPlayback = true
        eagerFormatRebuildSeek = true
        deferredRecoverySeekTask?.cancel()
        rebuildWindow(startPlaying: false)
        if resume { setPlaybackIntent(true) }
        if position > 0.5 {
            resumeAfterRebuild(at: position, play: resume, label: "format rebuild")
        } else {
            deferRebuildPlayback = false
            eagerFormatRebuildSeek = false
            if resume { kickPlaybackIfNeeded() }
        }
        #else
        let position = max(0, elapsed)
        rebuildWindow(startPlaying: resume)
        if position > 0.5 {
            seek(to: position)
        }
        #endif
    }

    #if !os(tvOS)
    /// The window was just rebuilt (or is rebuilding): once the new item is
    /// in, seek it to `position` and play if asked. Callers set
    /// `deferRebuildPlayback` first so the rebuild doesn't start at 0:00.
    private func resumeAfterRebuild(at position: TimeInterval, play resume: Bool, label: String) {
        setPlayhead(elapsed: position)
        pendingRecoveryResumeAt = position
        deferRebuildPlayback = true
        eagerFormatRebuildSeek = true
        deferredRecoverySeekTask?.cancel()
        let resumeSongID = current?.song.id
        deferredRecoverySeekTask = Task { @MainActor [weak self] in
            for _ in 0..<60 {
                guard let self else { return }
                if !self.isRebuilding, self.rebuildDepth == 0 { break }
                try? await Task.sleep(for: .milliseconds(50))
                if Task.isCancelled { return }
            }
            guard let self, !Task.isCancelled else { return }
            guard self.current?.song.id == resumeSongID else {
                // Queue moved on during the rebuild — don't seek the new track.
                self.deferRebuildPlayback = false
                self.eagerFormatRebuildSeek = false
                self.pendingRecoveryResumeAt = nil
                return
            }
            // Seek owns playback from here — safe to clear the defer flag.
            self.deferRebuildPlayback = false
            DromeDiagnostics.logPlayer(
                String(
                    format: "%@ resume seek → %.2fs play=%@",
                    label, position, resume ? "yes" : "no"))
            // Live intent: the user may have paused during the wait.
            self.seekWhenSeekable(to: position, thenPlay: resume && self.wantsToPlay)
        }
    }
    #endif

    private func finishRebuildSideEffects() -> Bool {
        if pendingNextCount > 0 {
            let skips = pendingNextCount
            DromeDiagnostics.logPlayer("rebuild done → coalesced advanceBy(\(skips))")
            pendingNextCount = 0
            pendingAdvanceAfterRebuild = false
            pendingConnectApply = nil
            DispatchQueue.main.async { [weak self] in
                self?.advanceBy(skips, playImmediately: true)
            }
            return true
        }
        if pendingAdvanceAfterRebuild {
            DromeDiagnostics.logPlayer("rebuild done → advanceAfterCurrentEnds")
            pendingAdvanceAfterRebuild = false
            pendingConnectApply = nil
            DispatchQueue.main.async { [weak self] in
                self?.advanceAfterCurrentEnds(playImmediately: self?.wantsToPlay == true)
            }
            return true
        }
        if let pending = pendingConnectApply {
            pendingConnectApply = nil
            DispatchQueue.main.async { [weak self] in
                self?.restore(pending.snap, seeking: true,
                              startPlaying: pending.startPlaying,
                              recordPlay: pending.recordPlay)
            }
            return true
        }
        if pendingAirPlayRebuild || pendingNetworkRebuild || pendingBluetoothRebuild
            || pendingSingAlongRebuild
        {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let networkPending = self.pendingNetworkRebuild || self.pendingSingAlongRebuild
                self.pendingAirPlayRebuild = false
                self.pendingBluetoothRebuild = false
                self.pendingNetworkRebuild = false
                self.pendingSingAlongRebuild = false
                // Re-read the live route after quiet — drop no-op flip-flops.
                self.lastAirPlayActive = self.isAirPlayRouteActive
                #if !os(tvOS)
                self.lastBluetoothRoute = self.isBluetoothRouteActive
                #endif
                if networkPending || self.currentStreamNeedsFormatRebuild() {
                    self.performStreamFormatRebuild()
                } else {
                    DromeDiagnostics.logPlayer(
                        "coalesced route rebuild skipped — format matches")
                    if self.wantsToPlay {
                        self.playCurrentWhenReady()
                    }
                }
            }
            return true
        }
        return false
    }

    /// True when the user expects audio to run after a rebuild/advance.
    private func shouldEngagePlayback(startPlaying: Bool) -> Bool {
        startPlaying || wantsToPlay
    }

    #if os(tvOS)
    /// Single front door for natural track end on Apple TV.
    private func handleTVTrackEnded() {
        guard let current else { return }
        guard tvActivePlaybackItemID == current.id else { return }
        tvActivePlaybackItemID = nil

        if isRebuilding || rebuildDepth > 0 || isHandlingTrackEnd {
            pendingAdvanceAfterRebuild = true
            DromeDiagnostics.logPlayer("tv track ended during rebuild → deferred")
            return
        }
        DromeDiagnostics.logPlayer("tv track ended → advance")
        advanceAfterCurrentEnds(playImmediately: wantsToPlay)
    }
    #endif

    /// AVPlayer / TV audio can land paused after a skip — re-assert play when intent says so.
    private func kickPlaybackIfNeeded() {
        guard shouldEngagePlayback(startPlaying: true), current != nil, !isRebuilding else { return }
        #if os(tvOS)
        if tvUsingAudioPlayer {
            if !tvAudio.isPlaying { tvAudio.play() }
            if !isPlaying { isPlaying = true }
            pushNowPlayingInfo()
            return
        }
        #endif
        playCurrentWhenReady()
    }

    #if !os(tvOS)
    /// Stronger than `play()` for the live-report dead state: intent says play,
    /// item is ready with buffer, but AVPlayer stays at rate=0 / tcs=paused.
    /// `playImmediately` bypasses stall-minimization waits that can leave the
    /// transport parked after a session blip (podcast stop, scene hop, etc.).
    /// After long idle, forced session re-seat + a pause→play cycle matches the
    /// workaround that always unsticks a silent "playing" UI.
    private func forceEngagePlayback(reason: String) {
        guard wantsToPlay, current != nil, !isRebuilding else { return }
        guard let item = player.currentItem else {
            playCurrentWhenReady()
            return
        }
        configureAudioSession(force: true)
        restorePlayerOutputVolume()
        let ready = item.status == .readyToPlay
        let empty = item.isPlaybackBufferEmpty
        if PlaybackResilience.shouldForcePlayImmediately(
            reason: reason, itemReady: ready, bufferEmpty: empty)
        {
            player.automaticallyWaitsToMinimizeStalling = false
            itemReadyCancellable?.cancel()
            itemReadyCancellable = nil
            itemReadyTimeout?.cancel()
            itemReadyTimeout = nil
            if PlaybackResilience.shouldCyclePausePlayAfterForce(
                forcePlayAttempt: pausedWantingForcePlayCount,
                reason: reason)
            {
                // Match the user workaround: a real pause before play re-seats
                // transport after long-idle session blips.
                player.pause()
                configureAudioSession(force: true)
            }
            player.playImmediately(atRate: 1.0)
            if player.rate < 0.01 {
                player.rate = 1.0
            }
            DromeDiagnostics.logPlayer(
                "forceEngage \(reason) rate=\(String(format: "%.2f", player.rate)) tcs=\(player.timeControlStatus.rawValue)")
            if !isPlaying { isPlaying = true }
            pushNowPlayingInfo()
            logForceEngageOutcome(reason: reason, item: item)
            return
        }
        playCurrentWhenReady()
    }

    /// The rate read right after `playImmediately` is always 1.0. Look again
    /// once AVPlayer has settled and, if it refused, log why.
    private func logForceEngageOutcome(reason: String, item: AVPlayerItem) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self, self.player.currentItem === item else { return }
            guard self.player.timeControlStatus != .playing || self.player.rate < 0.01 else { return }
            let waiting = self.player.reasonForWaitingToPlay?.rawValue ?? "nil"
            let playerErr = self.player.error.map { "\(($0 as NSError).domain)#\(($0 as NSError).code)" } ?? "nil"
            let itemErr = item.error.map { "\(($0 as NSError).domain)#\(($0 as NSError).code)" } ?? "nil"
            let lastLog = item.errorLog()?.events.last.map {
                "\($0.errorDomain)#\($0.errorStatusCode) \($0.errorComment ?? "")"
            } ?? "nil"
            let session = AVAudioSession.sharedInstance()
            let detail = "tcs=\(self.player.timeControlStatus.rawValue) waiting=\(waiting) "
                + "playerErr=\(playerErr) itemErr=\(itemErr) errorLog=\(lastLog) "
                + "otherAudio=\(session.isOtherAudioPlaying) "
                + "silenceHint=\(session.secondaryAudioShouldBeSilencedHint) "
                + "eq=\(item.audioMix != nil) sessionErr=\(self.lastAudioSessionActivationError ?? "nil")"
            guard detail != self.lastForceEngageRefusal else { return }
            self.lastForceEngageRefusal = detail
            DromeDiagnostics.logPlayer(
                "forceEngage \(reason) refused: rate=\(String(format: "%.2f", self.player.rate)) \(detail)")
        }
    }
    #endif

    /// Fully detach audible output before swapping tracks.
    ///
    /// `pause` + `removeAllItems` alone is not enough on Bluetooth headphones —
    /// the outgoing item's already-decoded PCM can keep draining into A2DP while
    /// the next item starts, so two songs play at once. Mute first, cancel seeks,
    /// and nil the current item before clearing the queue.
    private func silenceAndClearPlayerQueue(reason: String) {
        // During overlap handoff the outgoing track lives on `fadingPlayer` —
        // only tear it down for explicit stops, not the incoming rebuild.
        if !overlapHandoffInProgress {
            endOverlapCrossfade()
        }
        playbackGeneration += 1
        itemReadyGeneration += 1
        itemReadyCancellable?.cancel()
        itemReadyCancellable = nil
        itemReadyTimeout?.cancel()
        itemReadyTimeout = nil
        player.pause()
        player.rate = 0
        if player.volume > 0.001 {
            setPlayerVolume(0, reason: "silence+\(reason)", immediate: true)
        }
        for entry in window {
            entry.playerItem.cancelPendingSeeks()
        }
        if let item = player.currentItem {
            item.cancelPendingSeeks()
        }
        #if !os(tvOS)
        iosActivePlaybackItemID = nil
        #endif
        player.replaceCurrentItem(with: nil)
        player.removeAllItems()
        window.removeAll()
        DromeDiagnostics.logPlayer("silence+clear (\(reason)) gen=\(playbackGeneration)")
    }

    /// Lift volume only from the muted floor used by `silenceAndClearPlayerQueue`.
    /// Never force 1.0 — that ignored ReplayGain (~−6 dB / ~0.5 for untagged).
    /// Never interrupt an active overlap / outgoing mix-transition fade.
    private func restorePlayerOutputVolume() {
        let preserve = fadingPlayer != nil
            || overlapHandoffInProgress
            || fadeInGain < 0.999
            // Muted by a rebuild near the end: lift it; the fade tick then
            // brings it back down to the curve instead of staying silent.
            || (isInOutgoingCrossfadeWindow() && player.volume > 0.001)
        let rg = currentReplayGainVolume()
        guard let target = PlaybackResilience.replayGainRestoreTarget(
            currentVolume: player.volume,
            replayGainVolume: rg,
            preserveCrossfade: preserve
        ) else { return }
        setPlayerVolume(target, reason: "restore-replaygain", immediate: true)
    }

    /// True while the single-stream outgoing mix fade is pulling volume down.
    private func isInOutgoingCrossfadeWindow(at position: TimeInterval? = nil) -> Bool {
        guard fadingPlayer == nil, !overlapHandoffInProgress else { return false }
        guard let song = current?.song else { return false }
        let mode = AudioFXPreferences.mixTransitionMode
        guard mode != .off else { return false }
        let total = duration > 1 ? duration : TimeInterval(song.duration ?? 0)
        let fadeSeconds = AudioFXPreferences.resolvedFadeOutSeconds(
            for: song, trackDuration: total)
        guard fadeSeconds > 0, total > fadeSeconds + 2 else { return false }
        let remaining = total - (position ?? accurateElapsed())
        return remaining > 0 && remaining <= fadeSeconds
    }

    private func setPlayerVolume(_ newValue: Float, reason: String, immediate: Bool = false) {
        let apply: () -> Void = { [weak self] in
            guard let self else { return }
            let old = self.player.volume
            guard abs(old - newValue) > 0.001 else { return }
            DromeDiagnostics.logPlayer(
                String(format: "volume %.3f→%.3f (%@)", old, newValue, reason))
            self.player.volume = newValue
        }
        if immediate {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private func observeNetworkStreamChanges() {
        NotificationCenter.default.publisher(for: .dromeNetworkPathChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                let regained = (note.userInfo?["regained"] as? Bool) ?? false
                self?.handlePossibleCellularStreamChange(regained: regained)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .dromeServerBaseURLChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleServerBaseURLChanged()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: CleanMode.didChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard CleanMode.skipsExplicit else { return }
                self?.drainLowRatedFromQueues()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: PlaybackPreferences.streamPreferenceDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.rebuildForStreamPreferenceChange()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: AudioFXPreferences.audioFXDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.applyAudioFXVolume()
                self?.refreshEqualizerOnWindow()
                #if !os(tvOS)
                // Crossfade turned on: the queued next song can't stay queued.
                if let self, self.window.count > 1, let next = self.window.last?.queueItem,
                   self.gaplessSuccessorPolicyBlock(next: next) != nil {
                    self.dropQueuedSuccessor(reason: "audio settings changed")
                }
                self?.queueSuccessorSoon()
                #endif
            }
            .store(in: &cancellables)

        #if !os(tvOS)
        NotificationCenter.default.publisher(for: AudioFocus.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                // Re-assert Now Playing + remote surface after podcast ↔ music swaps.
                guard let self, AudioFocus.shared.isOwner(.music) else { return }
                self.pushNowPlayingInfo()
            }
            .store(in: &cancellables)
        #endif
    }

    func shutdown() {
        SharePlayRuntime.shared.bind(nil)
        leaveSharePlay()
        cancelAutoplayWork()
        prefetchTask?.cancel()
        prefetchTask = nil
        itemReadyCancellable?.cancel()
        itemReadyCancellable = nil
        itemReadyTimeout?.cancel()
        itemReadyTimeout = nil
        #if os(tvOS)
        tvRebuildGeneration += 1
        tvLoadTask?.cancel()
        tvLoadTask = nil
        tvActivePlaybackItemID = nil
        tvAudio.stop()
        tvUsingAudioPlayer = false
        #else
        clearStallRecoveryState(resetForcedResilient: true)
        deferredRecoverySeekTask?.cancel()
        deferredRecoverySeekTask = nil
        pendingRecoveryResumeAt = nil
        deferRebuildPlayback = false
        eagerFormatRebuildSeek = false
        healthProbeCancellable?.cancel()
        healthProbeCancellable = nil
        routeSampleTask?.cancel()
        routeSampleTask = nil
        successorTask?.cancel()
        successorTask = nil
        gaplessEndWatchTask?.cancel()
        gaplessEndWatchTask = nil
        eqLateAttachTask?.cancel()
        eqLateAttachTask = nil
        loaderTargetsTask?.cancel()
        loaderTargetsTask = nil
        trackLoader.onCompleted = nil
        trackLoader.shutdown()
        #endif
        silenceAndClearPlayerQueue(reason: "shutdown")
        restorePlayerOutputVolume()
        unbindPlayerInstanceObservers()
        cancellables.removeAll()
        nowPlaying.update(song: nil, elapsed: 0, duration: 0, isPlaying: false)
    }

    // MARK: - Public API: starting playback

    /// Play a collection starting at the tapped index, always in order
    /// (Play turns shuffle off; use `playShuffled` for shuffle).
    /// - Parameter clearUserQueue: When false, keeps explicitly queued tracks.
    func play(_ songs: [Song], startAt index: Int = 0, context: PlaybackContext,
              clearUserQueue: Bool = true) {
        guard songs.indices.contains(index) else { return }
        let shouldClearUserQueue = clearUserQueue && !preserveUserQueueOnce
        preserveUserQueueOnce = false
        runLocalPlayback { [self] in
            pushSessionUndoIfNeeded()
            cancelAutoplayWork()
            ratings.ingest(songs)
            if shuffleMode != .off {
                suppressShuffleReorder = true
                shuffleMode = .off
                suppressShuffleReorder = false
            }
            self.context = normalizedPlaybackContext(context, songs: songs)
            if context.label != NonstopEngine.label {
                nonstopSession.reset()
            }
            fullContextSongs = songs

            let startSong = songs[index]
            originalContextOrder = Array(songs[(index + 1)...]).map { QueueItem(song: $0) }
            contextQueue = originalContextOrder
            if shouldClearUserQueue {
                userQueue.removeAll()
            }
            history.removeAll()
            // Direct user tap — always honor the chosen track even if low-rated.
            let picked = QueueItem(song: startSong)
            // A mix / vibe opens on its own first song — the player chose it.
            // Tapping a particular row (including in a mix) is the listener's pick.
            let mixOpener = context.kind == .mix && index == 0
            handPickedItemID = mixOpener ? nil : picked.id
            setCurrent(picked, startPlaying: true, allowLowRated: true)
            // Catalogue previews never seed Infinite Shuffle.
            if !startSong.isPreview {
                ensureAutoplayBuffer()
            }
            persistSessionSoon()
            broadcastSharePlayIfNeeded()
        }
    }

    /// Runs `action` so any nested `play` / `playShuffled` keeps the user queue.
    func performPreservingUserQueue(_ action: () -> Void) {
        preserveUserQueueOnce = true
        action()
        preserveUserQueueOnce = false
    }

    /// Swap into a new mix / vibe queue without tearing down the current item.
    /// Used by Instant Mix / Vibe Tuner so the song you are already hearing
    /// keeps playing while Up Next becomes the new mix.
    func adoptUpcomingMix(
        _ songs: [Song],
        context: PlaybackContext,
        clearUserQueue: Bool = true
    ) {
        guard let current else {
            guard !songs.isEmpty else { return }
            play(songs, startAt: 0, context: context, clearUserQueue: clearUserQueue)
            return
        }
        let upcoming = songs.filter { $0.id != current.song.id }
        runLocalPlayback { [self] in
            pushSessionUndoIfNeeded()
            cancelAutoplayWork()
            ratings.ingest([current.song] + upcoming)
            // Fresh mix order — don't inherit a prior shuffle mode that would
            // reshuffle the curated vibe picks under the user.
            if shuffleMode != .off {
                suppressShuffleReorder = true
                shuffleMode = .off
                suppressShuffleReorder = false
            }
            self.context = context
            fullContextSongs = [current.song] + upcoming
            originalContextOrder = upcoming.map { QueueItem(song: $0) }
            contextQueue = originalContextOrder
            if clearUserQueue {
                userQueue.removeAll()
            }
            // Leave `current`, history, and AVPlayer alone — no rebuild.
            resyncUpcomingWindow()
            ensureAutoplayBuffer()
            persistSessionSoon()
            broadcastSharePlayIfNeeded()
            pushNowPlayingInfo()
        }
    }

    /// Shuffle-button entry point: enables shuffle (smart by default) and
    /// picks the opening track from the weighted pool too.
    func playShuffled(_ songs: [Song], context: PlaybackContext, clearUserQueue: Bool = true) {
        guard !songs.isEmpty else { return }
        let shouldClearUserQueue = clearUserQueue && !preserveUserQueueOnce
        preserveUserQueueOnce = false
        runLocalPlayback { [self] in
            pushSessionUndoIfNeeded()
            cancelAutoplayWork()
            ratings.ingest(songs)
            if shuffleMode == .off { shuffleMode = .smart }
            self.context = normalizedPlaybackContext(context, songs: songs)
            fullContextSongs = songs

            // ShuffleEngine keeps OOR out of algorithmic pools, but falls back
            // to the full list when every track is excluded so Shuffle still
            // shuffles (instead of silently playing in order).
            let pool = orderedForShuffle(songs)
            guard let first = pool.first else { return }
            originalContextOrder = songs.filter { $0.id != first.id }.map { QueueItem(song: $0) }
            contextQueue = pool.dropFirst().map { QueueItem(song: $0) }
            if shouldClearUserQueue {
                userQueue.removeAll()
            }
            history.removeAll()
            setCurrent(QueueItem(song: first), startPlaying: true, allowLowRated: true)
            ensureAutoplayBuffer()
            persistSessionSoon()
        }
    }

    /// Restore a previously saved listening session (queue + shuffle).
    /// Playhead always starts at 0 — recents should replay, not scrub mid-track.
    @discardableResult
    func resumeSession(forKey key: String) -> Bool {
        guard var snap = sessionStore?.snapshot(forResumeKey: key) else { return false }
        snap.elapsed = 0
        runLocalPlayback { [self] in
            restore(snap, seeking: false, startPlaying: true, recordPlay: true)
        }
        return true
    }

    /// Resume the most recently persisted session and start playing.
    @discardableResult
    func resumeLatestSession() -> Bool {
        guard let snap = sessionStore?.latest() else { return false }
        runLocalPlayback { [self] in
            restore(snap, seeking: true, startPlaying: true, recordPlay: true)
        }
        return true
    }

    private func restore(_ snap: PlaybackSessionSnapshot,
                         seeking: Bool = true,
                         startPlaying: Bool = true,
                         recordPlay: Bool = true) {
        cancelAutoplayWork()
        ratings.ingest(snap.fullContextSongs + [snap.currentSong]
                       + snap.history + snap.userQueue + snap.contextQueue)
        suppressShuffleReorder = true
        shuffleMode = ShuffleMode(rawValue: snap.shuffleMode) ?? .off
        suppressShuffleReorder = false
        switch snap.repeatMode {
        case "all": repeatMode = .all
        case "one": repeatMode = .one
        default: repeatMode = .off
        }
        autoplayEnabled = snap.autoplayEnabled
        fullContextSongs = snap.fullContextSongs
        context = normalizedPlaybackContext(snap.makeContext(), songs: snap.fullContextSongs)
        history = snap.history.map { QueueItem(song: $0) }
        userQueue = snap.userQueue.map { QueueItem(song: $0) }
        contextQueue = snap.contextQueue.map { song in
            let isAutoplay = !snap.fullContextSongs.contains(where: { $0.id == song.id })
            return QueueItem(song: song, isAutoplay: isAutoplay)
        }
        originalContextOrder = snap.originalContextOrder.map { QueueItem(song: $0) }
        setCurrent(QueueItem(song: snap.currentSong),
                   startPlaying: startPlaying,
                   allowLowRated: true,
                   recordPlay: recordPlay)
        if seeking, snap.elapsed > 0.5 {
            #if os(tvOS)
            // Paint the mini-player progress immediately; AV seek catches up.
            setPlayhead(elapsed: snap.elapsed)
            seek(to: snap.elapsed)
            #else
            // The new item isn't in the player yet (it's inserted async), so
            // a plain seek here only moved the UI and audio began at 0:00.
            resumeAfterRebuild(at: snap.elapsed, play: startPlaying, label: "restore")
            #endif
        }
        ensureAutoplayBuffer()
        persistSessionSoon()
    }

    private func persistSessionSoon() {
        persistTask?.cancel()
        persistTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            persistSessionNow()
        }
    }

    private func persistSessionNow(force: Bool = false) {
        // Never snapshot mid tear-down — AVPlayer's currentTime can still be
        // the previous track while `current` already advanced.
        if !force, isPlayerTransitioning { return }
        guard let store = sessionStore, let snap = makeSessionSnapshot() else { return }
        store.save(snap)
    }

    // MARK: - Public API: transport

    func playPause() {
        if jamBlocksUserTransport() { return }
        if wantsToPlay, !isSilentlyStuck { pause() } else { resume() }
    }

    /// Intent says play but nothing is coming out: an interruption whose
    /// `.ended` never arrived, or a stall recovery that gave up. Toggling on
    /// intent alone made the headphone button *pause* here, so a press did
    /// nothing and only opening the app (which cleared the intent) worked.
    /// A brand-new item still loading (ready-wait) is not stuck — a press
    /// there should pause. A second press soon after a stuck kick pauses,
    /// so the listener can always stop it.
    private var isSilentlyStuck: Bool {
        guard wantsToPlay, current != nil else { return false }
        if let kicked = lastStuckResumeAt, Date().timeIntervalSince(kicked) < 8 { return false }
        if audioSessionInterrupted || resumeAfterInterruption { return true }
        #if os(tvOS)
        return false
        #else
        if isRebuilding || itemReadyCancellable != nil { return false }
        let audible = player.timeControlStatus == .playing && player.rate > 0.01
        return !audible && !playheadRecentlyAdvanced(within: 4)
        #endif
    }

    private var lastStuckResumeAt: Date?
    private var resumeVerifyTask: Task<Void, Never>?

    func resume(bypassConnectGate: Bool = false) {
        let wasStuck = isSilentlyStuck
        let body = { [self] in
            if wasStuck {
                lastStuckResumeAt = Date()
                DromeDiagnostics.logPlayer("resume while silently stuck → hard kick \(diagnosticStateLine())")
            }
            AudioFocus.shared.claim(.music)
            onWillStartPlayback?()
            clearRemotePlayheadMirror()
            setPlaybackIntent(true)
            resumeAfterInterruption = false
            audioSessionInterrupted = false
            activateAudioSession()
            #if os(tvOS)
            if tvUsingAudioPlayer {
                tvAudio.play()
                persistSessionSoon()
                return
            }
            #endif
            #if os(tvOS)
            playCurrentWhenReady()
            #else
            if wasStuck {
                // play() alone no-ops when AVPlayer is parked after a session
                // blip; re-seat the session and force the transport.
                configureAudioSession(force: true)
                if player.currentItem?.status == .readyToPlay { player.pause() }
                forceEngagePlayback(reason: "user-play paused-wanting")
            } else {
                playCurrentWhenReady()
            }
            #endif
            verifyResumeStarted(stuck: wasStuck)
            persistSessionSoon()
        }
        if bypassConnectGate {
            body()
        } else {
            runLocalPlayback(body)
        }
    }

    /// A Play from headphones / lock screen usually arrives while Drome is in
    /// the background. If that first attempt doesn't produce sound, nothing
    /// else would try again until the app was opened — so keep the app awake
    /// briefly and hand off to stall recovery.
    private func verifyResumeStarted(stuck: Bool) {
        #if os(iOS)
        resumeVerifyTask?.cancel()
        var taskID = UIBackgroundTaskIdentifier.invalid
        taskID = UIApplication.shared.beginBackgroundTask(withName: "drome.verify-resume") {
            UIApplication.shared.endBackgroundTask(taskID)
            taskID = .invalid
        }
        resumeVerifyTask = Task { @MainActor [weak self] in
            defer {
                if taskID != .invalid { UIApplication.shared.endBackgroundTask(taskID) }
            }
            for delay in [2_500, 4_000] as [UInt64] {
                try? await Task.sleep(nanoseconds: delay * 1_000_000)
                guard !Task.isCancelled, let self, self.wantsToPlay, self.current != nil else { return }
                if self.playheadRecentlyAdvanced(within: 2) { return }
                // Still opening a fresh item — its own timeout handles that.
                if self.isRebuilding || (!stuck && self.itemReadyCancellable != nil) { continue }
                let paused = self.player.timeControlStatus == .paused
                DromeDiagnostics.logPlayer(
                    "resume produced no audio after \(delay)ms → recover \(self.diagnosticStateLine())")
                self.activateAudioSession()
                self.scheduleStallRecovery(
                    reason: paused ? "user-play paused-wanting" : "user-play waiting",
                    force: true)
            }
        }
        #endif
    }

    func pause() {
        resumeVerifyTask?.cancel()
        resumeVerifyTask = nil
        setPlaybackIntent(false)
        resumeAfterInterruption = false
        // A ready-wait or seek finishing after this must not start audio.
        itemReadyCancellable?.cancel()
        itemReadyCancellable = nil
        itemReadyTimeout?.cancel()
        itemReadyTimeout = nil
        endOverlapCrossfade()
        #if os(tvOS)
        tvAudio.pause()
        #endif
        player.pause()
        persistSessionNow()
    }

    /// Seeds mini-player / now-playing chrome without starting AVPlayer.
    /// Used by `-UITestWalk` so XCUITest can open music Now Playing offline.
    func adoptSongForChrome(
        _ song: Song,
        elapsed: TimeInterval = 0,
        playing: Bool = false
    ) {
        let item = QueueItem(song: song)
        current = item
        context = PlaybackContext(label: "UITest", kind: .mix)
        contextQueue = []
        userQueue = [QueueItem(song: Song(
            id: "uitest-song-next",
            title: "UITest Up Next",
            album: song.album,
            artist: song.artist,
            duration: 180))]
        setPlayhead(elapsed: elapsed, duration: TimeInterval(song.duration ?? 0))
        setPlaybackIntent(playing)
        activeStreamBadge = "UITest · 320 kbps"
    }

    private func setPlaybackIntent(_ playing: Bool) {
        let changed = wantsToPlay != playing
        wantsToPlay = playing
        if isPlaying != playing {
            isPlaying = playing
        }
        if changed { broadcastSharePlayIfNeeded() }
    }

    /// Publish loaded buffer + waiting state for Now Playing’s scrubber.
    /// Adapted from Aura’s `bufferProgress` / `isBuffering` (GPL-3.0) — see NOTICE.
    private func refreshBufferProgress() {
        #if os(tvOS)
        if tvUsingAudioPlayer {
            if abs(bufferProgress - 1) > 0.02 { bufferProgress = 1 }
            if isBuffering { isBuffering = false }
            return
        }
        #endif
        guard let item = player.currentItem else {
            if bufferProgress != 0 { bufferProgress = 0 }
            if isBuffering { isBuffering = false }
            return
        }
        let length = max(duration, liveItemDuration(item) ?? 0, 0.1)
        var loadedEnd: Double = 0
        for value in item.loadedTimeRanges {
            let range = value.timeRangeValue
            let start = CMTimeGetSeconds(range.start)
            let dur = CMTimeGetSeconds(range.duration)
            guard start.isFinite, dur.isFinite else { continue }
            loadedEnd = max(loadedEnd, start + dur)
        }
        var nextBuffer = min(max(0, loadedEnd / length), 1)
        #if !os(tvOS)
        // Saved-to-phone progress, not just AVPlayer's short read-ahead.
        if let key = loaderKey(of: item), let status = trackLoader.status(key: key) {
            if status.isComplete {
                nextBuffer = 1
            } else if let total = status.totalBytes, total > 0 {
                nextBuffer = max(nextBuffer, min(1, Double(status.downloadedBytes) / Double(total)))
            }
        }
        #endif
        if abs(nextBuffer - bufferProgress) >= 0.02 {
            bufferProgress = nextBuffer
        }
        #if !os(tvOS)
        if awaitingFirstByte, !item.loadedTimeRanges.isEmpty {
            noteFirstByteArrived()
        }
        #endif
        let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            || (wantsToPlay && item.isPlaybackBufferEmpty && !item.isPlaybackLikelyToKeepUp)
        if waiting != isBuffering {
            isBuffering = waiting
        }
    }

    func next() {
        if jamBlocksUserTransport() { return }
        let keepPlaying = wantsToPlay
        endOverlapCrossfade()
        // Rapid Next while tearing down AVPlayer crashed — coalesce into one jump.
        if isHandlingTrackEnd || isRebuilding || rebuildDepth > 0 {
            pendingNextCount += 1
            pendingAdvanceAfterRebuild = true
            DromeDiagnostics.logPlayer("next coalesced (pending=\(pendingNextCount)) \(diagnosticStateLine())")
            return
        }
        // Nonstop: two early skips of the same artist leave them out of this run.
        if isNonstop, elapsed < NonstopEngine.earlySkipSeconds {
            let artist = current?.song.artistId ?? current?.song.artist
            nonstopSession.recordEarlySkip(artist: artist)
            if let artist, nonstopSession.bannedArtists.contains(artist) {
                removeUpcoming(matchingArtist: artist)
            }
        }
        noteEarlySkipIfLearnable()
        // Drop leading low-rated tracks when the user opted into global skip.
        drainLowRatedFromQueues(resyncWindow: false)
        let skips = 1 + pendingNextCount
        pendingNextCount = 0
        DromeDiagnostics.logPlayer("next advanceBy(\(skips))")
        advanceBy(skips, playImmediately: keepPlaying)
    }

    /// Skipping a song the player picked (shuffle, autoplay, a mix) within its
    /// first seconds plays that artist a little less from now on. Songs the
    /// listener chose themselves, and a stalled song that never got going,
    /// don't count.
    private func noteEarlySkipIfLearnable() {
        guard let item = current, !item.song.isPreview,
              item.id != handPickedItemID,
              elapsed >= 1, elapsed < ListenerMemory.earlySkipSeconds else { return }
        let playerChose = item.isAutoplay || shuffleMode != .off || context?.kind == .mix
        guard playerChose, context?.kind != .outOfRotation else { return }
        onEarlySkip?(item.song)
    }

    /// “Not for this station” — song out for this Nonstop; artist twice bans upcoming.
    func dislikeNonstopSong() {
        guard isNonstop, let song = current?.song else { return }
        let bannedArtists = nonstopSession.dislike(song: song)
        for artist in bannedArtists {
            removeUpcoming(matchingArtist: artist)
        }
        // Also drop this exact song if it was re-queued.
        contextQueue.removeAll { $0.song.id == song.id }
        userQueue.removeAll { $0.song.id == song.id }
        next()
    }

    /// Start Aura-style Nonstop: open on liked/seed tracks, refill forever.
    func startNonstop(seeds: [Song] = []) {
        nonstopSession.reset()
        autoplayEnabled = true
        let opening = NonstopEngine.opening(
            from: seeds,
            excludedGenres: MadeForYouPreferences.excludedGenres)
        let context = PlaybackContext(label: NonstopEngine.label, kind: .mix)
        if opening.isEmpty {
            // Empty seed — kick Infinite Shuffle and label it Nonstop once audio lands.
            self.context = context
            continueWithAutoplayIfNeeded(playImmediately: true)
            return
        }
        play(opening, startAt: 0, context: context)
        ensureAutoplayBuffer()
    }

    private func removeUpcoming(matchingArtist artist: String) {
        guard !artist.isEmpty else { return }
        let matches: (Song) -> Bool = { song in
            song.artistId == artist || song.artist == artist
        }
        contextQueue.removeAll { matches($0.song) }
        userQueue.removeAll { matches($0.song) }
        resyncUpcomingWindow()
    }

    /// Skip `count` tracks with a single player rebuild (not N nested rebuilds).
    private func advanceBy(_ count: Int, playImmediately: Bool) {
        let steps = max(1, count)
        guard !isHandlingTrackEnd else {
            pendingNextCount += steps
            pendingAdvanceAfterRebuild = true
            return
        }
        if isRebuilding || rebuildDepth > 0 {
            pendingNextCount += steps
            pendingAdvanceAfterRebuild = true
            return
        }
        isHandlingTrackEnd = true
        defer { isHandlingTrackEnd = false }

        drainLowRatedFromQueues(resyncWindow: false)

        if let current {
            history.append(current)
            scrobbleSubmission(current.song)
        }

        var landed: QueueItem?
        var skipped = 0
        while skipped < steps {
            guard let upNext = peekUpcoming(limit: 1).first else { break }
            consumeFromQueues(upNext)
            skipped += 1
            if skipped < steps {
                history.append(upNext)
            } else {
                landed = upNext
            }
        }

        if let landed {
            DromeDiagnostics.logPlayer("advanceBy(\(count)) → \(landed.song.id) «\(landed.song.title)»")
            setCurrent(landed, startPlaying: playImmediately)
            if !playImmediately {
                pinPlayheadToStart()
            }
            ensureAutoplayBuffer()
            return
        }
        if playImmediately {
            handleQueueExhausted()
        }
    }

    func previous(preferPreviousTrack: Bool = false) {
        if jamBlocksUserTransport() { return }
        let keepPlaying = wantsToPlay
        endOverlapCrossfade()
        // Hardware / lock-screen previous: restart if we're >3s into the track.
        if !preferPreviousTrack && elapsed > 3 {
            seek(to: 0)
            return
        }
        // Art-swipe / explicit "go back": always the last played song — never restart.
        if let prev = history.popLast() {
            if let current {
                contextQueue.insert(current, at: 0)
            }
            setCurrent(prev, startPlaying: keepPlaying)
            return
        }
        // Accidental Play replaced the queue — restore the displaced session.
        if restoreUndoneSession() { return }
        if !preferPreviousTrack { seek(to: 0) }
    }

    /// Art-swipe advance: exactly one step to the peeked neighbor, no low-rated
    /// drain / auto-skip (those would land on a different song than the cover).
    func advanceFromArtSwipe(goingNext: Bool) {
        if jamBlocksUserTransport() { return }
        let keepPlaying = wantsToPlay
        endOverlapCrossfade()
        // Same coalesce as `next()` — never nest removeAllItems / replace while
        // a rebuild is already tearing the queue down (dual-audio on BT).
        if isHandlingTrackEnd || isRebuilding || rebuildDepth > 0 {
            if goingNext {
                pendingNextCount += 1
                pendingAdvanceAfterRebuild = true
            }
            return
        }
        if goingNext {
            guard let upNext = peekUpcoming(limit: 1).first else { return }
            noteEarlySkipIfLearnable()
            cancelAutoplayWork()
            if let current {
                history.append(current)
                scrobbleSubmission(current.song)
            }
            consumeFromQueues(upNext)
            // Force the setCurrent path (not AVQueuePlayer.advance) so we don't
            // hit handleCurrentItemChange's async low-rated skip.
            setCurrent(upNext, startPlaying: keepPlaying, allowLowRated: true)
            if !keepPlaying {
                pinPlayheadToStart()
            }
            ensureAutoplayBuffer()
        } else {
            previous(preferPreviousTrack: true)
            if !keepPlaying {
                pinPlayheadToStart()
            }
        }
    }

    /// Re-assert play/pause after a skip so transient AVPlayer status cannot
    /// flip the transport button.
    private func applyPlaybackIntent(_ playing: Bool) {
        setPlaybackIntent(playing)
        if playing {
            activateAudioSession()
            playCurrentWhenReady()
        } else {
            #if os(tvOS)
            tvAudio.pause()
            #endif
            player.pause()
            player.rate = 0
        }
        pushNowPlayingInfo()
    }

    /// Force the visible + actual playhead to 0 after a paused skip/advance.
    private func pinPlayheadToStart() {
        setPlayhead(elapsed: 0)
        #if os(tvOS)
        if tvUsingAudioPlayer {
            tvAudio.seek(to: 0)
            return
        }
        #endif
        guard player.currentItem != nil else { return }
        let target = CMTime.zero
        seekEpoch += 1
        let epoch = seekEpoch
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.seekEpoch == epoch else { return }
                self.markSeekApplied(epoch: epoch)
                self.setPlayhead(elapsed: 0)
                self.pushNowPlayingInfo()
            }
        }
    }

    private func playCurrentWhenReady() {
        // Completions (seek, ready-wait, deferred resume) captured "play" when
        // they started; the user may have paused since.
        guard wantsToPlay else { return }
        let generation = playbackGeneration
        #if os(tvOS)
        if tvUsingAudioPlayer {
            tvAudio.play()
            return
        }
        guard let item = player.currentItem else { return }
        if item.status == .failed {
            retryCurrentAfterDecodeFailure()
            return
        }
        if itemIsSafeToStart(item) {
            itemReadyCancellable = nil
            itemReadyTimeout?.cancel()
            guard generation == playbackGeneration, item === player.currentItem else { return }
            restorePlayerOutputVolume()
            player.play()
            return
        }
        waitUntilItemReady(item) { [weak self] in
            guard let self, generation == self.playbackGeneration else { return }
            self.playCurrentWhenReady()
        }
        #else
        guard let item = player.currentItem else { return }
        if item.status == .failed {
            itemReadyCancellable = nil
            itemReadyTimeout?.cancel()
            if recoverFailedItemOrSkip(reason: "current-item-failed") { return }
            return
        }
        // Downloaded / fully saved songs: play immediately. Waiting on
        // readyToPlay with PreferPreciseDuration forced multi-second FLAC
        // probes before any sound.
        if itemPlaysFromDisk(item) {
            itemReadyCancellable = nil
            itemReadyTimeout?.cancel()
            guard generation == playbackGeneration, item === player.currentItem else { return }
            player.automaticallyWaitsToMinimizeStalling = false
            restorePlayerOutputVolume()
            startPlaybackTransport(item: item, preferImmediate: true)
            return
        }
        player.automaticallyWaitsToMinimizeStalling = true
        if itemIsSafeToStart(item) {
            itemReadyCancellable = nil
            itemReadyTimeout?.cancel()
            guard generation == playbackGeneration, item === player.currentItem else { return }
            restorePlayerOutputVolume()
            // Fully buffered HTTP (warm cache / completed fill) — use
            // playImmediately so session blips can't leave rate=0 forever.
            let fullyBuffered = !item.isPlaybackBufferEmpty
                && (item.isPlaybackLikelyToKeepUp || bufferedAheadSeconds(item) >= 8)
            startPlaybackTransport(item: item, preferImmediate: fullyBuffered)
            return
        }
        waitUntilItemReadyForPlayback(item, playbackGeneration: generation)
        #endif
    }

    #if !os(tvOS)
    /// Start AVPlayer transport. `playImmediately` when the buffer is already
    /// healthy — plain `play()` can no-op into paused after audio-session blips.
    private func startPlaybackTransport(item: AVPlayerItem, preferImmediate: Bool) {
        guard wantsToPlay else { return }
        if preferImmediate, item.status == .readyToPlay, !item.isPlaybackBufferEmpty {
            player.automaticallyWaitsToMinimizeStalling = false
            player.playImmediately(atRate: 1.0)
            if player.rate < 0.01 {
                player.rate = 1.0
            }
        } else {
            player.play()
        }
    }

    /// Hold play() until the first packets are buffered so remote audio
    /// doesn't start into an empty pipe (clicks / static / grain).
    /// tvOS uses `waitUntilItemReady` + `retryCurrentAfterDecodeFailure` instead.
    private func waitUntilItemReadyForPlayback(
        _ item: AVPlayerItem,
        playbackGeneration expectedPlayback: Int
    ) {
        itemReadyCancellable?.cancel()
        itemReadyTimeout?.cancel()
        itemReadyGeneration += 1
        let generation = itemReadyGeneration
        if itemIsSafeToStart(item) {
            guard expectedPlayback == playbackGeneration, item === player.currentItem else { return }
            restorePlayerOutputVolume()
            let fullyBuffered = !item.isPlaybackBufferEmpty
                && (item.isPlaybackLikelyToKeepUp || bufferedAheadSeconds(item) >= 8)
            startPlaybackTransport(item: item, preferImmediate: fullyBuffered)
            return
        }
        let solo = current?.song.needsSoloStream == true
        let timeoutNs: UInt64 = solo ? 10_000_000_000 : 5_000_000_000
        itemReadyTimeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNs)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self,
                      generation == self.itemReadyGeneration,
                      expectedPlayback == self.playbackGeneration,
                      item === self.player.currentItem,
                      !self.isRebuilding else { return }
                self.itemReadyCancellable = nil
                if item.status == .failed {
                    _ = self.recoverFailedItemOrSkip(reason: "ready-timeout-failed")
                } else if self.itemIsSafeToStart(item) || item.status == .readyToPlay {
                    // readyToPlay with a thin buffer is OK — AVPlayer will wait.
                    self.restorePlayerOutputVolume()
                    let fullyBuffered = !item.isPlaybackBufferEmpty
                        && (item.isPlaybackLikelyToKeepUp
                            || self.bufferedAheadSeconds(item) >= 8)
                    self.startPlaybackTransport(item: item, preferImmediate: fullyBuffered)
                } else {
                    // Do NOT force-play into a totally empty pipe (1s blip → stall loop).
                    DromeDiagnostics.logPlayer("ready-timeout without buffer → stall recover")
                    self.scheduleStallRecovery(reason: "ready-timeout", force: true)
                }
                self.flushPendingJamIfNeeded()
            }
        }
        itemReadyCancellable = Publishers.Merge3(
            item.publisher(for: \.status).map { _ in () },
            item.publisher(for: \.isPlaybackLikelyToKeepUp).map { _ in () },
            item.publisher(for: \.loadedTimeRanges).map { _ in () }
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in
            guard let self,
                  generation == self.itemReadyGeneration,
                  expectedPlayback == self.playbackGeneration,
                  item === self.player.currentItem,
                  !self.isRebuilding else { return }
            if item.status == .failed {
                self.itemReadyTimeout?.cancel()
                self.itemReadyCancellable = nil
                if self.recoverFailedItemOrSkip(reason: "item-failed-waiting") {
                    self.flushPendingJamIfNeeded()
                    return
                }
                self.flushPendingJamIfNeeded()
                return
            }
            // First bytes arrived — clear slow-connection / first-byte watch.
            if !item.loadedTimeRanges.isEmpty {
                self.noteFirstByteArrived()
            }
            if self.itemIsSafeToStart(item) {
                self.itemReadyTimeout?.cancel()
                self.itemReadyCancellable = nil
                self.restorePlayerOutputVolume()
                let fullyBuffered = !item.isPlaybackBufferEmpty
                    && (item.isPlaybackLikelyToKeepUp
                        || self.bufferedAheadSeconds(item) >= 8)
                self.startPlaybackTransport(item: item, preferImmediate: fullyBuffered)
                self.flushPendingJamIfNeeded()
            }
        }
    }
    #endif

    /// Seconds buffered past the playhead. Outside the iOS-only block: the
    /// jam buffer gate uses it on tvOS too.
    private func bufferedAheadSeconds(_ item: AVPlayerItem) -> TimeInterval {
        let now = item.currentTime()
        guard now.isNumeric else { return 0 }
        let nowSec = CMTimeGetSeconds(now)
        return item.loadedTimeRanges
            .map(\.timeRangeValue)
            .compactMap { range -> TimeInterval? in
                guard range.start.isNumeric, range.duration.isNumeric else { return nil }
                let start = CMTimeGetSeconds(range.start)
                let end = start + CMTimeGetSeconds(range.duration)
                guard end > nowSec, start <= nowSec + 0.25 else { return nil }
                return end - nowSec
            }
            .max() ?? 0
    }

    /// Local files can start immediately; remote streams need a real buffer.
    private func itemIsSafeToStart(_ item: AVPlayerItem) -> Bool {
        if itemPlaysFromDisk(item) { return item.status != .failed }
        guard item.status == .readyToPlay else { return false }
        if item.isPlaybackBufferEmpty { return false }
        if item.isPlaybackLikelyToKeepUp { return true }
        let now = item.currentTime()
        guard now.isNumeric else { return false }
        let nowSec = CMTimeGetSeconds(now)
        let bufferedAhead = item.loadedTimeRanges
            .map(\.timeRangeValue)
            .compactMap { range -> TimeInterval? in
                guard range.start.isNumeric, range.duration.isNumeric else { return nil }
                let start = CMTimeGetSeconds(range.start)
                let end = start + CMTimeGetSeconds(range.duration)
                guard end > nowSec, start <= nowSec + 0.25 else { return nil }
                return end - nowSec
            }
            .max() ?? 0
        let minBuffer: TimeInterval
        if current?.song.needsSoloStream == true {
            minBuffer = 3.5
        } else {
            minBuffer = 1.75
        }
        return bufferedAhead >= minBuffer
    }

    #if os(tvOS)
    private func waitUntilItemReady(_ item: AVPlayerItem, onReady: @escaping () -> Void) {
        if item.status == .failed {
            retryCurrentAfterDecodeFailure()
            return
        }
        if itemIsSafeToStart(item) {
            onReady()
            return
        }
        itemReadyCancellable?.cancel()
        itemReadyTimeout?.cancel()
        itemReadyTimeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                self.itemReadyCancellable = nil
                if item.status == .failed {
                    if item === self.player.currentItem {
                        self.retryCurrentAfterDecodeFailure()
                    }
                } else {
                    onReady()
                }
            }
        }
        itemReadyCancellable = Publishers.Merge3(
            item.publisher(for: \.status).map { _ in () },
            item.publisher(for: \.isPlaybackLikelyToKeepUp).map { _ in () },
            item.publisher(for: \.loadedTimeRanges).map { _ in () }
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in
            guard let self else { return }
            if item.status == .failed {
                self.itemReadyTimeout?.cancel()
                self.itemReadyCancellable = nil
                if item === self.player.currentItem {
                    self.retryCurrentAfterDecodeFailure()
                }
                return
            }
            if self.itemIsSafeToStart(item) {
                self.itemReadyTimeout?.cancel()
                self.itemReadyCancellable = nil
                onReady()
            }
        }
    }

    private func retryCurrentAfterDecodeFailure() {
        guard let song = current?.song else { return }
        let queueItem = current
        Task { @MainActor in
            guard let url = try? await self.tvCache.fileURL(for: song) else { return }
            guard self.current?.id == queueItem?.id else { return }
            do {
                self.tvActivePlaybackItemID = nil
                try self.tvAudio.start(url: url)
                self.tvActivePlaybackItemID = queueItem?.id
                self.tvUsingAudioPlayer = true
                self.setPlaybackIntent(true)
            } catch {
                self.advanceAfterCurrentEnds(playImmediately: true)
            }
        }
    }
    #endif

    /// Song behind the current cover (in-queue history, else undone session).
    var artSwipePreviousSong: Song? {
        if let song = history.last?.song { return song }
        return sessionUndoStack.last?.currentSong
    }

    /// Song ahead of the current cover in Up Next.
    var artSwipeNextSong: Song? {
        peekUpcoming(limit: 1).first?.song
    }

    /// True when swipe-back can restore either history or a displaced queue.
    var canArtSwipePrevious: Bool {
        !history.isEmpty || !sessionUndoStack.isEmpty
    }

    var canArtSwipeNext: Bool {
        !peekUpcoming(limit: 1).isEmpty
    }

    private func pushSessionUndoIfNeeded() {
        guard let snap = makeSessionSnapshot() else { return }
        // Don't stack identical consecutive snapshots.
        if let last = sessionUndoStack.last,
           last.currentSong.id == snap.currentSong.id,
           last.resumeKey == snap.resumeKey,
           last.contextQueue.map(\.id) == snap.contextQueue.map(\.id) {
            return
        }
        sessionUndoStack.append(snap)
        if sessionUndoStack.count > maxSessionUndo {
            sessionUndoStack.removeFirst(sessionUndoStack.count - maxSessionUndo)
        }
    }

    @discardableResult
    private func restoreUndoneSession() -> Bool {
        guard let snap = sessionUndoStack.popLast() else { return false }
        restore(snap, seeking: true)
        return true
    }

    /// Copy only the slice that will be persisted. Connect publishes this
    /// snapshot on a timer; mapping a multi-thousand-song queue first and
    /// trimming after wasted a main-thread pass on every publish.
    private static func snapshotSongs(_ items: [QueueItem], limit: Int, tail: Bool) -> [Song] {
        guard items.count > limit else { return items.map(\.song) }
        let slice = tail ? items.suffix(limit) : items.prefix(limit)
        return slice.map(\.song)
    }

    private func makeSessionSnapshot() -> PlaybackSessionSnapshot? {
        guard let current, let context else { return nil }
        // Prefer the engine playhead during transitions; AV currentTime can lag.
        let playhead = isPlayerTransitioning ? elapsed : accurateElapsed()
        let songDuration = TimeInterval(current.song.duration ?? 0)
        let clamped: TimeInterval = {
            guard playhead.isFinite else { return 0 }
            guard songDuration > 1 else { return max(0, playhead) }
            return min(max(0, playhead), songDuration)
        }()
        var snap = PlaybackSessionSnapshot(
            resumeKey: context.resumeKey(fallbackSong: current.song),
            label: context.label,
            kind: context.kind,
            currentSong: current.song,
            elapsed: clamped,
            shuffleMode: shuffleMode.rawValue,
            repeatMode: {
                switch repeatMode {
                case .off: return "off"
                case .all: return "all"
                case .one: return "one"
                }
            }(),
            autoplayEnabled: autoplayEnabled,
            history: Self.snapshotSongs(history, limit: 40, tail: true),
            userQueue: Self.snapshotSongs(userQueue, limit: 50, tail: false),
            contextQueue: Self.snapshotSongs(contextQueue, limit: 120, tail: false),
            originalContextOrder: Self.snapshotSongs(originalContextOrder, limit: 120, tail: false),
            fullContextSongs: Array(fullContextSongs.prefix(160)),
            updatedAt: Date().timeIntervalSince1970
        )
        // Trim before returning so encode/copy work stays cheap on the hot path.
        snap.trimForPersistence()
        return snap
    }

    /// Snapshot for Drome Connect transfer / remote publish.
    func connectSnapshot() -> PlaybackSessionSnapshot? {
        makeSessionSnapshot()
    }

    /// Apply a Connect session from another device and optionally start playing.
    /// - Parameter force: Intentional takeControl / transfer — still waits out an
    ///   in-flight rebuild (nested `removeAllItems` crashes); applied right after.
    func applyConnectSnapshot(_ snap: PlaybackSessionSnapshot,
                              startPlaying: Bool,
                              recordPlay: Bool = true,
                              force: Bool = false) {
        // Applying a full restore tears down AVQueuePlayer. Never do that while
        // a local advance/rebuild/buffer-wait is in flight — that path crashes.
        if isPlayerTransitioning {
            if force {
                pendingConnectApply = (snap, startPlaying, recordPlay)
            }
            return
        }
        restore(snap, seeking: true, startPlaying: startPlaying, recordPlay: recordPlay)
    }

    func seek(to time: TimeInterval) {
        if jamBlocksUserTransport() { return }
        // Don't clamp scrubs into a partial buffered window — that made
        // "7s left" jumps snap back to ~30s left on streaming. Let AVPlayer
        // seek; it will buffer ahead. Stall-recovery also uses exact seeks.
        seek(to: time, clampToPartialSeekable: false)
    }

    /// Jump to an exact timestamp (lyric tap, chapter marker, etc.).
    func seekExact(to time: TimeInterval) {
        if jamBlocksUserTransport() { return }
        seek(to: time, clampToPartialSeekable: false)
    }

    /// - Parameter clampToPartialSeekable: Rare — only for callers that must
    ///   stay inside the current buffered window. User scrub / lyric taps /
    ///   stall-recovery use exact seeks so a short seekable range can't yank
    ///   the playhead back tens of seconds.
    private func seek(to time: TimeInterval, clampToPartialSeekable: Bool) {
        #if os(tvOS)
        if tvUsingAudioPlayer {
            let seconds = max(0, time)
            tvAudio.seek(to: seconds)
            setPlayhead(elapsed: seconds, duration: tvAudio.duration > 0 ? tvAudio.duration : duration)
            seekEpoch += 1
            markSeekApplied(epoch: seekEpoch)
            if wantsToPlay, !jamGateHolding { tvAudio.play() }
            pushNowPlayingInfo()
            return
        }
        #endif
        // Seeking abandons an in-flight overlap blend.
        endOverlapCrossfade()
        // Scrubbing back out of the end-of-song fade: bring the volume back
        // (the fade only ever writes it down).
        if !isInOutgoingCrossfadeWindow(at: time) {
            let full = min(1.0, currentReplayGainVolume()) * fadeInGain
            if player.volume < full - 0.01, player.volume > 0.001 {
                applyAudioFXVolume(animated: false)
            }
        }
        guard let item = player.currentItem else {
            setPlayhead(elapsed: max(0, time))
            pushNowPlayingInfo()
            return
        }

        let itemDuration = resolvedItemDuration(fallback: max(time, 0))

        // Seeking exactly to duration often stalls the item without advancing.
        let maxSeekable = max(0, itemDuration - 0.35)
        var seconds = min(max(0, time), maxSeekable)

        if clampToPartialSeekable,
           let range = item.seekableTimeRanges.last?.timeRangeValue {
            let start = range.start.seconds
            let end = CMTimeRangeGetEnd(range).seconds
            // Only clamp into a partial buffer when the seekable window clearly
            // does not cover the target. Clamping to an early estimate of "end"
            // is what made scrub-to-end land several seconds early.
            if start.isFinite, end.isFinite, end > start,
               !PlaybackResilience.seekableCovers(target: seconds, seekableEnd: end) {
                seconds = min(max(seconds, start), max(start, end - 0.35))
            }
        }

        let requested = seconds
        let target = CMTime(seconds: seconds, preferredTimescale: 600)
        seekEpoch += 1
        let epoch = seekEpoch
        broadcastSharePlayIfNeeded()
        // Optimistic playhead — lyrics / scrub UI jump now; AV catches up async.
        pendingSeekTarget = requested
        setPlayhead(elapsed: requested, duration: itemDuration > 0 ? itemDuration : nil)
        pushNowPlayingInfo()
        let shouldResume = player.timeControlStatus == .playing
            || player.rate > 0
            || isPlaying
            || wantsToPlay

        // HTTP streams on the phone need slack or the seek no-ops. Apple TV
        // playing a local file needs an exact seek — a 1s window plus another
        // seek (scrub) is what made HDMI audio fall apart (HLS-FASB).
        // Near the end, tighten slack so we don't land tens of seconds early.
        let slack: CMTime
        if itemPlaysFromDisk(item) {
            slack = .zero
        } else if itemDuration > 0, requested >= itemDuration - 12 {
            slack = CMTime(seconds: 0.25, preferredTimescale: 600)
        } else {
            slack = CMTime(seconds: 1.0, preferredTimescale: 600)
        }
        player.seek(to: target, toleranceBefore: slack, toleranceAfter: slack) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.seekEpoch == epoch else { return }
                let actual = self.player.currentTime().seconds
                // Prefer AV's landed time. Only keep the optimistic target when
                // currentTime is still the post-seek ~0 glitch — never when AV
                // landed somewhere else (that stuck the scrubber at "0 left").
                let nextElapsed: TimeInterval
                if actual.isFinite, actual >= 0,
                   !(requested > 2.0 && actual < 0.75) {
                    nextElapsed = actual
                } else {
                    nextElapsed = requested
                }
                self.setPlayhead(elapsed: nextElapsed, duration: self.liveItemDuration(self.player.currentItem))
                self.markSeekApplied(epoch: epoch)
                self.pushNowPlayingInfo()
                if finished, shouldResume {
                    self.activateAudioSession()
                    self.playCurrentWhenReady()
                }
            }
        }
    }

    /// Resume at `time` only once the new item can actually seek there.
    private func seekWhenSeekable(to time: TimeInterval, thenPlay: Bool) {
        #if os(tvOS)
        seek(to: time)
        if thenPlay { kickPlaybackIfNeeded() }
        return
        #else
        deferredRecoverySeekTask?.cancel()
        let target = max(0, time)
        setPlayhead(elapsed: target)
        lastObservedPlayhead = target
        lastPlayheadAdvanceAt = .distantPast

        if tryCommitRecoverySeek(to: target, thenPlay: thenPlay) { return }

        deferredRecoverySeekTask = Task { [weak self] in
            for _ in 0..<40 { // ~10s @ 250ms
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled else { return }
                let done = await MainActor.run {
                    self?.tryCommitRecoverySeek(to: target, thenPlay: thenPlay) ?? true
                }
                if done { return }
            }
            await MainActor.run {
                guard let self else { return }
                DromeDiagnostics.logPlayer(
                    "recovery seek timeout → force pos=\(Int(target))s")
                self.commitRecoverySeek(to: target, thenPlay: thenPlay)
            }
        }
        #endif
    }

    /// Returns true once a recovery seek has been issued (or is impossible).
    private func tryCommitRecoverySeek(to target: TimeInterval, thenPlay: Bool) -> Bool {
        guard let item = player.currentItem, item.status != .failed else { return false }
        if itemPlaysFromDisk(item) {
            commitRecoverySeek(to: target, thenPlay: thenPlay)
            return true
        }
        let seekableEnd = item.seekableTimeRanges.last.flatMap { range -> TimeInterval? in
            let end = CMTimeRangeGetEnd(range.timeRangeValue).seconds
            return end.isFinite ? end : nil
        }
        let durationReady = item.duration.seconds.isFinite && item.duration.seconds >= target - 1
        let covered = PlaybackResilience.seekableCovers(
            target: target, seekableEnd: seekableEnd)
        guard item.status == .readyToPlay else { return false }

        // Route format swaps (FLAC↔MP3) use estimateContentLength streams —
        // seek as soon as the item is ready so we never audibly restart at 0
        // while waiting for seekable ranges to catch up.
        if eagerFormatRebuildSeek {
            if covered || durationReady || item.isPlaybackLikelyToKeepUp || target <= 2 {
                commitRecoverySeek(to: target, thenPlay: thenPlay)
                return true
            }
            return false
        }

        // Stall recovery: wait until the buffered/seekable window reaches the
        // resume point. Seeking earlier clamps into a short window.
        if !covered, target > 2 { return false }
        guard covered || durationReady else { return false }
        commitRecoverySeek(to: target, thenPlay: thenPlay)
        return true
    }

    private func commitRecoverySeek(to target: TimeInterval, thenPlay: Bool) {
        eagerFormatRebuildSeek = false
        pendingRecoveryResumeAt = nil
        seek(to: target, clampToPartialSeekable: false)
        if thenPlay {
            activateAudioSession()
            playCurrentWhenReady()
        }
    }

    /// Sticky playhead for stall recovery — never trust a mid-track AV zero.
    private func recoveryElapsed() -> TimeInterval {
        PlaybackResilience.recoveryElapsed(
            accurate: accurateElapsed(),
            published: elapsed,
            pendingResume: pendingRecoveryResumeAt)
    }

    /// True while a mid-track rebuild is waiting to seek back to the stall point.
    private var isAwaitingRecoverySeek: Bool {
        guard let pending = pendingRecoveryResumeAt, pending > 0.5 else { return false }
        return deferredRecoverySeekTask != nil || deferRebuildPlayback
    }

    /// True while an AVPlayer seek is outstanding (scrub, lyric tap, etc.).
    var isSeekInFlight: Bool { seekEpoch != appliedSeekEpoch }

    /// Records a finished seek for karaoke (settle window + settled token).
    private func markSeekApplied(epoch: Int) {
        appliedSeekEpoch = epoch
        lastSeekAppliedAt = CACurrentMediaTime()
        pendingSeekTarget = nil
        seekSettledToken &+= 1
    }

    /// High-resolution playhead for karaoke / scrubber UIs. Prefer this over
    /// the throttled `elapsed` publish when you need frame-smooth updates.
    func accurateElapsed() -> TimeInterval {
        if let anchor = remotePlayheadAnchor {
            if anchor.playing {
                return max(0, anchor.elapsed + Date().timeIntervalSince(anchor.at))
            }
            return max(0, anchor.elapsed)
        }
        #if os(tvOS)
        if tvUsingAudioPlayer {
            return tvAudio.currentTime
        }
        #endif
        let seconds = player.currentTime().seconds
        guard seconds.isFinite, seconds >= 0 else { return elapsed }
        return seconds
    }

    /// Playhead for lyric highlight / auto-scroll.
    ///
    /// Reads `AVPlayer.currentTime()` (via `accurateElapsed`) on every lyrics
    /// display tick (~60 Hz). That value is the item timebase’s presentation
    /// clock — not the 0.5 s UI `timeObserver`, and not `PlaybackClock`’s
    /// wall-clock interpolator (which soft-ignores up to 450 ms of AV drift
    /// and would make karaoke feel sluggish).
    ///
    /// Aura measured AirPods Pro 2 and found `currentTime` already includes
    /// Bluetooth / AirPlay route delay, so we do **not** subtract
    /// `AVAudioSession.outputLatency`. Callers add only the listener’s nudge.
    ///
    /// Encoder priming: for properly tagged local files AVPlayer accounts for
    /// MP3/AAC encoder delay inside `currentTime`. Navidrome MP3 *transcodes*
    /// can still disagree with the LRCLIB master — that is a stamp/offset
    /// problem (companion align), not a client clock skew. Growing mid-song
    /// drift would mean a rate/duration mismatch; we have not observed that
    /// when stamps match the file.
    ///
    /// During a seek, `AVPlayer.currentTime()` often still reports the pre-seek
    /// position — prefer the published target until the player catches up.
    /// Otherwise use `currentTime` every frame (`KaraokeResume`); do not stick
    /// to the 0.5 Hz UI observer after foreground resume.
    func karaokeElapsed() -> TimeInterval {
        KaraokeResume.chooseElapsed(
            accurate: accurateElapsed(),
            published: elapsed,
            seekInFlight: isSeekInFlight,
            rebuilding: isRebuilding,
            sinceSeekApplied: CACurrentMediaTime() - lastSeekAppliedAt,
            seekTarget: pendingSeekTarget)
    }

    /// Drive mini / now-playing playhead from another Connect device's session.
    func mirrorRemotePlayhead(elapsed: TimeInterval, duration: TimeInterval, isPlaying: Bool) {
        let safeElapsed = elapsed.isFinite ? max(0, elapsed) : 0
        let safeDuration = duration.isFinite && duration > 0 ? duration : 0
        remotePlayheadAnchor = (safeElapsed, Date(), isPlaying)
        setPlayhead(
            elapsed: safeElapsed,
            duration: safeDuration > 0 ? safeDuration : nil,
            resetDuration: true)
    }

    func clearRemotePlayheadMirror() {
        remotePlayheadAnchor = nil
    }

    private func runLocalPlayback(_ action: @escaping () -> Void) {
        if let gate = localPlaybackGate {
            _ = gate(action)
        } else {
            action()
        }
    }

    /// - Parameter resetDuration: New track / remote adopt — drop the previous
    ///   song's length before reconciling, otherwise grow-only logic would keep
    ///   a longer prior duration on a shorter next track.
    private func setPlayhead(
        elapsed: TimeInterval,
        duration newDuration: TimeInterval? = nil,
        resetDuration: Bool = false
    ) {
        let safeElapsed = elapsed.isFinite ? max(0, elapsed) : 0
        self.elapsed = safeElapsed
        if resetDuration {
            duration = 0
        }
        let metadata = TimeInterval(current?.song.duration ?? 0)
        let reported: TimeInterval? = {
            if let newDuration, newDuration.isFinite, newDuration > 0 { return newDuration }
            return nil
        }()
        // Grow-only reconcile so short library tags / VBR estimates can't pin
        // the scrubber at "0 left" while the file is still playing.
        duration = PlaybackResilience.reconciledDuration(
            metadata: metadata,
            reported: reported,
            elapsed: safeElapsed,
            current: duration)
        clock.set(elapsed: safeElapsed, duration: duration, playing: isPlaying)
    }

    /// Resolved length for seek clamps and UI — never shorter than the live playhead.
    private func resolvedItemDuration(fallback: TimeInterval = 0) -> TimeInterval {
        PlaybackResilience.reconciledDuration(
            metadata: TimeInterval(current?.song.duration ?? 0),
            reported: liveItemDuration(player.currentItem),
            elapsed: max(elapsed, accurateElapsed()),
            current: duration > 0 ? duration : fallback)
    }

    /// After playback has started, refine duration so the scrubber matches the
    /// real file. Precise probes stay off the tap-to-play path (FLAC cost).
    private func refineDurationMatchingSong(for item: AVPlayerItem, song: Song) {
        durationRefineTask?.cancel()
        durationObservation?.cancel()
        durationObservation = nil
        let songID = song.id

        durationObservation = item.publisher(for: \.duration)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] cmDuration in
                guard let self, self.current?.song.id == songID else { return }
                // A transcode still downloading was given an estimated size,
                // so AVPlayer's duration runs long — keep the library length.
                guard !self.isEstimatedLengthItem(item) else { return }
                let seconds = CMTimeGetSeconds(cmDuration)
                guard seconds.isFinite, seconds > 0 else { return }
                self.setPlayhead(elapsed: self.elapsed, duration: seconds)
            }

        guard let urlAsset = item.asset as? AVURLAsset, itemPlaysFromDisk(item) else { return }
        durationRefineTask = Task { @MainActor [weak self, weak item] in
            guard let self else { return }
            // Brief yield so decode/start wins over the duration probe.
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, self.current?.song.id == songID else { return }
            guard let cmDuration = try? await urlAsset.load(.duration) else { return }
            guard !self.isEstimatedLengthItem(item) else { return }
            let seconds = CMTimeGetSeconds(cmDuration)
            guard seconds.isFinite, seconds > 0 else { return }
            self.setPlayhead(elapsed: self.elapsed, duration: seconds)
        }
    }

    func cycleShuffleMode() {
        switch shuffleMode {
        case .off: shuffleMode = .smart
        case .smart: shuffleMode = .random
        case .random: shuffleMode = .off
        }
    }

    func cycleRepeatMode() {
        switch repeatMode {
        case .off: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .off
        }
    }

    // MARK: - Public API: queue editing

    func playNext(_ song: Song) {
        playNext([song])
    }

    /// Insert songs at the front of the user queue (first song plays soonest).
    func playNext(_ songs: [Song]) {
        guard !songs.isEmpty else { return }
        ratings.ingest(songs)
        let items = songs.map { QueueItem(song: $0) }
        if current == nil {
            runLocalPlayback { [self] in
                userQueue.insert(contentsOf: items, at: 0)
                let item = userQueue.removeFirst()
                setCurrent(item, startPlaying: true, allowLowRated: true)
                resyncUpcomingWindow()
            }
            return
        }
        userQueue.insert(contentsOf: items, at: 0)
        resyncUpcomingWindow()
    }

    func addToQueue(_ song: Song) {
        addToQueue([song])
    }

    /// Append songs to the end of the user queue.
    func addToQueue(_ songs: [Song]) {
        guard !songs.isEmpty else { return }
        ratings.ingest(songs)
        let items = songs.map { QueueItem(song: $0) }
        if current == nil {
            runLocalPlayback { [self] in
                userQueue.append(contentsOf: items)
                let item = userQueue.removeFirst()
                setCurrent(item, startPlaying: true, allowLowRated: true)
                resyncUpcomingWindow()
            }
            return
        }
        userQueue.append(contentsOf: items)
        resyncUpcomingWindow()
    }

    func jump(to item: QueueItem) {
        if jamBlocksUserTransport() { return }
        guard item.id != current?.id else { return }
        runLocalPlayback { [self] in
            if let current {
                history.append(current)
            }
            // Everything before the tapped item in play order is skipped.
            if let idx = userQueue.firstIndex(where: { $0.id == item.id }) {
                userQueue.removeSubrange(0...idx)
            } else if let idx = contextQueue.firstIndex(where: { $0.id == item.id }) {
                userQueue.removeAll()
                contextQueue.removeSubrange(0...idx)
            }
            // User tapped a specific queue row — play it even if low-rated.
            handPickedItemID = item.id
            setCurrent(item, startPlaying: true, allowLowRated: true)
            ensureAutoplayBuffer()
        }
    }

    func moveUserQueueItems(from source: IndexSet, to destination: Int) {
        if jamBlocksUserTransport() { return }
        userQueue.move(fromOffsets: source, toOffset: destination)
        resyncUpcomingWindow()
    }

    func moveContextQueueItems(from source: IndexSet, to destination: Int) {
        if jamBlocksUserTransport() { return }
        contextQueue.move(fromOffsets: source, toOffset: destination)
        resyncUpcomingWindow()
    }

    /// Drag-handle reorder: place `id` immediately before `destID`.
    func moveQueueItem(id: UUID, before destID: UUID) {
        if jamBlocksUserTransport() { return }
        guard id != destID else { return }
        let dragged: QueueItem
        if let i = userQueue.firstIndex(where: { $0.id == id }) {
            dragged = userQueue.remove(at: i)
        } else if let i = contextQueue.firstIndex(where: { $0.id == id }) {
            dragged = contextQueue.remove(at: i)
        } else {
            return
        }
        if let j = userQueue.firstIndex(where: { $0.id == destID }) {
            userQueue.insert(dragged, at: j)
        } else if let j = contextQueue.firstIndex(where: { $0.id == destID }) {
            contextQueue.insert(dragged, at: j)
        } else {
            userQueue.append(dragged)
        }
        resyncUpcomingWindow()
    }

    /// Live handle drag within one queue section.
    func moveQueueItem(id: UUID, toIndex dest: Int, inUserQueue: Bool) {
        if jamBlocksUserTransport() { return }
        if inUserQueue {
            Self.reposition(&userQueue, id: id, toIndex: dest)
        } else {
            Self.reposition(&contextQueue, id: id, toIndex: dest)
        }
        resyncUpcomingWindow()
    }

    private static func reposition(_ items: inout [QueueItem], id: UUID, toIndex dest: Int) {
        guard let from = items.firstIndex(where: { $0.id == id }) else { return }
        let dest = min(max(dest, 0), items.count - 1)
        guard from != dest else { return }
        let item = items.remove(at: from)
        items.insert(item, at: min(dest, items.count))
    }

    func removeUserQueueItems(at offsets: IndexSet) {
        if jamBlocksUserTransport() { return }
        userQueue.remove(atOffsets: offsets)
        resyncUpcomingWindow()
    }

    func removeContextQueueItems(at offsets: IndexSet) {
        if jamBlocksUserTransport() { return }
        contextQueue.remove(atOffsets: offsets)
        resyncUpcomingWindow()
    }

    func removeFromQueue(_ item: QueueItem) {
        if jamBlocksUserTransport() { return }
        if let idx = userQueue.firstIndex(where: { $0.id == item.id }) {
            userQueue.remove(at: idx)
            resyncUpcomingWindow()
            return
        }
        if let idx = contextQueue.firstIndex(where: { $0.id == item.id }) {
            contextQueue.remove(at: idx)
            resyncUpcomingWindow()
        }
    }

    func clearQueue() {
        if jamBlocksUserTransport() { return }
        userQueue.removeAll()
        contextQueue.removeAll()
        resyncUpcomingWindow()
    }

    // MARK: - Player window management

    /// - Parameter allowLowRated: When true (direct user selection), never
    ///   auto-skip 1–2★ tracks. Skip only applies to programmatic advancement.
    /// - Parameter recordPlay: When false (cold-start restore), skip scrobble /
    ///   recent-play writes until the user actually presses play.
    private func setCurrent(_ item: QueueItem,
                            startPlaying: Bool,
                            allowLowRated: Bool = false,
                            recordPlay: Bool = true) {
        var playItem = item
        // Collapse a streak of low-rated skips into ONE rebuild — chaining
        // async next() → removeAllItems was a common end-of-song crash.
        if !allowLowRated {
            var guardCount = 0
            while shouldSkipLowRated(playItem.song),
                  let upNext = peekUpcoming(limit: 1).first,
                  guardCount < 40 {
                history.append(playItem)
                scrobbleSubmission(playItem.song)
                consumeFromQueues(upNext)
                playItem = upNext
                guardCount += 1
            }
        }

        current = playItem
        setPlayhead(
            elapsed: 0,
            duration: TimeInterval(playItem.song.duration ?? 0),
            resetDuration: true)
        bufferProgress = 0
        isBuffering = startPlaying
        // Explicit track choice supersedes coalesced Next / natural-end advances
        // queued while a prior rebuild was stuck — otherwise finishRebuildSideEffects
        // would skip the song the user just tapped (gloria Daily Mix report).
        pendingNextCount = 0
        pendingAdvanceAfterRebuild = false
        // Drop route/base-URL rebuilds coalesced during cold-start restore —
        // otherwise gloria's rebuild "done" immediately tears down again for a
        // stale pendingNetworkRebuild and never kicks play.
        pendingAirPlayRebuild = false
        pendingNetworkRebuild = false
        pendingBluetoothRebuild = false
        pendingSingAlongRebuild = false
        // Fresh track starts at 0:00 — don't inherit a mid-track format-rebuild defer.
        deferRebuildPlayback = false
        eagerFormatRebuildSeek = false
        #if !os(tvOS)
        clearStallRecoveryState(resetForcedResilient: true)
        firstBufferLadderAttempt = 0
        forcedStreamBitRate = nil
        isSlowConnection = false
        successorTask?.cancel()
        successorTask = nil
        #endif
        // Align sticky compressed flag with the route for the *new* track so a
        // leftover stallForced MP3 flag can't trigger a mid-song FLAC rebuild.
        lastCellularCompressed = prefersCompressedStream
        DromeDiagnostics.logPlayer(
            "setCurrent \(playItem.song.id) «\(playItem.song.title)» play=\(startPlaying) \(diagnosticStateLine())")
        if startPlaying {
            AudioFocus.shared.claim(.music)
            onWillStartPlayback?()
            resumeAfterInterruption = false
            audioSessionInterrupted = false
        }
        // Play first — session pin / artwork / scrobble used to run before
        // rebuild and added noticeable delay on downloaded taps.
        rebuildWindow(startPlaying: startPlaying)
        #if !os(tvOS)
        // Saved-file playback reconnects on its own; the first-byte ladder is
        // only for direct server streams (AirPlay / fallback).
        if startPlaying, usesDirectServerStream(for: playItem.song) {
            armFirstByteWatch()
        }
        #endif
        applyAudioFXVolume(animated: false)
        // Pin playhead at 0 after insert so a crash mid-rebuild doesn't restore
        // the next song at the previous playhead (~⅓).
        persistSessionNow(force: true)
        loadArtwork(for: playItem.song)
        if recordPlay {
            scrobbleNowPlaying(playItem.song)
            onTrackStarted?(playItem.song)
        }
        ensureAutoplayBuffer()
        persistSessionSoon()
        broadcastSharePlayIfNeeded()
    }

    private var isAirPlayRouteActive: Bool {
        #if os(tvOS)
        // Apple TV cannot decode FLAC over HDMI (FigFilePlayer -12864), including
        // local files. Never treat the TV output as an AirPlay transcode trigger
        // for the iPhone player, but also never feed it lossless originals.
        return false
        #else
        AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            $0.portType == .airPlay
        }
        #endif
    }

    /// Bluetooth A2DP / HFP / LE headphones and car audio.
    private var isBluetoothRouteActive: Bool {
        #if os(tvOS)
        return false
        #else
        let types: Set<AVAudioSession.Port> = [
            .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .carAudio,
        ]
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            types.contains($0.portType)
        }
        #endif
    }

    private static var routeSummary: String {
        AVAudioSession.sharedInstance().currentRoute.outputs
            .map { "\($0.portType.rawValue):\($0.portName)" }
            .joined(separator: ",")
    }

    private static var currentOutputPorts: [String] {
        AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue)
    }

    /// An interruption that began on headphones must not end on the phone
    /// speaker: the AirPods left while we were paused, so stay paused.
    private func headphonesLeftDuringInterruption() -> Bool {
        #if os(iOS)
        return PlaybackResilience.shouldPauseWhenRouteLost(
            previousOutputs: interruptedOutputs,
            currentOutputs: Self.currentOutputPorts)
        #else
        return false
        #endif
    }

    private var activeCallPresent: Bool {
        #if os(iOS)
        return callObserver.calls.contains { !$0.hasEnded }
        #else
        return false
        #endif
    }

    /// Another app (YouTube…) held the audio long enough that starting again
    /// when it lets go would be a surprise. Stay paused until the user plays.
    private func anotherAppTookOver(endedOnScreen: Bool) -> Bool {
        #if os(iOS)
        guard let began = interruptionBeganAt else { return false }
        return !PlaybackResilience.shouldResumeAfterInterruption(
            duration: Date().timeIntervalSince(began),
            involvedCall: interruptionInvolvedCall || activeCallPresent,
            appActive: endedOnScreen,
            routeDisconnected: interruptionRouteDisconnected)
        #else
        return false
        #endif
    }

    /// Prefs + network say "fetch a smaller MP3 transcode": cellular only, or
    /// a remote (non-LAN) host with resilient streaming on.
    private var prefersCompressedStream: Bool {
        #if os(tvOS)
        return false
        #else
        // Dual-stack phones often report cellular even on Wi‑Fi — only
        // compress when there's no Wi‑Fi/Ethernet path.
        if PlaybackPreferences.compressOnCellular, ConnectivityMonitor.lastIsCellularOnly {
            return true
        }
        // Use the *active* base URL (home LAN after reachability), not the
        // away serverURL — otherwise LAN home streaming still got MP3.
        if PlaybackPreferences.resilientRemoteStreaming,
           !PlaybackPreferences.isLocalNetworkHost(activeStreamHost) {
            return true
        }
        return false
        #endif
    }

    /// Direct server streams only (AirPlay / loader fallback): stall
    /// recovery also forces MP3 for the rest of a track so a rebuild doesn't
    /// reattach the same dying HTTP pipe.
    private var shouldUseResilientStream: Bool {
        #if os(tvOS)
        return false
        #else
        return stallForcedResilient || prefersCompressedStream
        #endif
    }

    /// Host we're actually talking to right now (home LAN when preferred).
    private var activeStreamHost: String? {
        client.baseURL.host ?? client.account.homeURL?.host ?? client.account.serverURL.host
    }

    /// Where a song's bytes come from.
    private enum PlaybackSource {
        /// A file, a preview / karaoke URL, or a direct server stream.
        case url(URL)
        #if !os(tvOS)
        /// Saved to disk by `trackLoader` as it downloads; AVPlayer reads there.
        case loader(TrackSource)
        #endif
    }

    private func makePlayerItem(for song: Song) -> AVPlayerItem? {
        guard let source = playbackSource(for: song) else { return nil }
        return makePlayerItem(for: song, source: source)
    }

    private func playbackSource(for song: Song) -> PlaybackSource? {
        // Deezer (etc.) 30s preview — never go through Navidrome stream.
        if let preview = song.preview?.trimmingCharacters(in: .whitespacesAndNewlines),
           !preview.isEmpty,
           let url = URL(string: preview) {
            return .url(url)
        }
        // Karaoke on and the instrumental is ready: it beats downloads,
        // caches and route formats (it's a small AAC file either way).
        if let singAlong = singAlongURL(for: song) {
            return .url(singAlong)
        }
        #if os(tvOS)
        return tvHTTPStreamURL(for: song).map(PlaybackSource.url)
        #else
        let airPlay = isAirPlayRouteActive
        // Local files decode on-device. AirPlay gets a server MP3 the
        // receiver can fetch itself (it can't take local FLAC / our loader).
        if !airPlay, let local = downloads.localURL(songId: song.id) {
            return .url(local)
        }
        if airPlay {
            return client.streamURL(songId: song.id, compatibleWithAirPlay: true)
                .map(PlaybackSource.url)
        }
        // Everything else downloads to disk first and plays from there.
        if let track = loaderSource(for: song) {
            return .loader(track)
        }
        // Loader unavailable (disk trouble): stream directly like before.
        switch jamBitrateDecision() {
        case .kilobits(let kbps):
            return client.streamURL(
                songId: song.id,
                format: "mp3",
                maxBitRate: forcedStreamBitRate ?? kbps,
                estimateContentLength: true)
                .map(PlaybackSource.url)
        case .original:
            if forcedStreamBitRate == nil {
                return client.streamURL(
                    songId: song.id,
                    format: "raw",
                    maxBitRate: nil,
                    estimateContentLength: true)
                    .map(PlaybackSource.url)
            }
            return client.streamURL(
                songId: song.id,
                format: "mp3",
                maxBitRate: forcedStreamBitRate,
                estimateContentLength: true)
                .map(PlaybackSource.url)
        case .inherit:
            break
        }
        if shouldUseResilientStream {
            return client.streamURL(
                songId: song.id,
                format: "mp3",
                maxBitRate: forcedStreamBitRate ?? resilientMaxBitRate,
                estimateContentLength: true)
                .map(PlaybackSource.url)
        }
        return client.streamURL(songId: song.id, compatibleWithAirPlay: false)
            .map(PlaybackSource.url)
        #endif
    }

    #if !os(tvOS)
    /// Which copy of `song` the loader fetches. A finished copy already on
    /// the phone wins; a mid-song rebuild keeps the copy it was reading;
    /// otherwise the original, or an MP3 transcode when prefs / network want
    /// small files or iOS can't decode the original (Ogg, Opus, WMA…).
    private func loaderSource(for song: Song) -> TrackSource? {
        guard trackLoader.isUsable, !song.isPreview else { return nil }
        switch jamBitrateDecision() {
        case .kilobits(let kbps):
            let rate = forcedStreamBitRate ?? kbps
            return loaderSource(for: song, variant: "mp3-\(rate)")
        case .original:
            if let forced = forcedStreamBitRate {
                return loaderSource(for: song, variant: "mp3-\(forced)")
            }
            return loaderSource(for: song, variant: TrackStreamLoader.rawVariant)
        case .inherit:
            break
        }
        let forceTranscode = loaderForceTranscode.contains(song.id)
        if let bound = currentLoaderBinding, let current,
           current.id == bound.itemID, current.song.id == song.id,
           !(forceTranscode && bound.variant == TrackStreamLoader.rawVariant) {
            return loaderSource(for: song, variant: bound.variant)
        }
        let native = !forceTranscode
            && TrackLoaderMath.playsNatively(suffix: song.suffix, contentType: song.contentType)
        let compressed = prefersCompressedStream
        let saved = trackLoader.completeVariants(songID: song.id)
        if native, saved.contains(TrackStreamLoader.rawVariant) {
            return loaderSource(for: song, variant: TrackStreamLoader.rawVariant)
        }
        if compressed || !native,
           let mp3 = saved.first(where: { $0 != TrackStreamLoader.rawVariant }) {
            return loaderSource(for: song, variant: mp3)
        }
        if native, !compressed {
            return loaderSource(for: song, variant: TrackStreamLoader.rawVariant)
        }
        let kbps = compressed ? adaptiveBitRate(resilientMaxBitRate) : 320
        return loaderSource(for: song, variant: "mp3-\(kbps)")
    }

    /// A fresh source (current server address + auth) for one variant.
    private func loaderSource(for song: Song, variant: String) -> TrackSource? {
        let url: URL?
        if variant == TrackStreamLoader.rawVariant {
            url = client.streamURL(songId: song.id, format: "raw", maxBitRate: nil,
                                   estimateContentLength: true)
        } else {
            let kbps = variant.split(separator: "-").last.flatMap { Int($0) } ?? resilientMaxBitRate
            url = client.streamURL(songId: song.id, format: "mp3", maxBitRate: kbps,
                                   estimateContentLength: true)
        }
        guard let url else { return nil }
        return TrackSource(
            songID: song.id,
            variant: variant,
            remoteURL: url,
            durationSeconds: song.duration.map(Double.init),
            suffixHint: variant == TrackStreamLoader.rawVariant ? song.suffix : "mp3")
    }

    /// One step down when recent downloads barely keep up with playback.
    private func adaptiveBitRate(_ base: Int) -> Int {
        guard let rate = trackLoader.recentBytesPerSecond, rate > 0, base > 128 else { return base }
        let realtime = Double(base) * 125 // bytes/s the song plays at
        return rate < realtime * 1.5 ? 128 : base
    }

    /// Cache key when `item` reads through the track loader.
    private func loaderKey(of item: AVPlayerItem?) -> String? {
        TrackStreamLoader.key(fromAssetURL: (item?.asset as? AVURLAsset)?.url)
    }

    private func isLoaderItem(_ item: AVPlayerItem?) -> Bool {
        loaderKey(of: item) != nil
    }

    /// The song will stream straight from the server (AirPlay / fallback).
    private func usesDirectServerStream(for song: Song) -> Bool {
        guard !song.isPreview, case .url(let url)? = playbackSource(for: song) else { return false }
        return !url.isFileURL && !Self.isSingAlongURL(url)
    }
    #endif

    /// Every byte is already on the phone: a downloaded file, or a loader
    /// song that finished saving. Starts and seeks need no network.
    private func itemPlaysFromDisk(_ item: AVPlayerItem?) -> Bool {
        guard let url = (item?.asset as? AVURLAsset)?.url else { return false }
        if url.isFileURL { return true }
        #if !os(tvOS)
        if let key = TrackStreamLoader.key(fromAssetURL: url) {
            return trackLoader.isComplete(key: key)
        }
        #endif
        return false
    }

    /// AVPlayer's own duration, unless it came from a transcode length
    /// estimate (then it's a few seconds long — the library length is right).
    private func liveItemDuration(_ item: AVPlayerItem?) -> TimeInterval? {
        guard let item, !isEstimatedLengthItem(item) else { return nil }
        let seconds = item.duration.seconds
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    /// AVPlayer was told an estimated size for this item (live transcode).
    private func isEstimatedLengthItem(_ item: AVPlayerItem?) -> Bool {
        #if os(tvOS)
        return false
        #else
        return trackLoader.assetUsesEstimatedLength((item?.asset as? AVURLAsset)?.url)
        #endif
    }

    // MARK: - Karaoke (sing-along instrumentals)

    /// The instrumental to play for `song`, if karaoke has one ready and it
    /// hasn't failed. SharePlay keeps the normal track so everyone hears the same.
    private func singAlongURL(for song: Song) -> URL? {
        guard !sharePlayActive, !singAlongAbandoned.contains(song.id) else { return nil }
        return singAlongSources[song.id]
    }

    static func isSingAlongURL(_ url: URL) -> Bool {
        !url.isFileURL && url.path.contains("/singalong/") && url.path.hasSuffix("/audio.m4a")
    }

    private var isPlayingSingAlong: Bool {
        playingSingAlongKey != nil
    }

    /// Which song and vocal level a karaoke URL plays ("<id>/audio.m4a?vocals=20"),
    /// ignoring the auth query items that change per request. Nil otherwise.
    static func singAlongKey(_ url: URL?) -> String? {
        guard let url, isSingAlongURL(url) else { return nil }
        let vocals = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "vocals" })?.value ?? "0"
        return "\(url.path)?vocals=\(vocals)"
    }

    /// Key of the instrumental the player is on — only if it's the current
    /// song's (a stale item from the previous song doesn't count).
    private var playingSingAlongKey: String? {
        guard let song = current?.song,
              let key = Self.singAlongKey((player.currentItem?.asset as? AVURLAsset)?.url),
              key.contains("/singalong/\(song.id)/") else { return nil }
        return key
    }

    /// Point `songID` at an instrumental (or back to normal with nil). When
    /// it's the playing song, swap now and resume at the same spot.
    func setSingAlongSource(_ url: URL?, for songID: String) {
        singAlongSources[songID] = url
        if url == nil { singAlongAbandoned.remove(songID) }
        // Compare against what's actually playing, not the old value: a
        // source set ahead of time doesn't change an item already queued.
        guard current?.song.id == songID else { return }
        reconcileSingAlongSource()
    }

    /// Try the instrumental again after `abandonSingAlongIfNeeded` gave up on
    /// it — what turning karaoke off and on did by hand. Swaps back at the
    /// same spot if it's the playing song.
    func retrySingAlong(_ url: URL, for songID: String) {
        singAlongAbandoned.remove(songID)
        singAlongSources[songID] = url
        guard current?.song.id == songID else { return }
        reconcileSingAlongSource()
    }

    /// Karaoke off: every song back to its normal source, except `keeping`
    /// (the playing song may finish on the companion's original — see
    /// `SingAlongController.turnOff`).
    func clearSingAlongSources(keeping songID: String? = nil) {
        let kept = songID.flatMap { id in singAlongSources[id].map { (id, $0) } }
        singAlongSources.removeAll()
        singAlongAbandoned.removeAll()
        if let (id, url) = kept { singAlongSources[id] = url }
        reconcileSingAlongSource()
    }

    /// Swap the playing item if it isn't the source karaoke wants. While a
    /// rebuild or its quiet period is running, check again once it's over —
    /// a pending format rebuild is only flushed when a rebuild *finishes*, so
    /// a quick on→off inside the quiet window would otherwise never apply.
    private func reconcileSingAlongSource(attempt: Int = 0) {
        singAlongSwapTask?.cancel()
        singAlongSwapTask = nil
        guard let song = current?.song else { return }
        #if os(tvOS)
        let quietLeft: TimeInterval = 0
        #else
        let quietLeft = recoveryQuietUntil.timeIntervalSinceNow
        #endif
        // Mid-rebuild there's no settled item to compare against (the new
        // song's item may already be the right one, just not inserted yet),
        // so look again once the player is idle rather than queue a swap.
        let settling = isPlayerTransitioning || player.currentItem == nil || quietLeft > 0
        if settling, attempt < 20 {
            let songID = song.id
            let wait = min(max(quietLeft + 0.1, 0.25), 4)
            singAlongSwapTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(wait))
                guard let self, !Task.isCancelled, self.current?.song.id == songID else { return }
                self.reconcileSingAlongSource(attempt: attempt + 1)
            }
            return
        }
        guard player.currentItem != nil else { return }
        let wanted = Self.singAlongKey(singAlongURL(for: song))
        guard wanted != playingSingAlongKey else { return }
        DromeDiagnostics.logPlayer(
            "karaoke \(wanted.map { "→ \($0.split(separator: "?").last ?? "")" } ?? "off") → swap source")
        scheduleStreamFormatRebuild(pending: \.pendingSingAlongRebuild)
    }

    #if !os(tvOS)
    /// A rebuild is about to happen while the instrumental plays. Retry it
    /// once for a plain stall; otherwise (or the second time) go back to the
    /// normal track — the MP3/no-EQ ladder can't fix a companion file.
    /// Returns true when it abandoned karaoke for this song.
    @discardableResult
    private func abandonSingAlongIfNeeded(reason: String) -> Bool {
        guard let song = current?.song, isPlayingSingAlong,
              singAlongURL(for: song) != nil,
              PlaybackResilience.shouldAbandonSingAlong(
                reason: reason,
                rebuildsSoFar: stallRebuildCountForTrack,
                awaitingFirstByte: awaitingFirstByte)
        else { return false }
        singAlongAbandoned.insert(song.id)
        DromeDiagnostics.logIncident("karaoke:\(reason) → normal track", player: self)
        NotificationCenter.default.post(
            name: .dromeSingAlongAbandoned, object: self,
            userInfo: ["songID": song.id, "reason": reason])
        return true
    }
    #endif

    /// 192 kbps on Funnel/remote hosts; 256 on cellular against LAN.
    private var resilientMaxBitRate: Int {
        PlaybackPreferences.preferredMaxBitRate(serverHost: activeStreamHost)
    }

    private var remoteAwareCoverSize: Int {
        PlaybackPreferences.clampedCoverSize(1200, serverHost: activeStreamHost)
    }

    #if os(tvOS)
    private func tvHTTPStreamURL(for song: Song) -> URL? {
        switch jamBitrateDecision() {
        case .kilobits(let kbps):
            return client.streamURL(songId: song.id, format: "mp3", maxBitRate: kbps,
                                    estimateContentLength: true)
        case .original:
            return client.streamURL(songId: song.id, format: "raw", maxBitRate: nil,
                                    estimateContentLength: true)
                ?? client.downloadURL(songId: song.id)
        case .inherit:
            break
        }
        let suffix = (song.suffix ?? "").lowercased()
        let type = (song.contentType ?? "").lowercased()
        if suffix == "mp3" || type.contains("mpeg") {
            return client.streamURL(songId: song.id, format: "raw", maxBitRate: nil,
                                    estimateContentLength: true)
                ?? client.downloadURL(songId: song.id)
        }
        return client.streamURL(songId: song.id, format: "mp3", maxBitRate: 320,
                                estimateContentLength: true)
    }
    #endif

    private func makePlayerItem(for song: Song, source: PlaybackSource) -> AVPlayerItem {
        let item: AVPlayerItem
        switch source {
        case .url(let url):
            // Never force precise duration on the hot path — library metadata
            // is good enough for UI, and probing FLAC delayed every tap.
            item = AVPlayerItem(asset: AVURLAsset(url: url, options: [
                AVURLAssetPreferPreciseDurationAndTimingKey: false,
            ]))
            configureDirectBuffering(item, song: song, isFile: url.isFileURL)
        #if !os(tvOS)
        case .loader(let track):
            item = AVPlayerItem(asset: trackLoader.makeAsset(for: track))
            // Saved: no artificial read-ahead wait. Still downloading: the
            // loader keeps fetching to disk on its own; AVPlayer reads ahead.
            item.preferredForwardBufferDuration = trackLoader.isComplete(key: track.key) ? 0 : 30
            item.canUseNetworkResourcesForLiveStreamingWhilePaused = false
        #endif
        }
        item.preferredPeakBitRate = 0
        // EQ mix attached via attachEqualizer(to:) before insert (async tracks).
        return item
    }

    /// Buffering for a file or a stream AVPlayer fetches itself.
    private func configureDirectBuffering(_ item: AVPlayerItem, song: Song, isFile: Bool) {
        if isFile {
            // Every byte is on the phone: no artificial forward-buffer wait.
            item.preferredForwardBufferDuration = 0
        } else if song.needsSoloStream {
            item.preferredForwardBufferDuration = 90
        } else if shouldUseResilientStream {
            // Deeper buffer on Tailscale/cellular so short blips don't underrun.
            item.preferredForwardBufferDuration = 60
        } else if isBluetoothRouteActive {
            // Shorter buffer on BT so underruns surface as stalls (recoverable)
            // instead of ~50s of silent "playing" after the first fill.
            item.preferredForwardBufferDuration = 15
        } else {
            item.preferredForwardBufferDuration = 45
        }
        // HTTP: keep filling while paused (route changes, brief background)
        // so resume after a Tailscale hop isn't an empty pipe.
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = !isFile
    }

    /// Now Playing quality badge for the copy `item` actually plays.
    private func updateStreamBadge(for item: AVPlayerItem, song: Song) {
        guard let url = (item.asset as? AVURLAsset)?.url else { return }
        let badge = Self.streamQualityBadge(for: song, url: url, resilientBitRate: resilientMaxBitRate)
        if activeStreamBadge != badge {
            activeStreamBadge = badge
        }
    }

    /// Await EQ mix before insert/play. Flat keeps a dry tap so mid-track EQ
    /// can engage without recreating audioMix on a playing item.
    /// Remote `loadTracks` can hang when the stream host is down — race a short
    /// deadline and insert dry rather than leave rebuild stuck with item=nil.
    @discardableResult
    private func attachEqualizer(to item: AVPlayerItem) async -> Bool {
        let isFile = itemPlaysFromDisk(item)
        let timeout = PlaybackResilience.equalizerAttachTimeoutSeconds(isFileURL: isFile)
        let attached = await EqualizerProcessor.shared.attach(to: item, timeout: timeout)
        if !attached {
            DromeDiagnostics.logPlayer(
                String(format: "eq attach timed out (%.1fs, %@) — inserting dry",
                       timeout, isFile ? "file" : "remote"))
        }
        return attached
    }

    #if !os(tvOS)
    /// A song that starts downloading cold can take longer than the attach
    /// deadline to send its first bytes, so it went in without EQ. Nothing
    /// can play before those bytes land either, so finish the attach in the
    /// background and add the EQ while the song still hasn't made a sound —
    /// rather than let the whole song play without it.
    private func finishEqualizerAttachLate(_ item: AVPlayerItem) {
        guard isLoaderItem(item), item.audioMix == nil else { return }
        let startedAt = Date()
        eqLateAttachTask?.cancel()
        eqLateAttachTask = Task { @MainActor [weak self] in
            let outcome = await EqualizerProcessor.shared.attachLate(
                to: item,
                deadline: PlaybackResilience.equalizerLateAttachSeconds
            ) { [weak self] in
                guard let self else { return false }
                return self.player.currentItem === item
                    && !self.skipEqualizerForTrack
                    && self.player.timeControlStatus != .playing
                    && self.lastPlayheadAdvanceAt == .distantPast
            }
            guard let self, self.player.currentItem === item else { return }
            DromeDiagnostics.logPlayer(
                String(format: "eq late attach %@ after %.1fs tcs=%d",
                       outcome.rawValue, Date().timeIntervalSince(startedAt),
                       self.player.timeControlStatus.rawValue))
        }
    }
    #endif

    /// Live fader/preset changes only update shared gains — never attach or
    /// tear down `audioMix` mid-item (that clicks / can go silent).
    private func refreshEqualizerOnWindow() {
        // no-op: EqualizerProcessor.updateGains already ran from prefs notify
    }

    /// Badge for the bytes actually playing (transcoded MP3 vs library FLAC).
    static func streamQualityBadge(for song: Song, url: URL, resilientBitRate: Int) -> String? {
        if isSingAlongURL(url) {
            // vocals=100 is the companion's copy of the unchanged song.
            return singAlongKey(url)?.hasSuffix("?vocals=100") == true ? "AAC" : "Karaoke · AAC"
        }
        #if !os(tvOS)
        if let key = TrackStreamLoader.key(fromAssetURL: url) {
            let variant = TrackStreamLoader.variant(fromKey: key) ?? TrackStreamLoader.rawVariant
            guard variant != TrackStreamLoader.rawVariant else { return song.qualityBadge }
            let kbps = variant.split(separator: "-").last.flatMap { Int($0) } ?? resilientBitRate
            // The server passes an MP3 that's already at or under the asked-for
            // rate through untouched, so that's the rate actually playing.
            if song.suffix?.lowercased() == "mp3", let original = song.bitRate, original > 0, original <= kbps {
                return "MP3 · \(original) kbps"
            }
            return "MP3 · \(kbps) kbps"
        }
        #endif
        if url.isFileURL {
            let ext = url.pathExtension.lowercased()
            if ext == "mp3" {
                return "MP3 · \(resilientBitRate) kbps"
            }
            if !ext.isEmpty {
                // Downloaded original (or other local file) — library tags win.
                return song.qualityBadge ?? ext.uppercased()
            }
            return song.qualityBadge
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let format = items.first { $0.name == "format" }?.value?.lowercased()
        let maxBitRate = items.first { $0.name == "maxBitRate" }?.value.flatMap(Int.init)
        if format == "mp3" {
            let br = maxBitRate ?? resilientBitRate
            return br > 0 ? "MP3 · \(br) kbps" : "MP3"
        }
        if format == "aac" {
            let br = maxBitRate ?? 256
            return br > 0 ? "AAC · \(br) kbps" : "AAC"
        }
        if let format, !format.isEmpty, format != "raw" {
            return format.uppercased()
        }
        return song.qualityBadge
    }

    private func rebuildWindow(startPlaying: Bool) {
        #if os(tvOS)
        rebuildWindowFromFile(startPlaying: startPlaying)
        #else
        rebuildWindowStreaming(startPlaying: startPlaying)
        #endif
    }

    #if os(tvOS)
    private func rebuildWindowFromFile(startPlaying: Bool) {
        isRebuilding = true
        prefetchTask?.cancel()
        itemReadyCancellable?.cancel()
        itemReadyCancellable = nil
        itemReadyTimeout?.cancel()
        itemReadyTimeout = nil
        tvRebuildGeneration += 1
        tvLoadTask?.cancel()
        tvLoadTask = nil
        tvActivePlaybackItemID = nil
        tvAudio.stop()
        tvUsingAudioPlayer = false
        // Do not touch AVQueuePlayer here — removeAllItems() at every track
        // boundary was crashing FigFilePlayer on HDMI (err -12864).
        window.removeAll()
        guard let current else {
            isRebuilding = false
            return
        }
        let song = current.song
        let queueItem = current
        let engagePlayback = shouldEngagePlayback(startPlaying: startPlaying)
        setPlaybackIntent(engagePlayback)
        activateAudioSession()
        pushNowPlayingInfo()

        if let next = peekUpcoming(limit: 1).first {
            tvCache.prefetch(next.song)
        }

        tvLoadTask = Task { @MainActor in
            await self.loadTVPlayback(
                song: song,
                queueItem: queueItem,
                generation: self.tvRebuildGeneration,
                engagePlayback: engagePlayback)
        }
    }

    /// Apple TV must never stream through AVPlayer/FigFilePlayer — it crashes on
    /// many formats (FLAC/ALAC/WAV, err -12864). Cache a complete MP3 first.
    @MainActor
    private func loadTVPlayback(
        song: Song,
        queueItem: QueueItem,
        generation: Int,
        engagePlayback: Bool
    ) async {
        func stillCurrent() -> Bool {
            generation == tvRebuildGeneration && current?.id == queueItem.id
        }

        if pendingNextCount > 0 || pendingAdvanceAfterRebuild {
            isRebuilding = false
            _ = finishRebuildSideEffects()
            return
        }

        if let cached = tvCache.cachedURL(for: song),
           startTVAudioFile(cached, song: song, queueItem: queueItem, generation: generation,
                            engagePlayback: engagePlayback) {
            return
        }

        do {
            let url = try await tvCache.fileURL(for: song)
            try Task.checkCancellation()
            guard stillCurrent() else { return }
            if pendingNextCount > 0 || pendingAdvanceAfterRebuild {
                isRebuilding = false
                _ = finishRebuildSideEffects()
                return
            }
            if startTVAudioFile(url, song: song, queueItem: queueItem, generation: generation,
                                engagePlayback: engagePlayback) {
                return
            }
            tvCache.invalidate(for: song)
        } catch {
            guard stillCurrent() else { return }
        }

        guard stillCurrent() else { return }
        isRebuilding = false
        advanceAfterCurrentEnds(playImmediately: wantsToPlay)
    }

    @discardableResult
    private func startTVAudioFile(
        _ url: URL,
        song: Song,
        queueItem: QueueItem,
        generation: Int,
        engagePlayback: Bool
    ) -> Bool {
        guard generation == tvRebuildGeneration, current?.id == queueItem.id else { return false }
        do {
            try tvAudio.start(url: url)
            tvActivePlaybackItemID = queueItem.id
            setPlaybackIntent(engagePlayback)
            if !engagePlayback { tvAudio.pause() }
            tvUsingAudioPlayer = true
            isRebuilding = false
            let duration = tvAudio.duration > 0 ? tvAudio.duration : TimeInterval(song.duration ?? 0)
            setPlayhead(elapsed: 0, duration: duration, resetDuration: true)
            pushNowPlayingInfo()
            let dispatched = finishRebuildSideEffects()
            if engagePlayback, !dispatched {
                kickPlaybackIfNeeded()
            }
            return true
        } catch {
            tvAudio.stop()
            tvUsingAudioPlayer = false
            try? FileManager.default.removeItem(at: url)
            return false
        }
    }
    #endif

    #if !os(tvOS)
    private func rebuildWindowStreaming(startPlaying: Bool) {
        // Own this rebuild alone — don't nest depth on top of a stuck prior Task.
        rebuildWindowGeneration += 1
        let windowGeneration = rebuildWindowGeneration
        rebuildDepth = 1
        isRebuilding = true
        armRebuildWatchdog(generation: windowGeneration)
        let engagePlayback = shouldEngagePlayback(startPlaying: startPlaying)
        // Promote engage into sticky intent up front so completion can honor a
        // mid-wait tap/pause via live wantsToPlay (and never wipe a tap with
        // setPlaybackIntent(false) from a stale engagePlayback=false capture).
        if engagePlayback {
            setPlaybackIntent(true)
        }
        DromeDiagnostics.logPlayer("rebuildWindow start play=\(engagePlayback) \(diagnosticStateLine())")
        itemReadyGeneration += 1
        durationRefineTask?.cancel()
        durationRefineTask = nil
        durationObservation?.cancel()
        durationObservation = nil
        prefetchTask?.cancel()
        itemReadyCancellable?.cancel()
        itemReadyCancellable = nil
        itemReadyTimeout?.cancel()
        itemReadyTimeout = nil
        // Mute + detach before inserting the next item so Bluetooth headphones
        // cannot keep draining the previous track's buffer alongside the new one.
        silenceAndClearPlayerQueue(reason: "rebuild")
        // Capture AFTER silence+clear bumps playbackGeneration — otherwise the
        // async EQ task always bails on a stale gen and never inserts.
        let rebuildGen = playbackGeneration

        guard let current else {
            if rebuildWindowGeneration == windowGeneration {
                rebuildDepth = 0
                isRebuilding = false
            }
            return
        }
        let queueItem = current
        // Attach EQ (async track load) BEFORE insert/play so we never set
        // audioMix on an already-playing item — that went silent while the
        // playhead kept advancing (build 18 shower-playlist report).
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                // Only the latest rebuild may clear the flag — an older Task
                // finishing late must not touch depth owned by a newer one.
                // (`return` can't transfer control out of a defer, so gate
                // the rest of the cleanup on the generation check instead.)
                if self.rebuildWindowGeneration == windowGeneration {
                    self.rebuildDepth = 0
                    self.isRebuilding = false
                    self.rebuildWatchdogTask?.cancel()
                    self.rebuildWatchdogTask = nil
                    self.rebuildWatchdogFires = 0
                    self.pushNowPlayingInfo()
                    DromeDiagnostics.logPlayer("rebuildWindow done \(self.diagnosticStateLine())")
                    let dispatched = self.finishRebuildSideEffects()
                    // Format rebuilds resume via seekWhenSeekable — never kick at 0:00.
                    // Live wantsToPlay covers tap/pause during the EQ wait.
                    if self.wantsToPlay, !dispatched, !self.deferRebuildPlayback {
                        self.kickPlaybackIfNeeded()
                    }
                    self.flushPendingJamIfNeeded()
                }
            }
            guard self.rebuildWindowGeneration == windowGeneration,
                  self.playbackGeneration == rebuildGen,
                  self.current?.id == queueItem.id else { return }
            // Deezer CDN links expire (~15m). New Picks caches them for hours —
            // refresh before insert or AVPlayer fails with PlayerRemoteXPC / nw_connection.
            var playSong = queueItem.song
            if playSong.isPreview {
                let refreshed = await DeezerCatalog.refreshPreviewIfNeeded(playSong)
                if refreshed.preview != playSong.preview {
                    playSong = refreshed
                    if self.current?.id == queueItem.id {
                        self.current = queueItem.withSong(playSong)
                    }
                    self.replaceSongInQueues(playSong)
                    MadeForYouStore.patchPreviewURL(
                        songId: playSong.id,
                        preview: playSong.preview,
                        userKey: self.client.account.userKey)
                }
            }
            guard self.rebuildWindowGeneration == windowGeneration,
                  self.playbackGeneration == rebuildGen,
                  self.current?.id == queueItem.id else { return }
            // Point the loader at this song before AVPlayer asks for bytes,
            // so the last song's download doesn't compete with it.
            self.pushLoaderTargets()
            guard let playerItem = self.makePlayerItem(for: playSong) else {
                // Only the live rebuild may request an advance — a superseded
                // Task must not flip pendingAdvance after the user picked a track.
                if self.rebuildWindowGeneration == windowGeneration {
                    self.pendingAdvanceAfterRebuild = true
                }
                return
            }
            var eqAttached = true
            if !self.skipEqualizerForTrack {
                eqAttached = await self.attachEqualizer(to: playerItem)
            }
            guard self.rebuildWindowGeneration == windowGeneration,
                  self.playbackGeneration == rebuildGen,
                  self.current?.id == queueItem.id else { return }
            let liveItem = queueItem.withSong(playSong)
            self.window.append((playerItem, liveItem))
            self.player.replaceCurrentItem(with: playerItem)
            self.iosActivePlaybackItemID = liveItem.id
            self.noteCurrentItemInstalled(playerItem, queueItem: liveItem)
            self.updateActionAtItemEnd()
            self.refineDurationMatchingSong(for: playerItem, song: playSong)
            // The playing song downloads first; the next ones after it.
            self.pushLoaderTargets()

            if self.wantsToPlay {
                self.activateAudioSession()
            }
            // Let the new item buffer before stall/silence detectors can fire.
            // Do NOT pretend the playhead advanced — that aborted recovery while
            // we were still sitting on a clamped early seek after rebuild.
            // Local quiet used to be 6s — that hid paused-wanting dead states
            // long enough for the UI to look permanently silent after a skip.
            let playingLocal = self.itemPlaysFromDisk(playerItem)
            self.beginRecoveryQuietPeriod(self.wantsToPlay ? (playingLocal ? 2.5 : 2.0) : 1.0)
            self.lastObservedPlayhead = -1
            self.lastPlayheadAdvanceAt = .distantPast
            if !eqAttached {
                self.finishEqualizerAttachLate(playerItem)
            }
            // Gapless: line up the next song once this one is going.
            self.queueSuccessorSoon(delay: 1.5)
        }
    }

    /// If this rebuild generation hasn't finished in time, abandon it so
    /// recovery can run. A normal rebuild takes <0.3s; EQ attach caps at 2s.
    private func armRebuildWatchdog(generation: Int) {
        rebuildWatchdogTask?.cancel()
        rebuildWatchdogTask = Task { @MainActor [weak self] in
            let ns = UInt64(PlaybackResilience.rebuildWatchdogSeconds * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled, let self else { return }
            guard self.rebuildWindowGeneration == generation, self.isRebuilding else { return }
            self.rebuildWatchdogTask = nil
            self.rebuildWatchdogFires += 1
            DromeDiagnostics.logIncident(
                "rebuild-stuck \(Int(PlaybackResilience.rebuildWatchdogSeconds))s fire=\(self.rebuildWatchdogFires)",
                player: self)
            // Supersede the stuck Task: its guards and cleanup check the generation.
            self.rebuildWindowGeneration += 1
            self.rebuildDepth = 0
            self.isRebuilding = false
            if self.wantsToPlay {
                // Counts against maxRebuildsPerTrack, so a dead host can't loop.
                self.rebuildFromCacheOrStream(
                    position: self.recoveryElapsed(), reason: "rebuild-stuck")
            } else if self.rebuildWatchdogFires <= 1 {
                // Paused with no item: Play would do nothing, so rebuild once.
                self.rebuildWindow(startPlaying: false)
            }
        }
    }

    /// Keep Up Next / context queues in sync when a preview CDN URL is refreshed.
    private func replaceSongInQueues(_ song: Song) {
        func patch(_ items: inout [QueueItem]) {
            for i in items.indices where items[i].song.id == song.id {
                items[i] = items[i].withSong(song)
            }
        }
        patch(&contextQueue)
        patch(&originalContextOrder)
        patch(&userQueue)
        patch(&history)
        for i in fullContextSongs.indices where fullContextSongs[i].id == song.id {
            fullContextSongs[i] = song
        }
    }

    #endif

    /// Keeps the preloaded window in sync after queue edits without touching
    /// the currently playing item (preserving gapless playback).
    private func resyncUpcomingWindow() {
        // AVQueuePlayer may already be playing the queued next song while its
        // currentItem notification is still on the way — catch up first so
        // we never pull the song that's actually playing.
        if window.count > 1, let playing = player.currentItem,
           playing !== window.first?.playerItem {
            handleCurrentItemChange(playing)
        }
        if let first = window.first {
            rebuildDepth += 1
            isRebuilding = true
            prefetchTask?.cancel()
            for entry in window.dropFirst() {
                player.remove(entry.playerItem)
            }
            window = [first]
            rebuildDepth = max(0, rebuildDepth - 1)
            if rebuildDepth == 0 { isRebuilding = false }
            updateActionAtItemEnd()
        }
        #if !os(tvOS)
        updateLoaderTargets()
        queueSuccessorSoon()
        #endif
        persistSessionSoon()
        broadcastSharePlayIfNeeded()
    }

    /// The upcoming queue grew (autoplay / Nonstop refill): line up what's next.
    private func topUpWindow() {
        updateActionAtItemEnd()
        #if !os(tvOS)
        updateLoaderTargets()
        queueSuccessorSoon()
        #endif
    }

    #if !os(tvOS)
    // MARK: - Track loader targets

    /// Tell the loader what matters: the playing song first, then the next
    /// songs that will really play (downloads and low-rated skips left out).
    private func pushLoaderTargets() {
        loaderTargetsTask?.cancel()
        loaderTargetsTask = nil
        guard trackLoader.isUsable else { return }
        var playing: TrackSource?
        if let current, case .loader(let source)? = playbackSource(for: current.song) {
            playing = source
        }
        var upcoming: [TrackSource] = []
        if !isAirPlayRouteActive {
            for item in peekUpcoming(limit: 8) where upcoming.count < 2 {
                let song = item.song
                if song.isPreview || shouldSkipLowRated(song) { continue }
                if downloads.localURL(songId: song.id) != nil { continue }
                if let source = loaderSource(for: song) { upcoming.append(source) }
            }
        }
        trackLoader.setTargets(current: playing, upcoming: upcoming)
    }

    /// Coalesced `pushLoaderTargets` for bursts of queue edits.
    private func updateLoaderTargets() {
        loaderTargetsTask?.cancel()
        loaderTargetsTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self else { return }
            self.loaderTargetsTask = nil
            self.pushLoaderTargets()
        }
    }

    /// A song finished saving to the phone.
    private func loaderDidComplete(key: String) {
        if key == loaderKey(of: player.currentItem) {
            DromeDiagnostics.logPlayer("playing song saved to phone (\(key))")
            if isSlowConnection { isSlowConnection = false }
            return
        }
        if let next = peekUpcoming(limit: 1).first,
           loaderSource(for: next.song)?.key == key {
            queueSuccessorSoon()
        }
    }

    /// Remember which saved copy the current queue item reads.
    private func noteCurrentItemInstalled(_ item: AVPlayerItem, queueItem: QueueItem) {
        // A late EQ attach for the last item would only keep it (and its
        // download) alive.
        eqLateAttachTask?.cancel()
        eqLateAttachTask = nil
        if let key = loaderKey(of: item), let variant = TrackStreamLoader.variant(fromKey: key) {
            currentLoaderBinding = (queueItem.id, variant)
        } else {
            currentLoaderBinding = nil
        }
        updateStreamBadge(for: item, song: queueItem.song)
    }

    // MARK: - Gapless hand-off

    /// Line the next song up inside AVQueuePlayer so it starts the moment this
    /// one ends — no rebuild, no gap (Aura queues its next item the same way;
    /// see NOTICE). Only once that song is entirely on the phone, so the
    /// hand-off never waits on the network.
    private func queueSuccessorSoon(delay: TimeInterval = 0.4) {
        successorTask?.cancel()
        successorTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            await self.queueSuccessorIfReady()
            self.successorTask = nil
        }
    }

    /// Settings that rule out a queued next song (rather than "not yet").
    private func gaplessSuccessorPolicyBlock(next: QueueItem) -> String? {
        guard let current else { return "nothing playing" }
        if repeatMode == .one { return "repeat one" }
        if holdsNaturalTrackEnd?() == true { return "sleep timer ends this song" }
        if sharePlayActive { return "SharePlay" }
        if isAirPlayRouteActive { return "AirPlay" }
        if current.song.isPreview || next.song.isPreview { return "preview" }
        if shouldSkipLowRated(next.song) { return "next song is skipped" }
        if mixTransitionPlanned(from: current.song, to: next.song) { return "crossfade" }
        return nil
    }

    /// Soft / beat-aligned mix will blend these two with a second player.
    private func mixTransitionPlanned(from song: Song, to next: Song) -> Bool {
        guard AudioFXPreferences.mixTransitionMode != .off,
              !shouldKeepGapless(from: song, to: next) else { return false }
        let total = duration > 1 ? duration : TimeInterval(song.duration ?? 0)
        let fade = AudioFXPreferences.resolvedFadeOutSeconds(for: song, trackDuration: total)
        return fade > 0 && total > fade + 2
    }

    private func queueSuccessorIfReady() async {
        guard window.count == 1, let head = window.first, let current,
              head.queueItem.id == current.id,
              let playing = player.currentItem, playing === head.playerItem,
              playing.status == .readyToPlay,
              !isRebuilding, rebuildDepth == 0, !isHandlingTrackEnd,
              pendingNextCount == 0, !pendingAdvanceAfterRebuild,
              fadingPlayer == nil, !overlapHandoffInProgress,
              let next = peekUpcoming(limit: 1).first,
              gaplessSuccessorPolicyBlock(next: next) == nil,
              let source = playbackSource(for: next.song) else { return }
        switch source {
        case .url(let url):
            guard url.isFileURL else { return }
        case .loader(let track):
            guard trackLoader.isComplete(key: track.key) else { return }
        }
        let item = makePlayerItem(for: next.song, source: source)
        await attachEqualizer(to: item)
        // Anything may have changed while the EQ attached.
        guard window.count == 1, window.first?.playerItem === playing,
              player.currentItem === playing, self.current?.id == current.id,
              peekUpcoming(limit: 1).first?.id == next.id,
              !isRebuilding, rebuildDepth == 0, !isHandlingTrackEnd,
              fadingPlayer == nil, !overlapHandoffInProgress,
              gaplessSuccessorPolicyBlock(next: next) == nil,
              player.canInsert(item, after: playing) else { return }
        // The song can end while the EQ attached: under .pause the player then
        // sits on it, finished, and an insert now would only stall the
        // hand-off — the normal end handling moves on instead.
        let left = CMTimeGetSeconds(playing.duration) - CMTimeGetSeconds(playing.currentTime())
        if wantsToPlay, player.timeControlStatus == .paused { return }
        if left.isFinite, left < 0.25 { return }
        player.insert(item, after: playing)
        window.append((item, next))
        updateActionAtItemEnd()
        DromeDiagnostics.logPlayer("gapless: next «\(next.song.title)» queued from the phone")
    }

    /// Take the queued next song back out (settings changed, crossfade…).
    private func dropQueuedSuccessor(reason: String) {
        successorTask?.cancel()
        successorTask = nil
        guard window.count > 1 else { return }
        if let playing = player.currentItem, playing !== window.first?.playerItem {
            // Already handed off — let the bookkeeping catch up instead.
            handleCurrentItemChange(playing)
            return
        }
        for entry in window.dropFirst() {
            player.remove(entry.playerItem)
        }
        window = Array(window.prefix(1))
        updateActionAtItemEnd()
        DromeDiagnostics.logPlayer("gapless: dropped queued next (\(reason))")
    }

    /// Cheap per-tick check: repeat-one / sleep timer / SharePlay turned on
    /// after the next song was queued.
    private func enforceSuccessorPolicy() {
        guard window.count > 1 else { return }
        if repeatMode == .one || sharePlayActive || holdsNaturalTrackEnd?() == true {
            dropQueuedSuccessor(reason: "settings changed")
        }
    }

    /// A track ended with a successor queued. If AVQueuePlayer didn't take
    /// it over (the successor failed to open), advance the normal way.
    private func armGaplessEndWatch(endedQueueItemID: UUID) {
        gaplessEndWatchTask?.cancel()
        gaplessEndWatchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self else { return }
            self.gaplessEndWatchTask = nil
            guard self.current?.id == endedQueueItemID, !self.isRebuilding,
                  !self.isHandlingTrackEnd else { return }
            if let playing = self.player.currentItem, playing !== self.window.first?.playerItem,
               self.window.contains(where: { $0.playerItem === playing }) {
                self.handleCurrentItemChange(playing)
                return
            }
            DromeDiagnostics.logIncident("gapless hand-off didn't start → advance", player: self)
            self.iosActivePlaybackItemID = nil
            self.advanceAfterCurrentEnds(playImmediately: self.wantsToPlay)
        }
    }
    #endif

    private func peekUpcoming(limit: Int) -> [QueueItem] {
        Array((userQueue + contextQueue).prefix(limit))
    }

    private func consumeFromQueues(_ item: QueueItem) {
        if let idx = userQueue.firstIndex(where: { $0.id == item.id }) {
            userQueue.remove(at: idx)
            handPickedItemID = item.id
        } else if let idx = contextQueue.firstIndex(where: { $0.id == item.id }) {
            contextQueue.remove(at: idx)
        }
    }

    // MARK: - App lifecycle

    private func observeAppLifecycle() {
        NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.persistSessionNow()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                // Stay in the jam across background. GroupSession may go
                // `.waiting`; we reconnect instead of leaving.
                DromeDiagnostics.snapshotPlayer(self, note: "player-background")
                self.persistSessionNow()
            }
            .store(in: &cancellables)

        #if !os(tvOS)
        // Long suspend leaves AVAudioSession inactive; the next tap can paint
        // "playing" while play() no-ops until a pause/play cycle. Re-seat on
        // foreground / become-active before the user notices silence.
        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.jamNoteForeground()
                self?.reseatPlaybackAfterForeground(reason: "foreground")
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.jamNoteForeground()
                self?.reseatPlaybackAfterForeground(reason: "become-active")
            }
            .store(in: &cancellables)
        #else
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.jamNoteForeground()
            }
            .store(in: &cancellables)
        #endif
    }

    #if !os(tvOS)
    /// Re-activate the shared session after idle. If intent already says play
    /// but transport is parked, force-engage (same path as pause→play).
    private func reseatPlaybackAfterForeground(reason: String) {
        // willEnterForeground and didBecomeActive both land here; a second
        // pause→playImmediately cancelled the first.
        if let last = lastForegroundReseatAt, Date().timeIntervalSince(last) < 1.5 { return }
        lastForegroundReseatAt = Date()
        // Opening Drome while it isn't playing (or a podcast owns audio) must
        // not re-set the category — that glitched A2DP and stopped other apps.
        guard AudioFocus.shared.isOwner(.music) || AudioFocus.shared.allowsRemotePlayback(for: .music),
              wantsToPlay || audioSessionInterrupted || resumeAfterInterruption else { return }
        configureAudioSession(force: true)
        if audioSessionInterrupted || resumeAfterInterruption {
            clearInterruptedAndResumeIfNeeded(reason: reason)
            return
        }
        guard wantsToPlay, current != nil, !isRebuilding else { return }
        let parked = player.timeControlStatus == .paused || player.rate < 0.01
        guard parked else { return }
        DromeDiagnostics.logPlayer("reseat after \(reason) \(diagnosticStateLine())")
        let item = player.currentItem
        let empty = item?.isPlaybackBufferEmpty == true
        let ranges = loadedRangePairs(for: item)
        if PlaybackResilience.pausedWantingNeedsBufferRecovery(
            bufferEmpty: empty,
            playhead: recoveryElapsed(),
            loadedRanges: ranges)
        {
            scheduleStallRecovery(reason: "paused-wanting-underrun", force: true)
        } else {
            forceEngagePlayback(reason: "paused-wanting-\(reason)")
        }
    }
    #endif

    // MARK: - Player observation

    private func observePlayer() {
        bindPlayerInstanceObservers()

        #if os(tvOS)
        Timer.publish(every: 0.25, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self, self.tvUsingAudioPlayer, !self.isRebuilding else { return }
                let seconds = self.tvAudio.currentTime
                guard seconds.isFinite, seconds >= 0 else { return }
                let duration = self.tvAudio.duration > 0 ? self.tvAudio.duration : self.duration
                self.setPlayhead(elapsed: seconds, duration: duration)
            }
            .store(in: &cancellables)
        #endif

        NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                self?.handleItemDidEnd(notification.object as? AVPlayerItem)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self else { return }
                guard let failed = notification.object as? AVPlayerItem,
                      failed === self.player.currentItem else { return }
                #if os(tvOS)
                guard !self.tvUsingAudioPlayer else { return }
                self.retryCurrentAfterDecodeFailure()
                #else
                // The reason rides on the notification; item.error is often nil.
                let noteError = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
                let err = Self.failureSummary(noteError ?? failed.error.map { $0 as NSError }, item: failed)
                DromeDiagnostics.logIncident("failedToPlayToEnd \(err)", player: self)
                // Hard failure — don't go through the coalesced stall scheduler
                // (quiet periods / min-interval used to swallow these entirely).
                _ = self.recoverFailedItemOrSkip(reason: "failedToEnd")
                #endif
            }
            .store(in: &cancellables)

        #if !os(tvOS)
        NotificationCenter.default.publisher(for: AVPlayerItem.playbackStalledNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self else { return }
                guard let stalled = notification.object as? AVPlayerItem,
                      stalled === self.player.currentItem,
                      self.wantsToPlay else { return }
                DromeDiagnostics.logPlayer("playbackStalled → recover")
                self.scheduleStallRecovery(reason: "stalled", force: true)
            }
            .store(in: &cancellables)
        #endif

        NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                self?.handleInterruption(notification)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self else { return }
                let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                    .flatMap(AVAudioSession.RouteChangeReason.init)
                let previous = (notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey]
                    as? AVAudioSessionRouteDescription)?.outputs.map(\.portType.rawValue) ?? []
                let now = Self.currentOutputPorts
                DromeDiagnostics.logPlayer(
                    "routeChange reason=\(reason.map { String($0.rawValue) } ?? "nil") "
                        + "previous=\(previous.joined(separator: ",")) outputs=\(Self.routeSummary)")
                // Any reason, not just oldDeviceUnavailable: AirPods taken out
                // also arrive as override / config changes, and a missed pause
                // here meant the next reseat played out of the phone speaker.
                #if os(iOS)
                // During a call the route moves to the receiver and back on
                // its own; headphonesLeftDuringInterruption() decides at .ended.
                if !self.audioSessionInterrupted,
                   PlaybackResilience.shouldPauseWhenRouteLost(previousOutputs: previous, currentOutputs: now),
                   self.wantsToPlay || self.isPlaying || self.resumeAfterInterruption
                {
                    DromeDiagnostics.logPlayer(
                        "headphones gone (\(previous.joined(separator: ",")) → \(now.joined(separator: ","))) → pause")
                    self.pause()
                    return
                }
                #endif
                if reason == .oldDeviceUnavailable {
                    // Only pause when we lost the *output* route entirely (e.g.
                    // headphones unplugged with no fallback speaker yet). Bluetooth
                    // handoffs often fire this then immediately re-route — don't
                    // leave music paused/silent after a reconnect.
                    let stillHasOutput = !AVAudioSession.sharedInstance()
                        .currentRoute.outputs.isEmpty
                    if stillHasOutput {
                        // Debounced sample + soft play reassert — avoid immediate
                        // configure/play kicks that fight AirPlay negotiation.
                        self.scheduleRouteFormatSample(reassertPlay: self.wantsToPlay)
                    } else {
                        self.resumeAfterInterruption = false
                        self.pause()
                    }
                    return
                }
                // Entering/leaving AirPlay or Bluetooth may need FLAC ↔ MP3.
                // Do NOT reconfigure the session or force-play on every
                // routeConfigurationChange — AirPlay storms were pausing/playing
                // mid-buffer and looking like the route "moved" on its own.
                if reason == .newDeviceAvailable || reason == .routeConfigurationChange {
                    #if os(iOS)
                    _ = HeadphoneEQProfiles.applyForCurrentRouteIfNeeded()
                    #endif
                    #if os(tvOS)
                    // Keep a light session re-seat on TV; no format debounce path.
                    self.configureAudioSession()
                    if self.wantsToPlay {
                        self.activateAudioSession()
                        if self.player.timeControlStatus != .playing {
                            self.playCurrentWhenReady()
                        }
                    }
                    #else
                    self.scheduleRouteFormatSample()
                    #endif
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereResetNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleMediaServicesReset()
            }
            .store(in: &cancellables)
    }

    /// AVQueuePlayer moved to the queued next song by itself (the gapless
    /// hand-off) — bring our bookkeeping up to date without touching playback.
    private func handleCurrentItemChange(_ item: AVPlayerItem?) {
        guard !isRebuilding, !isHandlingTrackEnd else { return }
        guard let item else {
            // Transient nil during rebuild/removeAllItems — ignore. A queued
            // next song that never took over is caught by armGaplessEndWatch.
            return
        }
        guard let index = window.firstIndex(where: { $0.playerItem === item }) else {
            return
        }
        guard index > 0 else { return }

        #if !os(tvOS)
        gaplessEndWatchTask?.cancel()
        gaplessEndWatchTask = nil
        successorTask?.cancel()
        successorTask = nil
        #endif
        for finished in window[..<index] {
            history.append(finished.queueItem)
            scrobbleSubmission(finished.queueItem.song)
        }
        let newCurrent = window[index].queueItem
        window.removeFirst(index)
        consumeFromQueues(newCurrent)
        current = newCurrent
        DromeDiagnostics.logPlayer(
            "gapless → \(newCurrent.song.id) «\(newCurrent.song.title)» \(diagnosticStateLine())")
        #if !os(tvOS)
        iosActivePlaybackItemID = newCurrent.id
        clearStallRecoveryState(resetForcedResilient: true)
        firstBufferLadderAttempt = 0
        forcedStreamBitRate = nil
        isSlowConnection = false
        lastCellularCompressed = prefersCompressedStream
        noteCurrentItemInstalled(item, queueItem: newCurrent)
        #endif
        setPlayhead(
            elapsed: 0,
            duration: TimeInterval(newCurrent.song.duration ?? 0),
            resetDuration: true)
        if isPlaying != wantsToPlay {
            isPlaying = wantsToPlay
        }
        if !wantsToPlay {
            pinPlayheadToStart()
        }
        updateActionAtItemEnd()
        // Queued only when no mix transition was planned: no fade-in.
        applyAudioFXVolume(animated: false)
        refineDurationMatchingSong(for: item, song: newCurrent.song)
        pushNowPlayingInfo()
        persistSessionNow(force: true)
        scrobbleNowPlaying(newCurrent.song)
        loadArtwork(for: newCurrent.song)
        onTrackStarted?(newCurrent.song)
        ensureAutoplayBuffer()
        #if !os(tvOS)
        pushLoaderTargets()
        queueSuccessorSoon(delay: 1.0)
        #endif
        broadcastSharePlayIfNeeded()
    }

    // MARK: - Player instance observers (rebound on overlap swap)

    /// Bind KVO + periodic time observer to the current `player`. Cleared and
    /// re-installed when overlap crossfade swaps in a fresh AVQueuePlayer.
    private func bindPlayerInstanceObservers() {
        unbindPlayerInstanceObservers()

        player.publisher(for: \.currentItem)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] item in
                self?.handleCurrentItemChange(item)
            }
            .store(in: &playerInstanceCancellables)

        player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self else { return }
                switch status {
                case .playing:
                    // Don't flip intent from coordinator/route blips — only
                    // reflect UI when we already wanted to play (or remote Play
                    // already set wantsToPlay). Surprise .playing must not
                    // un-pause the user.
                    if self.wantsToPlay, !self.isPlaying {
                        self.isPlaying = true
                    }
                    #if !os(tvOS)
                    // Playhead progress is the health signal — not keepUp, which
                    // flickers false constantly on HTTP streams and caused 1s
                    // play→rebuild thrash when we cleared/armed on keepUp alone.
                    // Do NOT clear stallStartedAt on barren .playing flickers —
                    // waiting↔playing thrash was resetting the 2.5s stall clock
                    // forever so recovery never armed.
                    if self.wantsToPlay, self.playheadRecentlyAdvanced(within: 1.5) {
                        self.clearStallRecoveryState(resetForcedResilient: false)
                    }
                    // playImmediately turned stall-minimizing off to get going;
                    // turn it back on for streams so a later dip rebuffers
                    // instead of stuttering through an empty buffer.
                    if !self.player.automaticallyWaitsToMinimizeStalling,
                       self.player.currentItem != nil,
                       !self.itemPlaysFromDisk(self.player.currentItem) {
                        self.player.automaticallyWaitsToMinimizeStalling = true
                    }
                    #endif
                case .waitingToPlayAtSpecifiedRate:
                    // Buffering — keep the button on the sticky intent.
                    if self.isPlaying != self.wantsToPlay {
                        self.isPlaying = self.wantsToPlay
                    }
                    #if !os(tvOS)
                    // Brief waits after a seek/underrun are normal. Only arm
                    // recovery when the playhead has actually stopped.
                    if self.wantsToPlay,
                       !self.isInRecoveryQuietPeriod,
                       !self.playheadRecentlyAdvanced(within: 1.25) {
                        if self.stallStartedAt == nil {
                            self.stallStartedAt = Date()
                            self.stallSoftSeekCount = 0
                            DromeDiagnostics.logPlayer("stall begin waiting=\(self.player.reasonForWaitingToPlay?.rawValue ?? "nil") \(self.diagnosticStateLine())")
                        }
                        self.scheduleStallRecovery(reason: "waiting")
                    }
                    #endif
                case .paused:
                    #if !os(tvOS)
                    if !self.isRebuilding, !self.wantsToPlay {
                        self.clearStallRecoveryState(resetForcedResilient: false)
                    }
                    #endif
                    if self.isRebuilding || self.wantsToPlay {
                        // Transient pause during skip/rebuild — do not flip UI.
                        if self.isPlaying != self.wantsToPlay {
                            self.isPlaying = self.wantsToPlay
                        }
                        #if !os(tvOS)
                        // Sticky play intent with a paused AVPlayer is the
                        // "isn't playing at all" dead state — re-kick soon,
                        // including during post-rebuild quiet after idle.
                        // Skip while a local file is still opening (precise FLAC
                        // probes used to trip this and rebuild mid-start).
                        // A phone call / Siri paused us (resume comes at .ended),
                        // or the ready-wait is holding play until packets land.
                        // A rebuild's resume seek holds play until the new item
                        // reaches the old position — that's not a dead state
                        // (it triggered a second rebuild mid-recovery).
                        if !self.isRebuilding, !self.audioSessionInterrupted,
                           self.itemReadyCancellable == nil,
                           self.pendingRecoveryResumeAt == nil {
                            let loadingLocal: Bool = {
                                guard let item = self.player.currentItem,
                                      self.itemPlaysFromDisk(item) else { return false }
                                return item.status == .unknown
                            }()
                            if !loadingLocal {
                                self.scheduleStallRecovery(reason: "paused-wanting", force: true)
                            }
                        }
                        #endif
                    } else if self.isPlaying {
                        self.isPlaying = false
                    }
                @unknown default:
                    break
                }
                self.pushNowPlayingInfo()
            }
            .store(in: &playerInstanceCancellables)

        // ~4 Hz for mix handoff checks; UI still throttles published elapsed below.
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, !self.isRebuilding else { return }
                #if os(tvOS)
                if self.tvUsingAudioPlayer { return }
                #endif
                guard self.seekEpoch == self.appliedSeekEpoch else { return }
                let seconds = time.seconds
                guard seconds.isFinite, seconds >= 0 else { return }
                // While paused, ignore non-zero AVPlayer times right after a skip —
                // prefetched items often report a stale playhead until seek settles.
                if !self.wantsToPlay, seconds > 0.35, self.elapsed < 0.35 {
                    return
                }
                // Post-rebuild AV sits at 0:00 until the deferred resume seek
                // commits — publishing that zero wiped sticky mid-track resume.
                if self.isAwaitingRecoverySeek, seconds < 0.75 {
                    return
                }
                #if !os(tvOS)
                // Health checks must run even when the playhead is stuck — the
                // UI throttle below used to skip them, hiding real stalls while
                // false keepUp flickers during healthy play still fired recovery.
                self.notePlayheadProgress(seconds)
                self.checkPlaybackHealth()
                #endif
                // Mix fade / overlap handoff must track playhead even when UI is throttled.
                self.applyMixTransitionFadeIfNeeded(elapsed: seconds)
                self.noteJamTransportIfNeeded()
                // Skip tiny updates to cut SwiftUI churn while audio stays smooth.
                if abs(seconds - self.lastPublishedElapsed) < 0.2,
                   abs(seconds - self.elapsed) < 0.2 {
                    return
                }
                self.lastPublishedElapsed = seconds
                self.setPlayhead(elapsed: seconds, duration: self.liveItemDuration(self.player.currentItem))
                self.refreshBufferProgress()
                #if !os(tvOS)
                self.enforceSuccessorPolicy()
                #endif
            }
        }
    }

    /// mediaserverd restarted: every AVPlayer made before is dead and stays
    /// silent. Make a new one and rebuild the song where it was.
    private func handleMediaServicesReset() {
        DromeDiagnostics.logIncident("media-services-reset", player: self)
        configureAudioSession(force: true)
        #if os(tvOS)
        if tvUsingAudioPlayer {
            activateAudioSession()
            if wantsToPlay { tvAudio.play() }
            return
        }
        #endif
        endOverlapCrossfade()
        unbindPlayerInstanceObservers()
        let fresh = AVQueuePlayer()
        configurePlayerInstance(fresh)
        player = fresh
        bindPlayerInstanceObservers()
        window.removeAll()
        guard current != nil else { return }
        if wantsToPlay { activateAudioSession() }
        performStreamFormatRebuild()
    }

    private func unbindPlayerInstanceObservers() {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        playerInstanceCancellables.removeAll()
    }

    /// ReplayGain → AVQueuePlayer.volume × fadeInGain. EQ is in the PCM tap.
    /// ReplayGain level for the playing song. Like Spotify, a run of songs
    /// from one album (an album played in order) is levelled as a whole with
    /// album gain: the songs keep their relative loudness, and a gapless join
    /// between two of them has no level jump (the player's volume only
    /// catches up with the new song a moment after AVQueuePlayer moves on).
    /// When the files carry track gain only (drome-audio-tag writes no album
    /// gain), the album's songs in history and the queues stand in for the
    /// album; that set doesn't change as the album plays on, so neither does
    /// the gain. Decided once per song, so a queue edit can't change its
    /// level mid-song.
    private func currentReplayGainVolume() -> Float {
        guard let current else { return 1 }
        let albumRun: [Song]?
        if let decided = albumGainDecision, decided.itemID == current.id {
            albumRun = decided.albumRun
        } else {
            let album = current.song.albumId ?? ""
            let previous = history.last?.song.albumId
            let next = peekUpcoming(limit: 1).first?.song.albumId
            if !album.isEmpty && (previous == album || next == album) {
                albumRun = [history, [current], userQueue, contextQueue].joined()
                    .compactMap { $0.song.albumId == album ? $0.song : nil }
            } else {
                albumRun = nil
            }
            albumGainDecision = (current.id, albumRun)
        }
        return AudioFXController.shared.volume(for: current.song, albumRun: albumRun)
    }

    private func applyAudioFXVolume(animated: Bool = false) {
        let base = min(1.0, currentReplayGainVolume())
        let target = base * fadeInGain
        volumeFadeGeneration &+= 1
        let fadeID = volumeFadeGeneration
        let seconds = AudioFXPreferences.resolvedCrossfadeSeconds(for: current?.song)
        let mode = AudioFXPreferences.mixTransitionMode
        // Overlap crossfade owns the bloom via fadeInGain — skip the post-cut ramp.
        if animated, fadingPlayer == nil, seconds > 0, mode != .off, fadeInGain >= 0.999 {
            // Fallback bloom when dual-player handoff could not run (SharePlay, etc.).
            let start = max(0.12, min(player.volume, target) * 0.28)
            setPlayerVolume(start, reason: "crossfade-in-start", immediate: true)
            let steps = max(24, seconds * 20)
            let stepDuration = Double(seconds) / Double(steps)
            for i in 1...steps {
                DispatchQueue.main.asyncAfter(deadline: .now() + stepDuration * Double(i)) { [weak self] in
                    guard let self, self.volumeFadeGeneration == fadeID else { return }
                    let progress = Float(i) / Float(steps)
                    let curve = mode == .beatAligned
                        ? MixTransition.equalPowerIn(progress: progress)
                        : MixTransition.softIn(progress: progress)
                    let level = self.fadeInGain * (start + (base - start) * curve)
                    if i == steps {
                        self.setPlayerVolume(level, reason: "crossfade-in-end", immediate: true)
                    } else {
                        self.player.volume = level
                    }
                }
            }
        } else if abs(player.volume - target) > 0.001 {
            // Skip no-op writes — assigning volume mid-play can click under
            // heavy UI (e.g. Search + keyboard) even when the gain is unchanged.
            setPlayerVolume(target, reason: "fx-volume", immediate: true)
        }
    }

    /// Soft / beat-aligned mix: prefer true dual-player overlap (Aura-style);
    /// fall back to a single-stream fade-out when overlap cannot run.
    private func applyMixTransitionFadeIfNeeded(elapsed: TimeInterval) {
        guard fadingPlayer == nil, !overlapHandoffInProgress else { return }
        // Repeat-one replays this song: no fade, no handoff to the next one.
        guard repeatMode != .one else { return }
        guard wantsToPlay, let song = current?.song else { return }
        let mode = AudioFXPreferences.mixTransitionMode
        guard mode != .off else { return }
        let total = duration > 1 ? duration : TimeInterval(song.duration ?? 0)
        let fadeSeconds = AudioFXPreferences.resolvedFadeOutSeconds(
            for: song, trackDuration: total)
        guard fadeSeconds > 0, total > fadeSeconds + 2 else { return }
        let remaining = total - elapsed
        guard remaining > 0, remaining <= fadeSeconds else { return }

        let nextItem = peekUpcoming(limit: 1).first
        if shouldKeepGapless(from: song, to: nextItem?.song) { return }

        if canBeginOverlapCrossfade(remaining: remaining, total: total) {
            beginOverlapCrossfade(fadeLength: remaining, mode: mode)
            return
        }

        // Fallback: single-stream fade-out (SharePlay / no next / tv audio path).
        let target = min(1.0, currentReplayGainVolume())
        let progress = Float(1 - (remaining / fadeSeconds))
        let curve = mode == .beatAligned
            ? MixTransition.equalPowerOut(progress: progress)
            : MixTransition.softOut(progress: progress)
        let faded = max(0.02, target * curve)
        if abs(player.volume - faded) > 0.012 {
            player.volume = faded
        }
    }

    /// Whether we can hand the outgoing track to a side player and start the next.
    private func canBeginOverlapCrossfade(remaining: TimeInterval, total: TimeInterval) -> Bool {
        #if os(tvOS)
        if tvUsingAudioPlayer { return false }
        #endif
        guard fadingPlayer == nil, !overlapHandoffInProgress else { return false }
        guard !sharePlayActive else { return false }
        guard !isRebuilding, rebuildDepth == 0, !isHandlingTrackEnd else { return false }
        guard seekEpoch == appliedSeekEpoch else { return false }
        guard wantsToPlay, isPlaying else { return false }
        guard total > remaining * 2 else { return false }
        guard peekUpcoming(limit: 1).first != nil else { return false }
        return true
    }

    /// Aura-style dual-player handoff: outgoing keeps playing on `fadingPlayer`
    /// while a new main AVQueuePlayer starts the next track fading in.
    /// Adapted from Aura `AudioPlayer.crossfadeIfDue` (GPL-3.0) — see NOTICE.
    private func beginOverlapCrossfade(
        fadeLength: TimeInterval,
        mode: AudioFXPreferences.MixTransitionMode
    ) {
        guard let next = peekUpcoming(limit: 1).first else { return }
        guard fadingPlayer == nil, !overlapHandoffInProgress else { return }

        let length = max(1, fadeLength)
        let outgoing = player
        let outgoingLevel = outgoing.volume
        DromeDiagnostics.logPlayer(
            "overlap crossfade → «\(next.song.title)» length=\(String(format: "%.1f", length))s")

        overlapHandoffInProgress = true
        volumeFadeGeneration &+= 1

        #if !os(tvOS)
        // The outgoing player must stop at its song's end — a queued next song
        // there would play underneath the incoming one.
        successorTask?.cancel()
        successorTask = nil
        for entry in window.dropFirst() {
            outgoing.remove(entry.playerItem)
        }
        window = Array(window.prefix(1))
        #endif
        outgoing.actionAtItemEnd = .pause

        // Detach observers from the outgoing player so its end does not advance again.
        unbindPlayerInstanceObservers()

        let incoming = AVQueuePlayer()
        configurePlayerInstance(incoming)
        player = incoming
        bindPlayerInstanceObservers()

        fadeInGain = 0
        applyAudioFXVolume()

        if let current {
            history.append(current)
            scrobbleSubmission(current.song)
        }
        consumeFromQueues(next)
        fadingPlayer = outgoing

        setCurrent(next, startPlaying: true)
        overlapHandoffInProgress = false

        let beatAligned = mode == .beatAligned
        crossfadeTask = Task { @MainActor [weak self] in
            // The next song is inserted async (EQ attach + first packets). Hold
            // the outgoing song at its level until the incoming one is really
            // playing — ramping on a schedule faded out into silence and then
            // the next song popped in at full volume on remote streams.
            var waited: TimeInterval = 0
            while waited < 8 {
                guard let self else { return }
                if Task.isCancelled {
                    self.endOverlapCrossfade()
                    return
                }
                if self.player.timeControlStatus == .playing, self.player.rate > 0.01,
                   self.player.currentItem?.status == .readyToPlay {
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
                waited += 0.05
            }
            // Blend over what's left of the outgoing song (short bloom if it
            // already ran out while we waited).
            var rampLength = length
            if waited > 0.1, let item = outgoing.currentItem {
                let left = item.duration.seconds - item.currentTime().seconds
                rampLength = left.isFinite ? min(length, max(0.5, left)) : length
            }
            if waited > 0.1 {
                DromeDiagnostics.logPlayer(String(
                    format: "overlap crossfade: incoming started after %.1fs → ramp %.1fs", waited, rampLength))
            }
            let steps = max(1, Int(rampLength * 20))
            for step in 1...steps {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self else { return }
                // Cancelled mid-ramp: still restore full gain (don't leave mute).
                if Task.isCancelled {
                    self.endOverlapCrossfade()
                    return
                }
                let t = Float(step) / Float(steps)
                let outCurve = beatAligned
                    ? MixTransition.equalPowerOut(progress: t)
                    : MixTransition.softOut(progress: t)
                let inCurve = beatAligned
                    ? MixTransition.equalPowerIn(progress: t)
                    : MixTransition.softIn(progress: t)
                outgoing.volume = outgoingLevel * outCurve
                self.fadeInGain = inCurve
                self.applyAudioFXVolume()
            }
            self?.endOverlapCrossfade()
        }
    }

    /// Stops the outgoing fade player and restores full incoming gain.
    private func endOverlapCrossfade() {
        crossfadeTask?.cancel()
        crossfadeTask = nil
        if let fading = fadingPlayer {
            fading.pause()
            fading.replaceCurrentItem(with: nil)
            if let queue = fading as? AVQueuePlayer {
                queue.removeAllItems()
            }
        }
        fadingPlayer = nil
        // Always reset — a cancelled mid-ramp task used to leave fadeInGain at 0
        // so applyAudioFXVolume kept the main player muted while "playing".
        let needsRestore = fadeInGain < 0.999 || player.volume <= 0.001
        fadeInGain = 1
        if needsRestore {
            applyAudioFXVolume()
        }
    }

    /// Same-album contiguous tracks stay gapless even when mix transitions are on.
    private func shouldKeepGapless(from a: Song?, to b: Song?) -> Bool {
        guard let a, let b else { return false }
        if let albumA = a.albumId, let albumB = b.albumId, !albumA.isEmpty, albumA == albumB {
            return true
        }
        return false
    }

    private func handleItemDidEnd(_ item: AVPlayerItem?) {
        #if os(tvOS)
        if tvUsingAudioPlayer { return }
        #endif
        guard let item, item === window.first?.playerItem else { return }
        guard let current, window.first?.queueItem.id == current.id else { return }
        #if !os(tvOS)
        guard iosActivePlaybackItemID == current.id else { return }
        // removeAllItems() during rebuild echoes didPlayToEndTime for the track
        // we already advanced away from — never queue a second advance from that.
        if isRebuilding || rebuildDepth > 0 {
            DromeDiagnostics.logPlayer("track ended during rebuild → ignored (spurious)")
            return
        }
        // The next song is already queued: AVQueuePlayer moves straight on to
        // it and handleCurrentItemChange does the bookkeeping.
        if window.count > 1, player.actionAtItemEnd == .advance {
            if player.currentItem === item, player.timeControlStatus == .paused {
                // It stopped on this song instead of moving on: the end beat the
                // queued next song in. Move on the normal way, now.
                DromeDiagnostics.logPlayer("track ended before the queued next song took → advance")
            } else {
                DromeDiagnostics.logPlayer("track ended → gapless hand-off")
                armGaplessEndWatch(endedQueueItemID: current.id)
                return
            }
        }
        #else
        if isRebuilding || rebuildDepth > 0 {
            pendingAdvanceAfterRebuild = true
            DromeDiagnostics.logPlayer("track ended during rebuild → deferred")
            return
        }
        #endif
        if repeatMode == .one {
            endOverlapCrossfade()
            player.seek(to: .zero)
            applyAudioFXVolume(animated: false)
            playCurrentWhenReady()
            scrobbleSubmission(current.song)
            return
        }
        // Sleep timer: finish this song, then stop (don't queue the next).
        if shouldPauseAtNaturalTrackEnd?() == true {
            #if !os(tvOS)
            iosActivePlaybackItemID = nil
            #endif
            scrobbleSubmission(current.song)
            DromeDiagnostics.logPlayer("track ended → sleep timer pause")
            pause()
            return
        }
        #if !os(tvOS)
        iosActivePlaybackItemID = nil
        #endif
        DromeDiagnostics.logPlayer("track ended → advance")
        advanceAfterCurrentEnds(playImmediately: wantsToPlay)
    }

    /// Start the next queued song on a fresh player item. Used for Next and
    /// natural end — never AVQueuePlayer.advance (races rebuild / Connect).
    private func advanceAfterCurrentEnds(playImmediately: Bool) {
        let extra = pendingNextCount
        pendingNextCount = 0
        advanceBy(1 + extra, playImmediately: playImmediately)
    }

    private func updateActionAtItemEnd() {
        // Advance by itself only into a queued (fully saved) next song;
        // otherwise didPlayToEndTime / Next → setCurrent does it.
        let action: AVPlayer.ActionAtItemEnd = window.count > 1 ? .advance : .pause
        if player.actionAtItemEnd != action {
            player.actionAtItemEnd = action
        }
    }

    private func handleQueueExhausted() {
        guard let finished = current else { return }
        scrobbleSubmission(finished.song)
        if repeatMode == .all, !fullContextSongs.isEmpty, let context {
            history.append(finished)
            if shuffleMode != .off {
                playShuffled(fullContextSongs, context: context)
            } else {
                play(fullContextSongs, startAt: 0, context: context)
            }
            return
        }
        history.append(finished)
        window.removeAll()
        // A refill may have won the race and already queued tracks — play those
        // instead of kicking off a second force-autoplay fetch.
        if let next = peekUpcoming(limit: 1).first {
            consumeFromQueues(next)
            setCurrent(next, startPlaying: true)
            ensureAutoplayBuffer()
            return
        }
        // Out of Rotation listening: library Infinite Shuffle never returns
        // these tracks, so reshuffle the same collection to keep the vibe.
        if sticksToOutOfRotationPool, autoplayEnabled, repeatMode == .off,
           !fullContextSongs.isEmpty, let context {
            setPlaybackIntent(true)
            if shuffleMode != .off {
                playShuffled(fullContextSongs, context: context, clearUserQueue: false)
            } else {
                play(fullContextSongs, startAt: 0, context: context, clearUserQueue: false)
            }
            return
        }
        // Catalogue previews stop cleanly — no Infinite Shuffle after Deezer.
        if finished.song.isPreview {
            player.pause()
            player.rate = 0
            setPlayhead(elapsed: duration)
            setPlaybackIntent(false)
            pushNowPlayingInfo()
            return
        }
        // Infinite Shuffle must keep going — never silently stop at the end.
        if autoplayEnabled, repeatMode == .off {
            setPlaybackIntent(true)
            setPlayhead(elapsed: duration)
            pushNowPlayingInfo()
            continueWithAutoplayIfNeeded(playImmediately: true)
            return
        }
        player.pause()
        player.rate = 0
        setPlayhead(elapsed: duration)
        setPlaybackIntent(false)
        pushNowPlayingInfo()
    }

    /// Regenerates the algorithmic (autoplay) tail without stopping playback.
    func rerollAutoplayQueue() {
        if !autoplayEnabled { autoplayEnabled = true }
        let contextIDs = Set(fullContextSongs.map(\.id))
        contextQueue.removeAll { item in
            item.isAutoplay || !contextIDs.contains(item.song.id)
        }
        if context?.kind == .mix {
            contextQueue.removeAll()
        }
        resyncUpcomingWindow()
        cancelAutoplayWork()
        if sticksToOutOfRotationPool {
            extendOutOfRotationContextIfNeeded(force: true)
        } else {
            maybeExtendWithAutoplay(force: true)
        }
    }

    // MARK: - Shuffle

    private func orderedForShuffle(_ songs: [Song]) -> [Song] {
        // Same stick rule as skip / Keep Playing — never empty an OOR pool.
        let excluded = sticksToOutOfRotationPool ? [] : rotation.excludedIDs
        let taste = TasteAffinity.build(
            ratings: ratings.ratings,
            seeds: Array(songs.prefix(40)),
            knownSongs: songs,
            memory: ratings.memory)
        return ShuffleEngine.order(songs, mode: shuffleMode,
                                   rating: { [weak self] in self?.ratings.rating(for: $0) ?? 0 },
                                   excluded: excluded,
                                   taste: taste)
    }

    private func reorderContextForShuffleChange() {
        guard !contextQueue.isEmpty || !originalContextOrder.isEmpty else { return }
        let remainingIDs = Set(contextQueue.map(\.id))
        switch shuffleMode {
        case .off:
            // Restore source order for items still queued; keep autoplay tail at the end.
            let restored = originalContextOrder.filter { remainingIDs.contains($0.id) }
            let extras = contextQueue.filter { item in !originalContextOrder.contains(where: { $0.id == item.id }) }
            contextQueue = restored + extras
        case .smart, .random:
            let excluded = sticksToOutOfRotationPool ? Set<String>() : rotation.excludedIDs
            let eligible = contextQueue.filter { !excluded.contains($0.song.id) }
            // Same as ShuffleEngine: if the whole remaining queue is OOR,
            // reshuffle it rather than emptying Up Next.
            let kept = eligible.isEmpty ? contextQueue : eligible
            let taste = TasteAffinity.build(
                ratings: ratings.ratings,
                seeds: kept.prefix(40).map(\.song),
                knownSongs: kept.map(\.song),
                memory: ratings.memory)
            let songs = ShuffleEngine.order(kept.map(\.song), mode: shuffleMode,
                                            rating: { [weak self] in self?.ratings.rating(for: $0) ?? 0 },
                                            excluded: excluded,
                                            taste: taste)
            var byID: [String: [QueueItem]] = Dictionary(grouping: kept, by: { $0.song.id })
            contextQueue = songs.compactMap { byID[$0.id]?.popLast() }
        }
        resyncUpcomingWindow()
    }

    // MARK: - Autoplay (Infinite Shuffle)

    /// True when the active collection is Out of Rotation (system playlist, a
    /// playlist marked out of rotation, or one that is entirely OOR). Library
    /// Infinite Shuffle excludes these tracks, so we must keep reshuffling
    /// this pool instead.
    private var sticksToOutOfRotationPool: Bool {
        var playingSystemOOR = false
        var playingMarkedPlaylist = false
        if case .playlist(let id)? = context?.kind {
            playingSystemOOR = id == rotation.playlist?.id
            playingMarkedPlaylist = rotation.isMarkedOutOfRotation(playlistID: id)
        }
        let allLowRated = !fullContextSongs.isEmpty
            && fullContextSongs.allSatisfy { (1...2).contains(ratings.rating(for: $0)) }
        return ShuffleEngine.sticksToOutOfRotationPool(
            allowsOutOfRotation: context?.allowsOutOfRotation == true,
            contextSongIDs: fullContextSongs.map(\.id),
            excludedIDs: rotation.excludedIDs,
            contextLabelIsOutOfRotation: context?.label == RotationManager.playlistName,
            playingSystemOutOfRotationPlaylist: playingSystemOOR,
            playingPlaylistMarkedOutOfRotation: playingMarkedPlaylist,
            allContextSongsLowRated: allLowRated)
    }

    /// Promote the system Out of Rotation playlist to `.outOfRotation` even when
    /// a caller passed `.playlist(id:)` — that mismatch was enough for skip /
    /// Keep Playing to drain the queue and jump into library Infinite Shuffle.
    private func normalizedPlaybackContext(
        _ context: PlaybackContext,
        songs: [Song]
    ) -> PlaybackContext {
        if context.allowsOutOfRotation { return context }
        if context.label == RotationManager.playlistName {
            return PlaybackContext(label: RotationManager.playlistName, kind: .outOfRotation)
        }
        if case .playlist(let id) = context.kind,
           let oorID = rotation.playlist?.id,
           id == oorID {
            return PlaybackContext(label: RotationManager.playlistName, kind: .outOfRotation)
        }
        if !songs.isEmpty,
           !rotation.excludedIDs.isEmpty,
           songs.allSatisfy({ rotation.excludedIDs.contains($0.id) }) {
            // Explicit play of an all-OOR collection — keep the original label
            // but honor OOR listening semantics via sticksToOutOfRotationPool.
            return context
        }
        return context
    }

    /// Keeps a healthy upcoming buffer whenever Infinite Shuffle is on.
    /// Call after jumps / play / advances so the last track never leaves an
    /// empty Up Next list.
    private func ensureAutoplayBuffer() {
        guard !applyingSharePlay, autoplayEnabled, repeatMode == .off, current != nil else { return }
        if current?.song.isPreview == true { return }
        if sticksToOutOfRotationPool {
            // Drop any library Infinite Shuffle fillers that attached before
            // we recognized this as OOR listening (short playlists + Keep Playing).
            let contextIDs = Set(fullContextSongs.map(\.id))
            let before = contextQueue.count
            contextQueue.removeAll { $0.isAutoplay && !contextIDs.contains($0.song.id) }
            if contextQueue.count != before {
                resyncUpcomingWindow()
            }
        }
        let upcoming = userQueue.count + contextQueue.count
        // Refill early — never wait until the queue is already empty.
        if upcoming < 8 {
            if sticksToOutOfRotationPool {
                extendOutOfRotationContextIfNeeded(force: upcoming < 3)
            } else {
                maybeExtendWithAutoplay(force: upcoming < 3)
            }
        }
    }

    /// Top up Up Next from the same Out of Rotation collection (smart/random
    /// shuffle), never from library Infinite Shuffle.
    ///
    /// Only queues tracks not yet heard this lap. When the lap is done,
    /// `handleQueueExhausted` reshuffles the whole collection.
    private func extendOutOfRotationContextIfNeeded(force: Bool = false) {
        guard !applyingSharePlay, autoplayEnabled, repeatMode == .off, current != nil else { return }
        let upcoming = userQueue.count + contextQueue.count
        if !force {
            guard upcoming < 8 else { return }
        }
        guard !fullContextSongs.isEmpty else { return }

        var excluding = Set(userQueue.map(\.song.id))
        excluding.formUnion(contextQueue.map(\.song.id))
        if let currentID = current?.song.id { excluding.insert(currentID) }
        excluding.formUnion(history.map(\.song.id))

        let unplayed = fullContextSongs.filter { !excluding.contains($0.id) }
        guard !unplayed.isEmpty else { return }

        let ordered = orderedForShuffle(unplayed)
        let need = max(8 - upcoming, force ? 5 : 1)
        let addition = ordered.prefix(need).map { QueueItem(song: $0) }
        guard !addition.isEmpty else { return }
        contextQueue.append(contentsOf: addition)
        topUpWindow()
        broadcastSharePlayIfNeeded()
    }

    private func cancelAutoplayWork() {
        autoplayTask?.cancel()
        autoplayTask = nil
        autoplayGeneration += 1
    }

    /// Single serialized entry for empty-queue Infinite Shuffle continuation.
    /// Collapses concurrent `next()` + end-of-queue races into one fetch.
    private func continueWithAutoplayIfNeeded(playImmediately: Bool) {
        guard autoplayEnabled, repeatMode == .off else {
            if playImmediately {
                player.pause()
                player.rate = 0
                setPlaybackIntent(false)
                pushNowPlayingInfo()
            }
            return
        }

        if playImmediately, let next = peekUpcoming(limit: 1).first {
            consumeFromQueues(next)
            setCurrent(next, startPlaying: true)
            ensureAutoplayBuffer()
            return
        }

        if sticksToOutOfRotationPool, !fullContextSongs.isEmpty, let context {
            if playImmediately {
                setPlaybackIntent(true)
                if shuffleMode != .off {
                    playShuffled(fullContextSongs, context: context, clearUserQueue: false)
                } else {
                    play(fullContextSongs, startAt: 0, context: context, clearUserQueue: false)
                }
            } else {
                extendOutOfRotationContextIfNeeded(force: true)
            }
            return
        }

        guard autoplayProvider != nil else {
            if playImmediately {
                player.pause()
                player.rate = 0
                setPlaybackIntent(false)
                pushNowPlayingInfo()
            }
            return
        }

        // Replace any in-flight buffer refill so stale top-ups cannot rebuild
        // the window while we start the next track.
        cancelAutoplayWork()
        let generation = autoplayGeneration
        autoplayTask = Task { [weak self] in
            guard let self else { return }
            await self.forceAutoplayContinuation(playImmediately: playImmediately, generation: generation)
            if self.autoplayGeneration == generation {
                self.autoplayTask = nil
                self.ensureAutoplayBuffer()
            }
        }
    }

    private func maybeExtendWithAutoplay(force: Bool = false) {
        if sticksToOutOfRotationPool {
            extendOutOfRotationContextIfNeeded(force: force)
            return
        }
        if current?.song.isPreview == true { return }
        guard !applyingSharePlay, autoplayEnabled, repeatMode == .off, autoplayTask == nil,
              let provider = autoplayProvider, current != nil else { return }
        if !force {
            guard userQueue.count + contextQueue.count < 8 else { return }
        }

        let seeds = (history.suffix(8).map(\.song) + [current?.song].compactMap { $0 })
        var excluding = Set(history.suffix(60).map(\.song.id))
        excluding.formUnion(userQueue.map(\.song.id))
        excluding.formUnion(contextQueue.map(\.song.id))
        if let currentID = current?.song.id { excluding.insert(currentID) }

        let useNonstop = isNonstop
        let sessionSnapshot = nonstopSession
        autoplayGeneration += 1
        let generation = autoplayGeneration
        autoplayTask = Task { [weak self] in
            let songs: [Song]
            if useNonstop {
                songs = await provider.nonstopBatch(
                    seeds: seeds, excluding: excluding, session: sessionSnapshot, count: 20)
            } else {
                songs = await provider.nextBatch(seeds: seeds, excluding: excluding, count: 20)
            }
            guard let self else { return }
            guard !Task.isCancelled, self.autoplayGeneration == generation else { return }
            self.autoplayTask = nil
            guard !songs.isEmpty else { return }
            self.ratings.ingest(songs)
            self.contextQueue.append(contentsOf: songs.map { QueueItem(song: $0, isAutoplay: true) })
            if self.context == nil {
                self.context = PlaybackContext(label: "Autoplay", kind: .mix)
            }
            self.topUpWindow()
            self.broadcastSharePlayIfNeeded()
            // Keep topping up until the buffer is healthy.
            self.ensureAutoplayBuffer()
        }
    }

    private func forceAutoplayContinuation(playImmediately: Bool, generation: Int) async {
        // Defense in depth — never let a stale library refill win over OOR.
        if sticksToOutOfRotationPool, !fullContextSongs.isEmpty, let context {
            if playImmediately {
                setPlaybackIntent(true)
                if shuffleMode != .off {
                    playShuffled(fullContextSongs, context: context, clearUserQueue: false)
                } else {
                    play(fullContextSongs, startAt: 0, context: context, clearUserQueue: false)
                }
            } else {
                extendOutOfRotationContextIfNeeded(force: true)
            }
            return
        }

        guard let provider = autoplayProvider else {
            if playImmediately {
                player.pause()
                player.rate = 0
                setPlaybackIntent(false)
                pushNowPlayingInfo()
            }
            return
        }

        // Prefer anything queued while we were waiting to start this task.
        if playImmediately, let next = peekUpcoming(limit: 1).first {
            consumeFromQueues(next)
            setCurrent(next, startPlaying: true)
            ensureAutoplayBuffer()
            return
        }

        // Between songs nothing is playing, so iOS may suspend us mid-fetch.
        #if os(iOS)
        var backgroundID = UIBackgroundTaskIdentifier.invalid
        backgroundID = UIApplication.shared.beginBackgroundTask(withName: "drome.autoplay") {
            UIApplication.shared.endBackgroundTask(backgroundID)
            backgroundID = .invalid
        }
        defer {
            if backgroundID != .invalid { UIApplication.shared.endBackgroundTask(backgroundID) }
        }
        #endif
        let seeds = history.suffix(8).map(\.song) + [current?.song].compactMap { $0 }
        var songs: [Song] = []
        // Infinite Shuffle must not stop on one bad fetch (server blip, a
        // network hop, or a small library where the recent-history exclusion
        // leaves nothing). Retry with backoff, loosening the exclusion.
        for attempt in 0..<4 {
            if attempt > 0 {
                let delays: [UInt64] = [1, 3, 8]
                DromeDiagnostics.logPlayer("autoplay: empty batch → retry #\(attempt) in \(delays[attempt - 1])s")
                try? await Task.sleep(nanoseconds: delays[attempt - 1] * 1_000_000_000)
                guard !Task.isCancelled, autoplayGeneration == generation else { return }
                // Something got queued meanwhile (or the user moved on).
                if playImmediately, !wantsToPlay { return }
                if playImmediately, let next = peekUpcoming(limit: 1).first {
                    consumeFromQueues(next)
                    setCurrent(next, startPlaying: true)
                    return
                }
            }
            var excluding: Set<String> = []
            if let currentID = current?.song.id { excluding.insert(currentID) }
            if attempt < 2 {
                excluding.formUnion(history.suffix(attempt == 0 ? 60 : 15).map(\.song.id))
                excluding.formUnion(userQueue.map(\.song.id))
                excluding.formUnion(contextQueue.map(\.song.id))
            }
            if isNonstop {
                songs = await provider.nonstopBatch(
                    seeds: seeds, excluding: excluding, session: nonstopSession, count: 20)
            } else {
                songs = await provider.nextBatch(seeds: seeds, excluding: excluding, count: 20)
            }
            guard !Task.isCancelled, autoplayGeneration == generation else { return }
            if !songs.isEmpty { break }
        }
        guard !songs.isEmpty else {
            DromeDiagnostics.logIncident("autoplay: no songs after retries → pause", player: self)
            if playImmediately {
                player.pause()
                player.rate = 0
                setPlaybackIntent(false)
                pushNowPlayingInfo()
            }
            return
        }
        ratings.ingest(songs)
        contextQueue.append(contentsOf: songs.map { QueueItem(song: $0, isAutoplay: true) })
        if context == nil {
            context = PlaybackContext(label: "Autoplay", kind: .mix)
        }
        if playImmediately, let next = peekUpcoming(limit: 1).first {
            consumeFromQueues(next)
            setCurrent(next, startPlaying: true)
        } else {
            topUpWindow()
        }
        broadcastSharePlayIfNeeded()
    }

    private func drainLowRatedFromQueues(resyncWindow: Bool = true) {
        if CleanMode.skipsExplicit {
            userQueue.removeAll { CleanMode.skips($0.song) }
            contextQueue.removeAll { CleanMode.skips($0.song) }
        }
        guard PlaybackPreferences.skipLowRatedEverywhere else {
            if CleanMode.skipsExplicit, resyncWindow { resyncUpcomingWindow() }
            return
        }
        // Playing Out of Rotation on purpose — do not strip the queue down to
        // empty and fall into library Infinite Shuffle after the first song.
        if sticksToOutOfRotationPool { return }
        let contextIDs = Set(fullContextSongs.map(\.id))
        // If every remaining collection track is low-rated, this *is* OOR-style
        // listening even when the exclusion set hasn't refreshed yet — keep them.
        let remainingCollection = contextQueue.filter { contextIDs.contains($0.song.id) }
        if !remainingCollection.isEmpty,
           remainingCollection.allSatisfy({ (1...2).contains(ratings.rating(for: $0.song)) }) {
            // Still drop unrelated autoplay fillers that snuck in.
            contextQueue.removeAll { $0.isAutoplay && (1...2).contains(ratings.rating(for: $0.song)) }
            userQueue.removeAll { shouldSkipLowRated($0.song) }
            if resyncWindow { resyncUpcomingWindow() }
            return
        }
        userQueue.removeAll { shouldSkipLowRated($0.song) }
        contextQueue.removeAll { shouldSkipLowRated($0.song) }
        // Skip resync when the caller is about to rebuild the window entirely
        // (next / end-of-track) — mutating AVQueuePlayer twice races and crashes.
        if resyncWindow {
            resyncUpcomingWindow()
        }
    }

    /// Low-rated songs (when that setting is on) and, in strict Clean mode,
    /// explicit songs. A song the listener picks directly still plays.
    private func shouldSkipLowRated(_ song: Song) -> Bool {
        if CleanMode.skips(song) { return true }
        guard PlaybackPreferences.skipLowRatedEverywhere else { return false }
        // Explicit OOR listening: 1–2★ tracks are the collection, not skips.
        if sticksToOutOfRotationPool { return false }
        let r = ratings.rating(for: song)
        return (1...2).contains(r)
    }

    private func removeAutoplayTail() {
        contextQueue.removeAll(where: \.isAutoplay)
        resyncUpcomingWindow()
    }

    // MARK: - System integration

    private func configureAudioSession(force: Bool = false) {
        let session = AVAudioSession.sharedInstance()
        #if !os(tvOS)
        // Podcasts leave .spokenAudio sticky — never throttle past that, or
        // music keeps HFP and goes silent after ~1 buffer on Bluetooth.
        let stuckOnSpokenAudio = session.mode == .spokenAudio && !sharePlayActive
        let mustForce = force || stuckOnSpokenAudio
        // Re-setCategory on every stall recover used to glitch Bluetooth A2DP.
        if !mustForce, Date().timeIntervalSince(lastAudioSessionConfigAt) < 1.0 {
            activateSessionLoggingFailure(session)
            return
        }
        lastAudioSessionConfigAt = Date()
        #endif
        // One plain .playback session, in a jam or not — what Apple Music
        // uses. A mixable session (.mixWithOthers) is "secondary" audio that
        // FaceTime silences under the call; SharePlay already lets a normal
        // playback session run alongside FaceTime with smart volume.
        #if os(tvOS)
        try? session.setCategory(.playback, mode: .moviePlayback, options: [])
        #else
        // Always re-apply .playback/.default — podcasts leave .spokenAudio
        // sticky, which can force Bluetooth HFP and go silent after ~1 buffer.
        // Long-form policy, like Aura and Apple Music: the system treats this
        // as primary music (FaceTime/SharePlay ducks it, doesn't mute it).
        do {
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
        } catch {
            try? session.setCategory(
                .playback,
                mode: .default,
                options: [.allowBluetoothA2DP])
        }
        #endif
        activateSessionLoggingFailure(session)
    }

    /// `setActive` failing (another app holds a non-mixable session, a call,
    /// Siri) leaves AVPlayer refusing play with rate snapping back to 0 —
    /// log it instead of swallowing it, without repeating the same error.
    private func activateSessionLoggingFailure(_ session: AVAudioSession) {
        do {
            try session.setActive(true, options: [])
            lastAudioSessionActivationError = nil
        } catch {
            let summary = "\((error as NSError).domain)#\((error as NSError).code) \(error.localizedDescription)"
            if summary != lastAudioSessionActivationError {
                lastAudioSessionActivationError = summary
                DromeDiagnostics.logPlayer(
                    "audioSession setActive failed: \(summary) otherAudio=\(session.isOtherAudioPlaying)")
            }
        }
    }

    private func activateAudioSession() {
        // Force when clearing leftover podcast spokenAudio, or when the session
        // is no longer .playback after long suspend / other apps. Otherwise
        // throttle setCategory to avoid Bluetooth A2DP glitches.
        #if os(tvOS)
        configureAudioSession()
        #else
        let session = AVAudioSession.sharedInstance()
        let force = session.mode == .spokenAudio || session.category != .playback
        configureAudioSession(force: force)
        #endif
    }

    private func configureRemoteCommands() {
        nowPlaying.configureCommands()
        // Play must resume (not toggle) — the old playPause wiring paused
        // mid-buffer when CarPlay / lock screen re-sent Play.
        // Play / toggle also work with focus vacant (cold launch with a
        // restored queue, after the podcast player stops) — resume() claims it.
        nowPlaying.onPlay = { [weak self] in
            guard let self else { return }
            if self.jamBlocksUserTransport() { return }
            guard AudioFocus.shared.allowsRemotePlayback(for: .music) else { return }
            self.resume()
        }
        nowPlaying.onPause = { [weak self] in
            guard let self else { return }
            if self.jamBlocksUserTransport() { return }
            guard AudioFocus.shared.isOwner(.music) else { return }
            self.pause()
        }
        nowPlaying.onToggle = { [weak self] in
            guard let self else { return }
            if self.jamBlocksUserTransport() { return }
            guard AudioFocus.shared.allowsRemotePlayback(for: .music) else { return }
            self.playPause()
        }
        nowPlaying.onNext = { [weak self] in
            guard let self else { return }
            if self.jamBlocksUserTransport() { return }
            guard AudioFocus.shared.isOwner(.music) else { return }
            self.next()
        }
        nowPlaying.onPrevious = { [weak self] in
            guard let self else { return }
            if self.jamBlocksUserTransport() { return }
            guard AudioFocus.shared.isOwner(.music) else { return }
            self.previous()
        }
        nowPlaying.onSeek = { [weak self] time in
            guard let self else { return }
            if self.jamBlocksUserTransport() { return }
            guard AudioFocus.shared.isOwner(.music) else { return }
            self.seek(to: time)
        }
    }

    private func pushNowPlayingInfo() {
        // NowPlayingCenter no-ops / refuses to clear when podcast owns focus.
        nowPlaying.update(song: current?.song, elapsed: elapsed,
                          duration: duration, isPlaying: isPlaying)
    }

    private func loadArtwork(for song: Song) {
        let candidates = [
            song.coverArt,
            song.albumId,
            song.id,
        ].compactMap { $0 }.filter { !$0.isEmpty }

        let localURL: URL? = candidates.lazy
            .compactMap { self.downloads.localCoverURL(coverId: $0) }
            .first
        let coverSize = remoteAwareCoverSize
        let remoteURL: URL? = candidates.lazy
            .compactMap { self.client.coverArtURL(id: $0, size: coverSize) }
            .first
        guard let url = localURL ?? remoteURL else { return }

        if let cached = ImageLoader.shared.previewImage(for: url) {
            nowPlaying.setArtwork(cached, songID: song.id)
            pushNowPlayingInfo()
            if ImageLoader.shared.cachedImage(for: url) != nil { return }
        }

        Task { [weak self] in
            var image = await ImageLoader.shared.image(for: url)
            if image == nil {
                for id in candidates.dropFirst() {
                    guard let self else { break }
                    guard let alt = self.client.coverArtURL(id: id, size: self.remoteAwareCoverSize) else { continue }
                    image = await ImageLoader.shared.image(for: alt)
                    if image != nil { break }
                }
            }
            guard let self, self.current?.song.id == song.id, let image else { return }
            self.nowPlaying.setArtwork(image, songID: song.id)
            self.pushNowPlayingInfo()
        }
    }

    private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
        switch type {
        case .began:
            if sharePlayActive { return }
            // A stale "began" delivered as the app wakes from suspension has
            // no matching .ended; acting on it switched recovery off.
            // The reason key is iOS-only in the current SDKs (unavailable on tvOS).
            #if os(iOS)
            if #available(iOS 16.0, *),
               let raw = info[AVAudioSessionInterruptionReasonKey] as? UInt,
               AVAudioSession.InterruptionReason(rawValue: raw) == .appWasSuspended {
                DromeDiagnostics.logPlayer("interruption began (app was suspended) → ignored")
                return
            }
            #endif
            // Keep sticky wantsToPlay. Clearing it on began left Saturn paused
            // forever after AirPods route flaps that never delivered .ended /
            // .shouldResume (live report 2026-12-02).
            resumeAfterInterruption = wantsToPlay || isPlaying
            if !audioSessionInterrupted {
                interruptedOutputs = Self.currentOutputPorts
                interruptionBeganAt = Date()
                interruptionInvolvedCall = false
                interruptionRouteDisconnected = false
            }
            if activeCallPresent { interruptionInvolvedCall = true }
            #if os(iOS)
            if #available(iOS 17.0, *),
               let raw = info[AVAudioSessionInterruptionReasonKey] as? UInt,
               AVAudioSession.InterruptionReason(rawValue: raw) == .routeDisconnected {
                interruptionRouteDisconnected = true
            }
            #endif
            audioSessionInterrupted = true
            DromeDiagnostics.logPlayer(
                "interruption began resumeAfter=\(resumeAfterInterruption) \(diagnosticStateLine())")
            if resumeAfterInterruption {
                #if os(tvOS)
                tvAudio.pause()
                #endif
                player.pause()
                if isPlaying { isPlaying = false }
                persistSessionNow()
            }
        case .ended:
            let shouldResume = {
                if let optionsRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt {
                    return AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume)
                }
                return false
            }()
            // Prefer system shouldResume, but also resume sticky intent when the
            // option is missing — BT handoffs often omit it.
            let wantsResume = resumeAfterInterruption || wantsToPlay
            let canResume = wantsResume
                && (shouldResume || resumeAfterInterruption)
                && AudioFocus.shared.isOwner(.music)
                && current != nil
            let headphonesLeft = headphonesLeftDuringInterruption()
            let tookOver = anotherAppTookOver(
                endedOnScreen: UIApplication.shared.applicationState == .active)
            resumeAfterInterruption = false
            audioSessionInterrupted = false
            DromeDiagnostics.logPlayer(
                "interruption ended shouldResume=\(shouldResume) canResume=\(canResume) headphonesLeft=\(headphonesLeft) otherApp=\(tookOver)")
            // The system's .shouldResume beats our "another app took over"
            // guess (long alarms, Siri, VoIP without CallKit).
            if headphonesLeft || (tookOver && !shouldResume) {
                if wantsToPlay { pause() }
            } else if canResume {
                resume()
                retryResumeAfterInterruption()
            }
        @unknown default:
            break
        }
    }

    /// `.ended` often lands before the call has let go of the audio session,
    /// so the first play is refused — and in the background nothing else
    /// would try again until the app is opened. Keep the app alive briefly
    /// and retry a few times.
    private func retryResumeAfterInterruption() {
        #if os(iOS)
        var taskID = UIBackgroundTaskIdentifier.invalid
        taskID = UIApplication.shared.beginBackgroundTask(withName: "drome.resume") {
            UIApplication.shared.endBackgroundTask(taskID)
            taskID = .invalid
        }
        Task { @MainActor [weak self] in
            defer {
                if taskID != .invalid { UIApplication.shared.endBackgroundTask(taskID) }
            }
            for delay in [400, 1_200, 2_500] as [UInt64] {
                try? await Task.sleep(nanoseconds: delay * 1_000_000)
                guard let self, self.wantsToPlay, !self.audioSessionInterrupted,
                      self.current != nil else { return }
                if self.player.timeControlStatus == .playing, self.player.rate > 0.01 { return }
                if self.isRebuilding { continue }
                DromeDiagnostics.logPlayer("interruption resume retry after \(delay)ms \(self.diagnosticStateLine())")
                self.activateAudioSession()
                self.forceEngagePlayback(reason: "interruption-retry")
            }
        }
        #endif
    }

    /// AirPods / route flaps often skip interruption `.ended`. Clear the
    /// interrupted gate and re-engage when sticky intent still says play.
    private func clearInterruptedAndResumeIfNeeded(reason: String) {
        #if os(tvOS)
        return
        #else
        let wasInterrupted = audioSessionInterrupted
        let shouldResume = resumeAfterInterruption || wantsToPlay
        guard wasInterrupted || resumeAfterInterruption else { return }
        audioSessionInterrupted = false
        resumeAfterInterruption = false
        // Opening Drome is not a request to play: the foreground reseat
        // counts as "ended off screen" so the user presses Play themselves.
        if headphonesLeftDuringInterruption() || anotherAppTookOver(endedOnScreen: false) {
            DromeDiagnostics.logPlayer(
                "interruption cleared (\(reason)) but headphones left / another app took over → stay paused")
            if wantsToPlay { pause() }
            return
        }
        guard shouldResume, current != nil, AudioFocus.shared.isOwner(.music) else { return }
        DromeDiagnostics.logPlayer("interruption cleared (\(reason)) → resume")
        if !wantsToPlay { setPlaybackIntent(true) }
        activateAudioSession()
        let item = player.currentItem
        let empty = item?.isPlaybackBufferEmpty == true
        let ranges = loadedRangePairs(for: item)
        let position = recoveryElapsed()
        if PlaybackResilience.pausedWantingNeedsBufferRecovery(
            bufferEmpty: empty,
            playhead: position,
            loadedRanges: ranges)
        {
            scheduleStallRecovery(reason: "paused-wanting-underrun", force: true)
        } else {
            forceEngagePlayback(reason: "paused-wanting-\(reason)")
        }
        #endif
    }

    private func loadedRangePairs(
        for item: AVPlayerItem?
    ) -> [(start: TimeInterval, end: TimeInterval)] {
        guard let item else { return [] }
        return item.loadedTimeRanges.compactMap { value -> (TimeInterval, TimeInterval)? in
            let range = value.timeRangeValue
            guard range.start.isNumeric, range.duration.isNumeric else { return nil }
            let start = CMTimeGetSeconds(range.start)
            let end = start + CMTimeGetSeconds(range.duration)
            guard start.isFinite, end.isFinite, end > start else { return nil }
            return (start, end)
        }
    }

    #if !os(tvOS)
    /// "domain#code (underlying) description errorLog=…" for incident lines —
    /// enough to tell a decode error from a loader or network one.
    private static func failureSummary(_ error: NSError?, item: AVPlayerItem) -> String {
        var text = "no error"
        if let error {
            text = "\(error.domain)#\(error.code)"
            if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                text += " (\(underlying.domain)#\(underlying.code))"
            }
            text += " \(error.localizedDescription)"
        }
        if let event = item.errorLog()?.events.last {
            text += " errorLog=\(event.errorDomain)#\(event.errorStatusCode) \(event.errorComment ?? "")"
        }
        return text
    }

    /// One resilient rebuild before skipping a failed item. Avoids dumping the
    /// rest of a track after a long underrun killed the HTTP AVPlayerItem.
    @discardableResult
    private func recoverFailedItemOrSkip(reason: String) -> Bool {
        guard wantsToPlay, let current else {
            DromeDiagnostics.logPlayer("\(reason) → skip (no current)")
            advanceAfterCurrentEnds(playImmediately: wantsToPlay)
            return true
        }
        // Second failure while a rebuild is already in flight must NOT skip —
        // that race turned one bad packet into an immediate track change.
        if isRebuilding || rebuildDepth > 0 {
            DromeDiagnostics.logPlayer("\(reason) → ignored (rebuild in flight)")
            return false
        }
        let position = recoveryElapsed()
        if PlaybackResilience.shouldAdvanceNearEnd(position: position, duration: duration) {
            DromeDiagnostics.logPlayer("\(reason) near end → advance")
            advanceAfterCurrentEnds(playImmediately: wantsToPlay)
            return true
        }
        // Every byte is on the phone. If it was playing a moment ago it decoded
        // fine — a one-off AVPlayer failure, and the same file plays on a fresh
        // item — so rebuild from it. A copy that can't start, or fails again,
        // is bad or is an original iOS can't decode: fetch it again — as an
        // MP3 when it was the original — so the rebuild doesn't reuse it.
        if let item = player.currentItem, let key = loaderKey(of: item), trackLoader.isComplete(key: key) {
            let wasPlaying = item.status != .failed && playheadRecentlyAdvanced(within: 3)
            if wasPlaying, stallRebuildCountForTrack == 0 {
                DromeDiagnostics.logPlayer("\(reason) → saved copy was playing fine; rebuilding from it")
            } else {
                trackLoader.invalidate(key: key)
                currentLoaderBinding = nil
                let wasOriginal = TrackStreamLoader.variant(fromKey: key) == TrackStreamLoader.rawVariant
                if wasOriginal {
                    loaderForceTranscode.insert(current.song.id)
                }
                DromeDiagnostics.logPlayer(
                    "\(reason) → saved copy won't play; fetching \(wasOriginal ? "an MP3" : "it") again")
            }
        }
        if stallRebuildCountForTrack < PlaybackResilience.maxRebuildsPerTrack {
            DromeDiagnostics.logPlayer("\(reason) → resilient rebuild")
            rebuildFromCacheOrStream(position: position, reason: reason)
            return true
        }
        DromeDiagnostics.logPlayer("\(reason) → skip")
        advanceAfterCurrentEnds(playImmediately: wantsToPlay)
        return true
    }

    /// AVPlayer is waiting on bytes the loader is still fetching. A new player
    /// item would wait on the very same bytes (and a rebuild is what used to
    /// restart songs), so reconnect the download and keep the song where it
    /// is — it carries on by itself the moment the bytes land.
    private func handleLoaderStall(reason: String) -> Bool {
        guard let item = player.currentItem, item.status != .failed,
              let key = loaderKey(of: item),
              let status = trackLoader.status(key: key),
              !status.isComplete, !status.failed,
              status.starvedSince != nil || status.attempt > 0 else { return false }
        // AVPlayer still holds audio past the playhead: it's stuck for some
        // other reason, so let the normal recovery handle it.
        let ahead = PlaybackResilience.bufferAhead(
            playhead: recoveryElapsed(), loadedRanges: loadedRangePairs(for: item))
        guard ahead < 2 || item.isPlaybackBufferEmpty else { return false }
        lastStallRecoveryAt = Date()
        trackLoader.retryNow(reason: "player waiting (\(reason))")
        let stalledFor = (stallStartedAt ?? status.starvedSince).map { Date().timeIntervalSince($0) } ?? 0
        if stalledFor >= 4, !isSlowConnection {
            isSlowConnection = true
        }
        if Date().timeIntervalSince(lastLoaderStallLogAt) > 5 {
            lastLoaderStallLogAt = Date()
            let have = String(format: "%.1f", Double(status.downloadedBytes) / 1_048_576)
            DromeDiagnostics.logPlayer(
                "stall on download (\(reason)) \(Int(stalledFor))s have=\(have)MB try=\(status.attempt) "
                    + "err=\(status.lastError ?? "nil") → reconnect, keep item")
        }
        // Keep the transport engaged so it resumes the moment bytes land.
        if player.timeControlStatus == .paused || player.rate < 0.01 {
            player.automaticallyWaitsToMinimizeStalling = true
            player.play()
        }
        return true
    }

    private func isHardFailureReason(_ reason: String) -> Bool {
        PlaybackResilience.isHardFailure(reason)
    }

    private func scheduleStallRecovery(reason: String, force: Bool = false) {
        // The jam is waiting for everyone to buffer. A "paused but wanting"
        // kick would start this phone early and then seek to catch the group.
        if jamGateHolding { return }
        guard wantsToPlay, current != nil, !isRebuilding else { return }
        // Don't fight a real phone-call interruption; route/foreground clears
        // audioSessionInterrupted when AirPods omit interruption.ended.
        if audioSessionInterrupted, !reason.contains("underrun") { return }
        let hard = isHardFailureReason(reason)
        let piercesQuiet = PlaybackResilience.piercesRecoveryQuiet(reason)
        // Quiet period protects healthy buffering — never swallow hard failures
        // or the paused-wanting dead state after idle / session blips.
        if isInRecoveryQuietPeriod, !piercesQuiet { return }
        if !force, !hard, let started = stallStartedAt, Date().timeIntervalSince(started) < 2.5 {
            return
        }
        // Coalesce even forced recovers — playbackStalled used to fire every
        // ~400ms with force:true, cancelling the rebuild escalation forever.
        // Paused-wanting may retry sooner so a no-op first kick after idle
        // doesn't sit silent until the user pause/plays.
        let minInterval: TimeInterval = hard
            ? 1.0
            : (reason.contains("paused-wanting") ? 1.0 : (force ? 2.5 : 4.5))
        if Date().timeIntervalSince(lastStallRecoveryAt) < minInterval { return }
        stallRecoveryTask?.cancel()
        stallRecoveryTask = Task { [weak self] in
            // Give the buffer a moment on transient waits.
            if hard {
                try? await Task.sleep(nanoseconds: 200_000_000)
            } else if reason.contains("paused-wanting") {
                try? await Task.sleep(nanoseconds: 250_000_000)
            } else if !force {
                try? await Task.sleep(nanoseconds: 2_800_000_000)
            } else {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.performStallRecovery(reason: reason)
            }
        }
    }

    private func performStallRecovery(reason: String) {
        guard wantsToPlay, current != nil, !isRebuilding else { return }
        let hard = isHardFailureReason(reason)
        // Recovery scheduled before an interruption began must not fire into
        // it (live report 2026-12-04: force-played onto the speaker mid-flap).
        if audioSessionInterrupted, !hard, !reason.contains("underrun") { return }
        let piercesQuiet = PlaybackResilience.piercesRecoveryQuiet(reason)
        if isInRecoveryQuietPeriod, !piercesQuiet { return }

        // Playhead still moving ⇒ audio pipeline is alive. Bail out.
        if !hard, playheadRecentlyAdvanced(within: 2.0) {
            if player.timeControlStatus == .playing {
                clearStallRecoveryState(resetForcedResilient: false)
            }
            return
        }

        let item = player.currentItem
        if !hard,
           player.timeControlStatus == .playing,
           reason != "silent-buffer",
           item?.isPlaybackBufferEmpty != true {
            clearStallRecoveryState(resetForcedResilient: false)
            return
        }

        lastStallRecoveryAt = Date()
        let position = recoveryElapsed()
        DromeDiagnostics.logIncident(
            "stall-recover:\(reason) pos=\(Int(position))s softSeek=\(stallSoftSeekCount) rebuilds=\(stallRebuildCountForTrack)",
            player: self)

        // Near the end, advance — soft-seek/rebuild here restarts or clamps oddly.
        let ranges = player.currentItem.map { loadedRangePairs(for: $0) } ?? []
        let ahead = PlaybackResilience.bufferAhead(playhead: position, loadedRanges: ranges)
        if PlaybackResilience.shouldAdvanceNearEnd(
            position: position,
            duration: duration,
            reason: reason,
            bufferAhead: ahead)
        {
            DromeDiagnostics.logPlayer(
                "stall near end → advance (pos=\(Int(position))/\(Int(duration)) ahead=\(String(format: "%.1f", ahead))s)")
            clearStallRecoveryState(resetForcedResilient: false)
            advanceAfterCurrentEnds(playImmediately: wantsToPlay)
            return
        }

        // Waiting on the download, not a broken player: reconnect, don't rebuild.
        if handleLoaderStall(reason: reason) { return }

        // Sticky play intent + paused transport with a healthy buffer: force-play
        // first. Soft seeking / rebuilding a full buffer just thrashes the queue.
        // Empty buffer or playhead past loadedRanges is an underrun — fall through
        // to soft-seek / rebuild (Saturn: 121s playhead, ranges ending at 91s).
        var recoveryReason = reason
        if reason.contains("paused-wanting"),
           let item = player.currentItem,
           item.status == .readyToPlay {
            let ranges = loadedRangePairs(for: item)
            let needsBuffer = PlaybackResilience.pausedWantingNeedsBufferRecovery(
                bufferEmpty: item.isPlaybackBufferEmpty,
                playhead: position,
                loadedRanges: ranges)
            if needsBuffer {
                recoveryReason = reason.contains("underrun")
                    ? reason
                    : "paused-wanting-underrun"
                DromeDiagnostics.logPlayer(
                    "\(recoveryReason) bufEmpty=\(item.isPlaybackBufferEmpty) → buffer recovery")
            } else if pausedWantingForcePlayCount >= PlaybackResilience.maxPausedWantingForcePlays {
                // Force-plays already failed on this item; another one only
                // masks the stall from the escalation. Let it rebuild.
                armStallRebuildEscalation(position: position, reason: reason)
                return
            } else {
                pausedWantingForcePlayCount += 1
                // Short quiet only — paused-wanting pierces quiet, but keep a beat
                // so we don't thrash forceEngage on every tcs callback.
                beginRecoveryQuietPeriod(0.6)
                forceEngagePlayback(reason: reason)
                // Only escalate to a rebuild after repeated force-plays fail —
                // the buffer was already healthy, so silence+clear makes it worse.
                if pausedWantingForcePlayCount >= PlaybackResilience.maxPausedWantingForcePlays {
                    armStallRebuildEscalation(position: position, reason: reason)
                } else {
                    armPausedWantingRetry(position: position)
                }
                return
            }
        }

        // Soft seek at most once per stall episode. Further stalls / failed
        // items go to a cache-or-MP3 rebuild. Keep escalation on a separate
        // task so another playbackStalled can't cancel it.
        // Playing from the phone: a seek won't fix it, a fresh item might.
        let hasCachedFile = itemPlaysFromDisk(player.currentItem)
        let canSoftSeek = player.currentItem != nil
            && player.currentItem?.status != .failed
            && PlaybackResilience.canSoftSeek(
                softSeekCount: stallSoftSeekCount,
                rebuildCount: stallRebuildCountForTrack,
                reason: recoveryReason,
                hasCachedFile: hasCachedFile)

        if canSoftSeek {
            stallSoftSeekCount += 1
            beginRecoveryQuietPeriod(2.5)
            configureAudioSession(force: true)
            seek(to: position, clampToPartialSeekable: false)
            playCurrentWhenReady()
            armStallRebuildEscalation(position: position, reason: recoveryReason)
            return
        }

        rebuildFromCacheOrStream(position: position, reason: recoveryReason)
    }

    /// Follow-up rebuild if a soft seek didn't unstick playback.
    private func armStallRebuildEscalation(position: TimeInterval, reason: String) {
        if pausedWantingRetryPending {
            stallRebuildTask?.cancel()
            stallRebuildTask = nil
            pausedWantingRetryPending = false
        }
        guard stallRebuildTask == nil else { return }
        // Paused-wanting gets here only after force-plays already failed, so
        // don't sit silent for the full soft-seek grace period too.
        let pausedWanting = reason.contains("paused-wanting")
        let delayNs: UInt64 = pausedWanting ? 1_500_000_000 : 3_000_000_000
        stallRebuildTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                self.stallRebuildTask = nil
                guard self.wantsToPlay, !self.isRebuilding else { return }
                if self.isInRecoveryQuietPeriod {
                    // Soft seek / playhead jump extended quiet past this timer —
                    // re-arm so we don't abort recovery forever.
                    let delay = max(0.3, self.recoveryQuietUntil.timeIntervalSinceNow + 0.3)
                    self.stallRebuildTask = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        guard !Task.isCancelled else { return }
                        await MainActor.run {
                            guard let self else { return }
                            self.stallRebuildTask = nil
                            self.armStallRebuildEscalation(position: position, reason: reason)
                        }
                    }
                    return
                }
                // Soft seek jumps the playhead and used to look like "healthy
                // progress", aborting this rebuild while AV stayed paused with
                // an empty buffer (background stall sat silent for minutes).
                let item = self.player.currentItem
                // Paused-wanting: AVPlayer briefly reports rate=1 after each
                // refused force-play, so judge by the playhead instead.
                let stillStuck = PlaybackResilience.stallEscalationStillNeeded(
                    timeControlPlaying: self.player.timeControlStatus == .playing,
                    rate: Double(self.player.rate),
                    bufferEmpty: item?.isPlaybackBufferEmpty == true,
                    itemFailed: item?.status == .failed)
                    || (pausedWanting && !self.playheadRecentlyAdvanced(within: 1.5))
                guard stillStuck else { return }
                // One last force-play before tearing the queue down. Judge it
                // after AVPlayer settles: playImmediately sets rate=1 at once
                // and AVPlayer drops it back to 0 a beat later, so a same-tick
                // rate check always "passed" and this never rebuilt.
                if reason.contains("paused-wanting"),
                   item?.status == .readyToPlay,
                   item?.isPlaybackBufferEmpty == false {
                    self.forceEngagePlayback(reason: "\(reason)-pre-rebuild")
                    let songID = self.current?.song.id
                    self.stallRebuildTask = Task { [weak self] in
                        let ns = UInt64(PlaybackResilience.forcePlayVerifySeconds * 1_000_000_000)
                        try? await Task.sleep(nanoseconds: ns)
                        guard !Task.isCancelled else { return }
                        await MainActor.run {
                            guard let self else { return }
                            self.stallRebuildTask = nil
                            guard self.wantsToPlay, !self.isRebuilding,
                                  self.current?.song.id == songID else { return }
                            let running = self.player.timeControlStatus == .playing
                                && self.player.rate > 0.01
                            if running, self.playheadRecentlyAdvanced(within: 1.0) { return }
                            self.rebuildFromCacheOrStream(position: position, reason: "\(reason)-retry")
                        }
                    }
                    return
                }
                self.rebuildFromCacheOrStream(position: position, reason: "\(reason)-retry")
            }
        }
    }

    /// Re-kick paused-wanting without a destructive rebuild while force-plays remain.
    private func armPausedWantingRetry(position: TimeInterval) {
        guard stallRebuildTask == nil else { return }
        pausedWantingRetryPending = true
        stallRebuildTask = Task { [weak self] in
            // Wait past the short post-force quiet so the retry is not a no-op.
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                self.stallRebuildTask = nil
                self.pausedWantingRetryPending = false
                guard self.wantsToPlay, !self.isRebuilding else { return }
                guard !self.playheadRecentlyAdvanced(within: 1.5) else { return }
                let stillPaused = self.player.timeControlStatus == .paused
                    || self.player.rate < 0.01
                guard stillPaused else { return }
                self.performStallRecovery(reason: "paused-wanting")
                _ = position
            }
        }
    }

    private func clearStallRecoveryState(resetForcedResilient: Bool) {
        stallRecoveryTask?.cancel()
        stallRecoveryTask = nil
        stallRebuildTask?.cancel()
        stallRebuildTask = nil
        pausedWantingRetryPending = false
        // Soft clears (playhead advanced / healthy) must not cancel an in-flight
        // mid-track resume seek — that stranded recovery at 0:00. Track changes
        // pass resetForcedResilient and tear everything down.
        if resetForcedResilient || !isAwaitingRecoverySeek {
            deferredRecoverySeekTask?.cancel()
            deferredRecoverySeekTask = nil
            pendingRecoveryResumeAt = nil
            deferRebuildPlayback = false
            eagerFormatRebuildSeek = false
        }
        stallStartedAt = nil
        stallSoftSeekCount = 0
        pausedWantingForcePlayCount = 0
        silentBufferTicks = 0
        if resetForcedResilient {
            stallForcedResilient = false
            stallRebuildCountForTrack = 0
            skipEqualizerForTrack = false
            lastForceEngageRefusal = nil
            lastObservedPlayhead = -1
            lastPlayheadAdvanceAt = Date()
            recoveryQuietUntil = .distantPast
        }
    }

    private var isInRecoveryQuietPeriod: Bool {
        Date() < recoveryQuietUntil
    }

    private func beginRecoveryQuietPeriod(_ seconds: TimeInterval) {
        recoveryQuietUntil = Date().addingTimeInterval(seconds)
        silentBufferTicks = 0
    }

    private func playheadRecentlyAdvanced(within seconds: TimeInterval) -> Bool {
        Date().timeIntervalSince(lastPlayheadAdvanceAt) < seconds
    }

    private func notePlayheadProgress(_ seconds: TimeInterval) {
        if lastObservedPlayhead < 0 {
            lastObservedPlayhead = seconds
            lastPlayheadAdvanceAt = Date()
            return
        }
        // Forward progress of ≥0.3s counts as healthy playback — but only while
        // actually playing. Waiting/paused time jumps (FLAC probe quirks) must
        // not look like healthy audio or they'll poison stall recovery.
        if PlaybackResilience.playheadAdvanced(previous: lastObservedPlayhead, next: seconds) {
            if player.timeControlStatus == .playing, player.rate > 0.01 {
                lastPlayheadAdvanceAt = Date()
                stallStartedAt = nil
                // Something really played, so the next refusal is track-specific again.
                if seconds > 2, consecutiveUnplayableSkips > 0 { consecutiveUnplayableSkips = 0 }
            }
            lastObservedPlayhead = seconds
        } else if abs(seconds - lastObservedPlayhead) > 1.5 {
            lastObservedPlayhead = seconds
            // Only quiet recovery for jumps we caused (seek / rebuild).
            if seekEpoch != appliedSeekEpoch || isRebuilding {
                lastPlayheadAdvanceAt = Date()
                beginRecoveryQuietPeriod(2.0)
            }
        }
    }

    /// Wall-clock probe so frozen AVPlayer timebases still get health checks.
    private func startPlaybackHealthProbe() {
        healthProbeCancellable?.cancel()
        healthProbeCancellable = Timer.publish(every: 0.5, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self, self.wantsToPlay, !self.isRebuilding else { return }
                if self.isAwaitingRecoverySeek { return }
                let seconds = self.player.currentTime().seconds
                guard seconds.isFinite, seconds >= 0 else {
                    self.checkPlaybackHealth()
                    return
                }
                self.notePlayheadProgress(seconds)
                self.checkPlaybackHealth()
                self.checkOutputSilence()
            }
    }

    /// Diagnostics only: AVPlayer can report rate=1 with a moving playhead
    /// while nothing reaches the speaker. Log it once per track so the next
    /// report says whether the samples were silent or the tap stopped running.
    private func checkOutputSilence() {
        guard player.timeControlStatus == .playing,
              let item = player.currentItem, item.audioMix != nil,
              let songID = current?.song.id
        else {
            lastMeterRenderedMs = nil
            return
        }
        let meter = EqualizerProcessor.shared.meter
        defer { lastMeterRenderedMs = meter.renderedMs }
        guard silentOutputLoggedSongID != songID else { return }
        let elapsed = player.currentTime().seconds
        guard elapsed.isFinite, elapsed > 8 else {
            tapIdleTicks = 0
            return
        }
        if let last = lastMeterRenderedMs, meter.renderedMs == last {
            tapIdleTicks += 1
        } else {
            tapIdleTicks = 0
        }
        let source = (item.asset as? AVURLAsset).map { DromeDiagnostics.redactedURL($0.url) } ?? "?"
        if tapIdleTicks >= 8 {
            silentOutputLoggedSongID = songID
            DromeDiagnostics.logIncident(
                "output tap idle 4s while playing srcErrors=\(meter.sourceErrors) source=\(source)", player: self)
        } else if meter.silentRunMs < 1000, EqualizerProcessor.shared.eqMeter.silentRunMs >= 6000 {
            silentOutputLoggedSongID = songID
            DromeDiagnostics.logIncident(
                "EQ output silent \(EqualizerProcessor.shared.eqMeter.silentRunMs / 1000)s while the song has sound source=\(source)",
                player: self)
        } else if meter.silentRunMs >= 6000 {
            silentOutputLoggedSongID = songID
            DromeDiagnostics.logIncident(
                "output silent \(meter.silentRunMs / 1000)s while playing srcErrors=\(meter.sourceErrors) source=\(source)",
                player: self)
        }
    }

    /// Detect truly stuck playback. Never use `isPlaybackLikelyToKeepUp` alone.
    private func checkPlaybackHealth() {
        guard wantsToPlay, !isRebuilding, let item = player.currentItem else {
            silentBufferTicks = 0
            return
        }
        // Hard failures pierce the quiet period and a pending resume seek —
        // a failed item never becomes seekable, so waiting on it sat dead ~10 s.
        if item.status == .failed {
            silentBufferTicks = 0
            pendingRecoveryResumeAt = nil
            _ = recoverFailedItemOrSkip(reason: "failedToEnd")
            return
        }
        // Mid-track rebuild deliberately parks at 0 until seekWhenSeekable —
        // force-play / nested stall recovery here restarts the song and cancels
        // the pending resume seek.
        if isAwaitingRecoverySeek {
            silentBufferTicks = 0
            return
        }
        if audioSessionInterrupted {
            silentBufferTicks = 0
            return
        }
        #if !os(tvOS)
        // Paused on purpose while the first packets arrive — the ready-wait
        // has its own timeout. Treating it as "stuck" soft-seeked and rebuilt
        // slow-starting streams until they never started.
        if itemReadyCancellable != nil, item.status != .failed {
            silentBufferTicks = 0
            return
        }
        #endif
        let pausedWhileWanting = PlaybackResilience.isPausedWhileWanting(
            wantsToPlay: true,
            isPaused: player.timeControlStatus == .paused,
            rate: Double(player.rate))
        // Intent says play but AVPlayer is fully paused — the live-report
        // dead state. Kick even during post-rebuild quiet (idle session blips
        // used to sit silent until the user pause/played).
        if pausedWhileWanting {
            let threshold = PlaybackResilience.stuckTickThreshold(
                bufferEmpty: false, waiting: false, playingFrozen: false,
                pausedWhileWanting: true)
            // During quiet, react on the first confirming tick so idle dead
            // states don't wait an extra ~2s under the quiet umbrella.
            let needed = isInRecoveryQuietPeriod ? max(1, threshold / 2) : threshold
            silentBufferTicks += 1
            if silentBufferTicks >= needed {
                silentBufferTicks = 0
                let ranges = loadedRangePairs(for: item)
                let underrun = PlaybackResilience.pausedWantingNeedsBufferRecovery(
                    bufferEmpty: item.isPlaybackBufferEmpty,
                    playhead: recoveryElapsed(),
                    loadedRanges: ranges)
                let reason = underrun ? "paused-wanting-underrun" : "paused-wanting"
                DromeDiagnostics.logIncident("health-\(reason)", player: self)
                // Recovery does the (counted) force-play. A direct one here
                // flipped rate back to 1 just as the rebuild escalation
                // looked, so it kept standing down and a refused song sat
                // silent at 0:00 for 10+ s (live report 2026-12-06, «7 rings»).
                scheduleStallRecovery(reason: reason, force: true)
            }
            return
        }
        if isInRecoveryQuietPeriod {
            silentBufferTicks = 0
            return
        }
        let engaged = player.timeControlStatus == .playing
            || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            || player.rate > 0.01
        guard engaged else {
            silentBufferTicks = 0
            return
        }
        // Playhead moving but volume still at the silence+clear floor — the
        // "says playing / can't hear" report state. Skip while an overlap
        // bloom is intentionally holding fadeInGain near 0.
        if fadingPlayer == nil, !overlapHandoffInProgress, fadeInGain >= 0.999,
           PlaybackResilience.isMutedWhilePlaying(
            wantsToPlay: true,
            isEngaged: true,
            volume: player.volume,
            playheadAdvancing: playheadRecentlyAdvanced(within: 2.0)
           ) {
            silentBufferTicks = 0
            DromeDiagnostics.logIncident("health-muted-while-playing", player: self)
            restorePlayerOutputVolume()
            applyAudioFXVolume(animated: false)
            return
        }
        // Stuck fadeInGain after a cancelled overlap — unmute even if the
        // volume check above was skipped because fadeIn < 1.
        if fadingPlayer == nil, !overlapHandoffInProgress,
           fadeInGain < 0.5,
           playheadRecentlyAdvanced(within: 2.0),
           player.volume <= 0.05 {
            silentBufferTicks = 0
            DromeDiagnostics.logIncident(
                "health-stuck-fadeIn=\(String(format: "%.3f", fadeInGain))",
                player: self)
            endOverlapCrossfade()
            return
        }
        // Healthy if the clock is moving while actually playing.
        if playheadRecentlyAdvanced(within: 2.0) {
            silentBufferTicks = 0
            return
        }
        let bufferEmpty = item.isPlaybackBufferEmpty
        let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        let playingFrozen = player.timeControlStatus == .playing || player.rate > 0.01
        // Empty/waiting: recover after ~3s. Playing-but-frozen (classic BT
        // silence with a stale non-empty buffer): wait longer (~5s) to avoid
        // false positives during intentional slow buffering.
        let threshold = PlaybackResilience.stuckTickThreshold(
            bufferEmpty: bufferEmpty, waiting: waiting, playingFrozen: playingFrozen)
        if bufferEmpty || waiting || playingFrozen {
            silentBufferTicks += 1
            if silentBufferTicks >= threshold {
                silentBufferTicks = 0
                DromeDiagnostics.logIncident(
                    "health-stuck bufEmpty=\(bufferEmpty) waiting=\(waiting) playing=\(playingFrozen)",
                    player: self)
                scheduleStallRecovery(
                    reason: waiting ? "waiting" : "silent-buffer",
                    force: true)
            }
        } else {
            silentBufferTicks = 0
        }
    }

    private func rebuildFromCacheOrStream(position: TimeInterval, reason: String) {
        guard wantsToPlay, let song = current?.song else { return }
        // Instrumental trouble: fall back to the normal track first; the
        // ladder below then runs against that like any other rebuild.
        abandonSingAlongIfNeeded(reason: reason)
        // Direct server streams only (AirPlay / fallback): the first-byte /
        // no-buffer path uses the bitrate ladder instead of identical
        // rebuilds that abort the server's in-flight transcode. Saved-file
        // playback reconnects inside the loader instead.
        if !isLoaderItem(player.currentItem),
           reason.contains("ready-timeout") || reason.contains("first-byte")
            || awaitingFirstByte
        {
            escalateFirstBufferLadder(song: song, position: position, reason: reason)
            return
        }
        stallRebuildCountForTrack += 1
        // AVPlayer refusing a ready, buffered item: change something each
        // time, then move on — never force-play the same item forever.
        if PlaybackResilience.isPausedWantingRefusal(reason) {
            switch PlaybackResilience.pausedWantingRebuildStep(attempt: stallRebuildCountForTrack) {
            case .rebuildCompressed:
                // stallForcedResilient below picks the MP3 transcode for a
                // direct stream; a song on the loader is pinned to its copy,
                // so point an original at an MP3 explicitly.
                if let key = loaderKey(of: player.currentItem),
                   TrackStreamLoader.variant(fromKey: key) == TrackStreamLoader.rawVariant {
                    loaderForceTranscode.insert(song.id)
                    currentLoaderBinding = nil
                }
            case .rebuildCompressedDry:
                if !skipEqualizerForTrack {
                    DromeDiagnostics.logPlayer("paused-wanting ladder → rebuild without EQ")
                }
                skipEqualizerForTrack = true
            case .skipTrack:
                clearStallRecoveryState(resetForcedResilient: false)
                // A session we can't activate fails every track the same way —
                // skipping would silently burn through the queue. Pause instead.
                if let sessionError = lastAudioSessionActivationError {
                    DromeDiagnostics.logIncident(
                        "unplayable:\(reason) audio session unavailable (\(sessionError)) → pause",
                        player: self)
                    pause()
                    return
                }
                // The last track was refused too: the cause isn't the track.
                if PlaybackResilience.shouldPauseInsteadOfSkipping(
                    consecutiveUnplayableSkips: consecutiveUnplayableSkips)
                {
                    DromeDiagnostics.logIncident(
                        "unplayable:\(reason) again on the next track → pause", player: self)
                    consecutiveUnplayableSkips = 0
                    pause()
                    return
                }
                consecutiveUnplayableSkips += 1
                DromeDiagnostics.logIncident(
                    "unplayable:\(reason) after \(stallRebuildCountForTrack - 1) rebuilds → skip",
                    player: self)
                advanceAfterCurrentEnds(playImmediately: wantsToPlay)
                return
            }
        }
        if stallRebuildCountForTrack > PlaybackResilience.maxRebuildsPerTrack {
            DromeDiagnostics.logIncident(
                "circuit-break:\(reason) after \(stallRebuildCountForTrack) → slow-connection",
                player: self)
            clearStallRecoveryState(resetForcedResilient: false)
            isSlowConnection = true
            // Do NOT auto-skip on a slow pipe — surface UI, but keep trying
            // (slowly). Returning for good left "playing" dead air forever.
            let songID = song.id
            slowConnectionRetryTask?.cancel()
            slowConnectionRetryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self, !Task.isCancelled, self.wantsToPlay,
                      self.current?.song.id == songID,
                      !self.playheadRecentlyAdvanced(within: 3) else { return }
                self.slowConnectionRetryTask = nil
                self.stallRebuildCountForTrack = PlaybackResilience.maxRebuildsPerTrack - 1
                self.rebuildFromCacheOrStream(position: self.recoveryElapsed(), reason: "slow-retry")
            }
            return
        }
        // 2nd+ rebuild of a song that's entirely saved and still stalls: the
        // saved copy may be bad, so fetch it again (the 1st rebuild reuses
        // it). Skip for paused-wanting — the buffer was healthy. Never
        // touches the user's downloads.
        if let key = loaderKey(of: player.currentItem), trackLoader.isComplete(key: key),
           PlaybackResilience.shouldInvalidateCache(
            rebuildAttempt: stallRebuildCountForTrack, reason: reason)
        {
            trackLoader.invalidate(key: key)
        }
        let resumeAt = PlaybackResilience.recoveryElapsed(
            accurate: position, published: elapsed, pendingResume: pendingRecoveryResumeAt)
        logRebuildReason(
            "stall (\(reason)) #\(stallRebuildCountForTrack) pos=\(Int(resumeAt))s")
        stallRecoveryTask?.cancel()
        stallRecoveryTask = nil
        stallRebuildTask?.cancel()
        stallRebuildTask = nil
        pausedWantingRetryPending = false
        deferredRecoverySeekTask?.cancel()
        deferredRecoverySeekTask = nil
        stallSoftSeekCount = 0
        silentBufferTicks = 0
        // Force resilient URL selection for the rebuild (and rest of track).
        stallForcedResilient = true
        lastCellularCompressed = true
        beginRecoveryQuietPeriod(4.0)
        let resume = wantsToPlay
        // rebuildWindowStreaming attaches EQ asynchronously. For start-at-0
        // recoveries, let that Task kick play when it finishes. Mid-track
        // resumes stay paused until seekable covers the playhead — and must
        // defer the rebuildWindow auto-kick the same way format swaps do,
        // otherwise we audibly restart at 0:00 and cancel the resume seek
        // once the playhead "advances" from zero (Not Just On Christmas).
        if resumeAt > 0.5 {
            setPlayhead(elapsed: resumeAt)
            pendingRecoveryResumeAt = resumeAt
            deferRebuildPlayback = true
            let resumeSongID = song.id
            rebuildWindow(startPlaying: false)
            if resume { setPlaybackIntent(true) }
            deferredRecoverySeekTask?.cancel()
            deferredRecoverySeekTask = Task { @MainActor [weak self] in
                for _ in 0..<60 {
                    guard let self else { return }
                    if !self.isRebuilding, self.rebuildDepth == 0 { break }
                    try? await Task.sleep(for: .milliseconds(50))
                    if Task.isCancelled { return }
                }
                guard let self, !Task.isCancelled else { return }
                guard self.current?.song.id == resumeSongID else {
                    self.deferRebuildPlayback = false
                    self.pendingRecoveryResumeAt = nil
                    return
                }
                guard self.wantsToPlay else {
                    self.deferRebuildPlayback = false
                    self.pendingRecoveryResumeAt = nil
                    return
                }
                self.deferRebuildPlayback = false
                DromeDiagnostics.logPlayer(
                    String(
                        format: "stall rebuild resume seek → %.2fs play=%@",
                        resumeAt, resume ? "yes" : "no"))
                self.seekWhenSeekable(to: resumeAt, thenPlay: resume)
            }
        } else {
            pendingRecoveryResumeAt = nil
            deferRebuildPlayback = false
            rebuildWindow(startPlaying: resume)
            if resume { setPlaybackIntent(true) }
        }
    }

    private func noteFirstByteArrived() {
        guard awaitingFirstByte || isSlowConnection else { return }
        awaitingFirstByte = false
        isSlowConnection = false
        firstByteWatchTask?.cancel()
        firstByteWatchTask = nil
        DromeDiagnostics.logPlayer("first-byte arrived ladder=\(firstBufferLadderAttempt)")
    }

    private func armFirstByteWatch() {
        firstByteWatchTask?.cancel()
        awaitingFirstByte = true
        itemInsertedAt = Date()
        isSlowConnection = false
        firstByteWatchTask = Task { [weak self] in
            let timeout = PlaybackResilience.firstByteTimeoutSeconds
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.awaitingFirstByte, self.wantsToPlay else { return }
                let item = self.player.currentItem
                let hasBytes = (item?.loadedTimeRanges.isEmpty == false)
                guard !hasBytes else {
                    self.noteFirstByteArrived()
                    return
                }
                DromeDiagnostics.logPlayer(
                    "first-byte timeout \(Int(timeout))s ladder=\(self.firstBufferLadderAttempt)")
                self.scheduleStallRecovery(reason: "first-byte", force: true)
            }
        }
    }

    private func escalateFirstBufferLadder(song: Song, position: TimeInterval, reason: String) {
        firstBufferLadderAttempt += 1
        let baseline = forcedStreamBitRate ?? resilientMaxBitRate
        let next = PlaybackResilience.firstBufferLadderBitRate(
            attempt: firstBufferLadderAttempt, baseline: baseline)
        if let next {
            forcedStreamBitRate = next
            logRebuildReason(
                "first-buffer ladder #\(firstBufferLadderAttempt) → \(next)kbps (\(reason))")
            stallForcedResilient = true
            lastCellularCompressed = true
            beginRecoveryQuietPeriod(3.0)
            let resume = wantsToPlay
            rebuildWindow(startPlaying: false)
            if resume { setPlaybackIntent(true) }
            if position > 0.5 {
                seekWhenSeekable(to: position, thenPlay: resume)
            } else if resume {
                kickPlaybackIfNeeded()
            }
            armFirstByteWatch()
            return
        }
        // Final step: say "slow connection" and keep trying, slowly, from the
        // lowest bitrate. Never auto-skip.
        isSlowConnection = true
        DromeDiagnostics.logPlayer(
            "first-buffer ladder exhausted → slow-connection, retry in 15s \(song.id)")
        let songID = song.id
        slowConnectionRetryTask?.cancel()
        slowConnectionRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard let self, !Task.isCancelled, self.wantsToPlay,
                  self.current?.song.id == songID,
                  !self.playheadRecentlyAdvanced(within: 3) else { return }
            self.slowConnectionRetryTask = nil
            self.firstBufferLadderAttempt = 0
            self.stallForcedResilient = true
            self.beginRecoveryQuietPeriod(3.0)
            self.rebuildWindow(startPlaying: true)
            if self.usesDirectServerStream(for: song) {
                self.armFirstByteWatch()
            }
        }
    }
    #endif


    // MARK: - Scrobbling

    private func scrobbleNowPlaying(_ song: Song) {
        guard !song.isPreview else { return }
        Task { try? await client.scrobble(id: song.id, submission: false) }
    }

    private func scrobbleSubmission(_ song: Song) {
        guard !song.isPreview else { return }
        Task { try? await client.scrobble(id: song.id, submission: true) }
    }

    // MARK: - SharePlay

    // Every phone plays from its own server. `JamSessionReducer` decides what
    // to send and what to apply: host snapshots, guest adds, drift, handoff.
    // No AVPlaybackCoordinator — stall recovery stays local.

    func startSharePlay() {
        SharePlayRuntime.shared.startListening()
        SharePlayLauncher.start(from: self)
    }

    /// The launcher calls this before activating a new jam: our queue seeds it.
    /// Joining an existing FaceTime activity does not call this.
    func markSharePlayStartedHere() {
        jamWantsSeed = true
    }

    func setJamDisplayName(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        jamDisplayName = trimmed
        if jam.isLive {
            reduceJam(.rename(trimmed, now: Date()))
        }
    }

    func setJamAllowsGuestControl(_ allow: Bool) {
        reduceJam(.setGuestControl(allow, now: Date()))
    }

    func sendJamReaction(_ emoji: String) {
        reduceJam(.reaction(emoji, now: Date()))
    }

    func dismissJamEnded() {
        reduceJam(.dismissEnded)
    }

    func jamAddedByInitial(for song: Song) -> String? {
        guard jam.isLive || jam.phase == .ended else { return nil }
        guard let id = jam.addedByID(forContentID: jamContentID(for: song)) else { return nil }
        return jam.participants.first { $0.id == id }?.initial
            ?? jamParticipant(id: id)?.initial
    }

    func jamAddedByName(for song: Song) -> String? {
        guard jam.isLive || jam.phase == .ended else { return nil }
        guard let id = jam.addedByID(forContentID: jamContentID(for: song)) else { return nil }
        return jam.participants.first { $0.id == id }?.displayName
            ?? jam.names[id]
    }

    func jamCannotPlay(_ song: Song) -> Bool {
        jam.unplayable.contains(jamContentID(for: song))
    }

    /// Simulator / XCUITest chrome. No FaceTime session — the pill, participants,
    /// and added-by queue are enough to screenshot.
    func installSharePlayUITestMock() {
        jamRejoinTimeoutTask?.cancel()
        jamRejoinTimeoutTask = nil
        var state = JamSessionState()
        state.phase = .synced
        state.localID = "local"
        state.displayName = "You"
        state.startedHere = true
        state.participantIDs = ["local", "alex", "sam"]
        state.names = ["local": "You", "alex": "Alex", "sam": "Sam"]
        let current = JamTrackRef(
            serverID: "uitest-song",
            title: "UITest Track — Now Playing",
            artist: "UITest Artist",
            album: "UITest Album",
            addedByID: "local",
            contentID: JamTrackRef.contentID(title: "UITest Track — Now Playing", artist: "UITest Artist"))
        let alex = JamTrackRef(
            serverID: "uitest-jam-alex",
            title: "UITest Added By Alex",
            artist: "Alex Rivera",
            album: "UITest Album",
            addedByID: "alex",
            contentID: JamTrackRef.contentID(title: "UITest Added By Alex", artist: "Alex Rivera"))
        let sam = JamTrackRef(
            serverID: "uitest-jam-sam",
            title: "UITest Added By Sam",
            artist: "Sam Lee",
            album: "UITest Album",
            addedByID: "sam",
            contentID: JamTrackRef.contentID(title: "UITest Added By Sam", artist: "Sam Lee"))
        state.snapshot = JamPlaybackSnapshot(
            revision: 3,
            hostID: "local",
            current: current,
            upcoming: [alex, sam],
            position: 42,
            isPlaying: true,
            allowGuestControl: true,
            positionAt: Date())
        state.reactions = [JamReaction(id: "mock-fire", emoji: "🔥", senderID: "alex", at: Date())]
        state.gate = JamStartGate(
            revision: 3,
            contentID: current.contentID,
            position: 42,
            openedAt: Date(),
            readyIDs: ["local", "alex"],
            measuredLatency: 0.2,
            startAt: Date(),
            catchingUpIDs: ["sam"],
            didLateSeek: true)
        jamCatchUpRevision = 3
        jam = state
        userQueue = [alex, sam].map { ref in
            var song = Song(id: ref.serverID, title: ref.title)
            song.artist = ref.artist
            song.album = ref.album
            song.duration = 180
            return QueueItem(song: song)
        }
        contextQueue = []
        context = PlaybackContext(label: "Jam", kind: .mix)
        publishJamChrome()
    }

    func attachSharePlaySession(_ session: GroupSession<DromeListenTogether>) {
        joinSharePlay(session)
    }

    func leaveSharePlay() {
        reduceJam(.leave(now: Date()))
        let session = sharePlaySession
        detachSharePlayTransport()
        session?.leave()
        jamWantsSeed = false
    }

    private func jamParticipant(id: String) -> JamParticipant? {
        jam.participants.first { $0.id == id }
    }

    private func jamContentID(for song: Song) -> String {
        JamTrackRef.contentID(title: song.title, artist: song.displayArtist)
    }

    private func jamTrack(for song: Song, addedBy: String) -> JamTrackRef {
        JamTrackRef(
            serverID: song.id,
            title: song.title,
            artist: song.displayArtist,
            album: song.album,
            addedByID: addedBy,
            contentID: jamContentID(for: song))
    }

    private func jamBlocksUserTransport() -> Bool {
        guard jam.isLive, !applyingSharePlay, !jam.canControlPlayback else { return false }
        if jam.notice != JamSessionReducer.controlLockedNotice {
            jam.notice = JamSessionReducer.controlLockedNotice
            lastFlashedJamNotice = jam.notice
            sharePlayNotice = jam.notice
        }
        return true
    }

    private func jamArmRejoinIfBookmarked() {
        guard let bookmark = JamRejoinStore.load(now: Date()) else { return }
        reduceJam(.armRejoin(bookmark, now: Date()))
        jamRejoinTimeoutTask?.cancel()
        jamRejoinTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard let self, !Task.isCancelled,
                  self.sharePlaySession == nil, self.jam.rejoinArmed else { return }
            self.reduceJam(.rejoinTimedOut(now: Date()))
        }
    }

    private func jamNoteForeground() {
        SharePlayRuntime.shared.startListening()
        guard jam.isLive else { return }
        reduceJam(.foreground(now: Date()))
    }

    private func reduceJam(_ event: JamEvent) {
        let previousNotice = jam.notice
        let (next, effects) = JamSessionReducer.reduce(jam, event)
        jam = next
        publishJamChrome()
        if let notice = jam.notice, notice != previousNotice, notice != lastFlashedJamNotice {
            lastFlashedJamNotice = notice
            sharePlayNotice = notice
        }
        performJamEffects(effects)
    }

    private func publishJamChrome() {
        let live = jam.isLive
        if sharePlayActive != live { sharePlayActive = live }
        let count = max(jam.participantIDs.count, jam.participants.count)
        if sharePlayParticipantCount != count { sharePlayParticipantCount = count }
        if jamPhase != jam.phase { jamPhase = jam.phase }
        let people = jam.participants
        if jamParticipants != people { jamParticipants = people }
        if jamIsHost != jam.isHost { jamIsHost = jam.isHost }
        if jamStartedHere != jam.startedHere { jamStartedHere = jam.startedHere }
        if jamAllowsGuestControl != jam.allowsGuestControl { jamAllowsGuestControl = jam.allowsGuestControl }
        if jamReactions != jam.reactions { jamReactions = jam.reactions }
        if jamUnplayableContentIDs != jam.unplayable { jamUnplayableContentIDs = jam.unplayable }
    }

    private func performJamEffects(_ effects: [JamEffect]) {
        for effect in effects {
            switch effect {
            case .sendHello:
                sendJam(JamEnvelope(
                    messageID: UUID().uuidString,
                    kind: .hello,
                    senderID: jam.localID,
                    sentAt: Date(),
                    displayName: jam.displayName))
            case .sendSnapshot:
                sendPlayback(kind: .snapshot)
            case .sendRequestSnapshot:
                sendJam(JamEnvelope(
                    messageID: UUID().uuidString,
                    kind: .requestSnapshot,
                    senderID: jam.localID,
                    sentAt: Date()))
            case .sendHeartbeat:
                sendPlayback(kind: .heartbeat)
            case .sendReaction(let emoji):
                sendJam(JamEnvelope(
                    messageID: UUID().uuidString,
                    kind: .reaction,
                    senderID: jam.localID,
                    sentAt: Date(),
                    reaction: emoji))
            case .sendUnplayable(let contentID, let title):
                sendJam(JamEnvelope(
                    messageID: UUID().uuidString,
                    kind: .unplayable,
                    senderID: jam.localID,
                    sentAt: Date(),
                    trackTitle: title,
                    contentID: contentID))
            case .sendProposeAdd(let tracks):
                sendJam(JamEnvelope(
                    messageID: UUID().uuidString,
                    kind: .proposeAdd,
                    senderID: jam.localID,
                    sentAt: Date(),
                    tracks: tracks))
            case .sendProposeControl(let patch):
                sendJam(JamEnvelope(
                    messageID: UUID().uuidString,
                    kind: .proposeControl,
                    senderID: jam.localID,
                    sentAt: Date(),
                    control: patch))
            case .applyPlayback(let snapshot, let shouldSeek):
                applyJamPlayback(snapshot, shouldSeek: shouldSeek)
            case .seek(let time):
                guard !applyingSharePlay else { continue }
                applyingSharePlay = true
                self.seek(to: time, clampToPartialSeekable: false)
                applyingSharePlay = false
            case .setPlaying(let playing):
                if jamGateHolding, playing { continue }
                applyingSharePlay = true
                if playing { resume(bypassConnectGate: true) } else { pause() }
                applyingSharePlay = false
            case .scheduleElection(let delay):
                armJamElection(after: delay)
            case .cancelElection:
                jamElectionTask?.cancel()
                jamElectionTask = nil
            case .scheduleHeartbeat:
                armJamHeartbeat()
            case .cancelHeartbeat:
                jamHeartbeatTask?.cancel()
                jamHeartbeatTask = nil
            case .needsLocalSeed:
                publishLocalJamState()
            case .skipLocalPlayback:
                skipUnplayableLocally()
            case .persistBookmark:
                if let bookmark = JamRejoinStore.bookmark(from: jam, now: Date()) {
                    JamRejoinStore.save(bookmark)
                }
            case .clearBookmark:
                JamRejoinStore.clear()
            case .scheduleReactionPrune:
                armJamReactionPrune()
            case .sendReady(let revision, let contentID):
                sendJam(JamEnvelope(
                    messageID: UUID().uuidString,
                    kind: .ready,
                    senderID: jam.localID,
                    sentAt: Date(),
                    contentID: contentID,
                    gateRevision: revision))
            case .sendStart(let at, let revision, let contentID, let latency):
                sendJam(JamEnvelope(
                    messageID: UUID().uuidString,
                    kind: .start,
                    senderID: jam.localID,
                    sentAt: Date(),
                    contentID: contentID,
                    gateRevision: revision,
                    startAt: at,
                    latency: latency,
                    catchingUp: self.jam.gate?.catchingUpIDs))
            case .armGateTimeout(let delay):
                armJamGateTimeout(delay)
            case .cancelGateTimeout:
                jamGateTask?.cancel()
                jamGateTask = nil
            case .holdPlayback:
                beginJamGateHold()
            case .releasePlayback(let when, let position):
                scheduleJamStart(at: when, position: position)
            case .catchUpOnce(let position):
                performJamCatchUp(to: position)
            case .prefetch(let track):
                prefetchJamTrack(track)
            }
        }
    }

    private func detachSharePlayTransport() {
        sharePlaySessionTasks.forEach { $0.cancel() }
        sharePlaySessionTasks.removeAll()
        sharePlaySendTask?.cancel()
        sharePlaySendTask = nil
        sharePlaySeekTask?.cancel()
        sharePlaySeekTask = nil
        jamHeartbeatTask?.cancel()
        jamHeartbeatTask = nil
        jamElectionTask?.cancel()
        jamElectionTask = nil
        jamGateTask?.cancel()
        jamGateTask = nil
        jamGatePollTask?.cancel()
        jamGatePollTask = nil
        jamStartTask?.cancel()
        jamStartTask = nil
        jamGateHolding = false
        sharePlaySession = nil
        sharePlayMessenger = nil
        pendingJamSnapshot = nil
    }

    private func joinSharePlay(_ session: GroupSession<DromeListenTogether>) {
        if let old = sharePlaySession, old !== session {
            old.leave()
        }
        detachSharePlayTransport()
        jamRejoinTimeoutTask?.cancel()
        jamRejoinTimeoutTask = nil
        // Messenger has to exist before the join reducer sends hello / snapshot.
        sharePlaySession = session
        let messenger = GroupSessionMessenger(session: session)
        sharePlayMessenger = messenger
        jamOpenedNowPlaying = false

        sharePlaySessionTasks.append(Task { @MainActor [weak self] in
            for await (envelope, _) in messenger.messages(of: JamEnvelope.self) {
                guard let self, self.sharePlaySession === session else { return }
                self.reduceJam(.message(envelope, localPosition: max(0, self.accurateElapsed()), now: Date()))
            }
        })
        sharePlaySessionTasks.append(Task { @MainActor [weak self] in
            for await state in session.$state.values {
                guard let self, self.sharePlaySession === session else { return }
                switch state {
                case .waiting:
                    self.reduceJam(.waiting)
                case .joined:
                    self.reduceJam(.joinedTransport(now: Date()))
                case .invalidated(let reason):
                    let recoverable = self.jamInvalidationIsRecoverable(reason)
                    DromeDiagnostics.logPlayer("sharePlay ended recoverable=\(recoverable) \(reason)")
                    self.reduceJam(.invalidated(recoverable: recoverable, now: Date()))
                    self.detachSharePlayTransport()
                    return
                @unknown default:
                    break
                }
            }
        })
        sharePlaySessionTasks.append(Task { @MainActor [weak self] in
            for await participants in session.$activeParticipants.values {
                guard let self, self.sharePlaySession === session else { return }
                let ids = participants.map { $0.id.uuidString }
                self.reduceJam(.participants(ids, now: Date()))
            }
        })

        session.join()
        let localID = session.localParticipant.id.uuidString
        // A new FaceTime participant id is minted after relaunch. The bookmark
        // still says this phone was the host, so it should seed again.
        let resumeAsHost = jamWantsSeed || (jam.rejoinArmed && jam.rejoinHostID == jam.localID && !jam.localID.isEmpty)
        reduceJam(.join(
            localID: localID,
            displayName: jamDisplayName,
            startedHere: resumeAsHost,
            now: Date()))
        jamWantsSeed = false
        #if !os(tvOS)
        dropQueuedSuccessor(reason: "SharePlay")
        #endif
        DromeDiagnostics.logPlayer("sharePlay joined generation=\(jam.sessionGeneration) \(diagnosticStateLine())")
    }

    /// `State.invalidated` carries `any Error`. This SDK has no
    /// `GroupSession.InvalidationReason`. Cast and inspect the error.
    /// A system drop (the old `.systemInvalidated`, or a GroupSessionError
    /// whose description says the session failed) is the only reason to
    /// keep reconnecting. A finished call, a user leave, and any error we
    /// don't recognize end the jam.
    private func jamInvalidationIsRecoverable(_ reason: any Error) -> Bool {
        if jam.userLeft { return false }
        let nsError = reason as NSError
        let described = [
            String(describing: type(of: reason)),
            String(reflecting: reason),
            String(describing: reason),
            reason.localizedDescription,
            nsError.domain,
            "\(nsError.code)",
            nsError.localizedDescription,
        ].joined(separator: " ").lowercased()
        if described.contains("sessioninvalidated")
            || described.contains("sessionended")
            || described.contains("userinitiated") {
            return false
        }
        if described.contains("systeminvalidat")
            || described.contains("invalidated by the system")
            || described.contains("sessionfailed") {
            return true
        }
        return false
    }

    private func broadcastSharePlayIfNeeded() {
        guard jam.isLive, !applyingSharePlay else { return }
        sharePlaySendTask?.cancel()
        sharePlaySendTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, !Task.isCancelled else { return }
            self.publishLocalJamState()
        }
    }

    private func publishLocalJamState(attempt: Int = 0) {
        guard jam.isLive, !applyingSharePlay else { return }
        guard let song = current?.song else { return }
        let loading = isPlayerTransitioning
            || (wantsToPlay && player.currentItem?.status != .readyToPlay)
            || sharePlaySeekTask != nil
        if loading, attempt < 30 {
            sharePlaySendTask?.cancel()
            sharePlaySendTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let self, !Task.isCancelled else { return }
                self.publishLocalJamState(attempt: attempt + 1)
            }
            return
        }
        let currentTrack = jamTrack(for: song, addedBy: jam.addedByID(forContentID: jamContentID(for: song)) ?? jam.localID)
        let upcoming = peekUpcoming(limit: JamSessionReducer.maxUpcoming).map { item in
            self.jamTrack(
                for: item.song,
                addedBy: self.jam.addedByID(forContentID: self.jamContentID(for: item.song)) ?? self.jam.localID)
        }
        reduceJam(.localPublish(
            current: currentTrack,
            upcoming: upcoming,
            position: max(0, accurateElapsed()),
            isPlaying: wantsToPlay,
            now: Date()))
    }

    private func sendPlayback(kind: JamEnvelope.Kind) {
        guard let playback = jam.snapshot else { return }
        sendJam(JamEnvelope(
            messageID: UUID().uuidString,
            kind: kind,
            senderID: jam.localID,
            sentAt: Date(),
            playback: JamSessionReducer.trimmed(playback)))
    }

    private func sendJam(_ envelope: JamEnvelope, attempt: Int = 0) {
        guard let messenger = sharePlayMessenger, jam.isLive || envelope.kind == .hello else { return }
        let generation = jam.sessionGeneration
        let outgoing = envelope.trimmedForMessenger()
        Task { @MainActor [weak self] in
            do {
                try await messenger.send(outgoing)
            } catch {
                guard let self, self.jam.sessionGeneration == generation else { return }
                DromeDiagnostics.logPlayer("sharePlay send failed attempt=\(attempt) \(error.localizedDescription)")
                guard let delay = JamSessionReducer.retryDelay(afterFailedAttempt: attempt) else {
                    if self.sharePlayNotice == nil {
                        self.sharePlayNotice = "Having trouble syncing the jam. Still trying…"
                    }
                    return
                }
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard self.jam.sessionGeneration == generation else { return }
                self.sendJam(outgoing, attempt: attempt + 1)
            }
        }
    }

    private func armJamHeartbeat() {
        guard jamHeartbeatTask == nil else { return }
        let generation = jam.sessionGeneration
        jamHeartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(JamSessionReducer.heartbeatInterval * 1_000_000_000))
                guard let self, !Task.isCancelled, self.jam.sessionGeneration == generation, self.jam.isHost else { return }
                self.reduceJam(.heartbeatFired(
                    position: max(0, self.accurateElapsed()),
                    isPlaying: self.wantsToPlay,
                    now: Date()))
            }
        }
    }

    private func armJamElection(after delay: TimeInterval) {
        jamElectionTask?.cancel()
        let generation = jam.sessionGeneration
        jamElectionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.1, delay) * 1_000_000_000))
            guard let self, !Task.isCancelled, self.jam.sessionGeneration == generation else { return }
            self.reduceJam(.electionFired(now: Date()))
        }
    }

    private func armJamGateTimeout(_ delay: TimeInterval) {
        jamGateTask?.cancel()
        let generation = jam.sessionGeneration
        let revision = jam.gate?.revision
        jamGateTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.1, delay) * 1_000_000_000))
            guard let self, !Task.isCancelled, self.jam.sessionGeneration == generation,
                  self.jam.gate?.revision == revision, self.jam.gate?.startAt == nil else { return }
            self.reduceJam(.gateTimedOut(now: Date()))
        }
    }

    private func beginJamGateHold() {
        jamGateHolding = true
        jamStartTask?.cancel()
        jamStartTask = nil
        applyingSharePlay = true
        wantsToPlay = true
        isPlaying = true
        player.pause()
        #if os(tvOS)
        tvAudio.pause()
        #endif
        applyingSharePlay = false
        // Pausing stops the playhead observer, which is what reports "buffered".
        // Poll until the start instant, or until a late phone has seeked once.
        noteJamTransportIfNeeded()
        armJamGatePoll()
    }

    private func armJamGatePoll() {
        jamGatePollTask?.cancel()
        let generation = jam.sessionGeneration
        let revision = jam.gate?.revision
        jamGatePollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, !Task.isCancelled,
                      self.jam.sessionGeneration == generation,
                      self.jam.gate?.revision == revision,
                      let gate = self.jam.gate else { return }
                let catchingUp = gate.catchingUpIDs.contains(self.jam.localID) && !gate.didLateSeek
                guard gate.startAt == nil || catchingUp else { return }
                self.noteJamTransportIfNeeded()
            }
        }
    }

    private func scheduleJamStart(at when: Date, position: TimeInterval) {
        jamStartTask?.cancel()
        let generation = jam.sessionGeneration
        let revision = jam.gate?.revision
        jamStartTask = Task { @MainActor [weak self] in
            let wait = when.timeIntervalSinceNow
            if wait > 0.02 {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
            guard let self, !Task.isCancelled,
                  self.jam.sessionGeneration == generation,
                  self.jam.gate?.revision == revision else { return }
            self.jamGateHolding = false
            let playhead = max(0, self.accurateElapsed())
            if position > 0.4, abs(playhead - position) > 0.8 {
                self.applyingSharePlay = true
                self.seek(to: position, clampToPartialSeekable: false)
                self.applyingSharePlay = false
            }
            if self.jam.snapshot?.isPlaying == true {
                self.resume(bypassConnectGate: true)
            }
        }
    }

    private func performJamCatchUp(to position: TimeInterval) {
        let revision = jam.gate?.revision
        if jamCatchUpRevision == revision { return }
        jamCatchUpRevision = revision
        jamGateHolding = false
        jamStartTask?.cancel()
        jamStartTask = nil
        applyingSharePlay = true
        seek(to: max(0, position), clampToPartialSeekable: false)
        applyingSharePlay = false
        if jam.snapshot?.isPlaying == true {
            resume(bypassConnectGate: true)
        }
    }

    /// Buffer gate + next-track prefetch. Safe to call from the playhead tick.
    private func noteJamTransportIfNeeded() {
        guard jam.isLive else { return }
        if let gate = jam.gate {
            let item = player.currentItem
            let buffered = item.map { bufferedAheadSeconds($0) } ?? 0
            let ready = itemPlaysFromDisk(item) || buffered >= JamSessionReducer.gateBufferSeconds
            if ready {
                reduceJam(.localReady(revision: gate.revision, contentID: gate.contentID, now: Date()))
            }
        }
        let songDuration = duration > 1 ? duration : TimeInterval(current?.song.duration ?? 0)
        let allowed = JamSessionReducer.allowJamPrefetch(
            cellularOnly: ConnectivityMonitor.lastIsCellularOnly,
            lowData: ConnectivityMonitor.lastIsExpensive,
            wifiOnlyDownloads: PlaybackPreferences.wifiOnlyDownloads)
        reduceJam(.considerPrefetch(
            position: max(0, accurateElapsed()),
            duration: songDuration,
            allowed: allowed,
            now: Date()))
    }

    private func prefetchJamTrack(_ track: JamTrackRef) {
        guard JamSessionReducer.allowJamPrefetch(
            cellularOnly: ConnectivityMonitor.lastIsCellularOnly,
            lowData: ConnectivityMonitor.lastIsExpensive,
            wifiOnlyDownloads: PlaybackPreferences.wifiOnlyDownloads) else { return }
        #if os(tvOS)
        if let next = peekUpcoming(limit: 1).first,
           jamContentID(for: next.song) == track.contentID {
            tvCache.prefetch(next.song)
        }
        #else
        // The loader already fetches the next target ahead of playback.
        updateLoaderTargets()
        #endif
    }

    private func jamThroughput() -> Double? {
        #if os(tvOS)
        return nil
        #else
        return trackLoader.recentBytesPerSecond
        #endif
    }

    private func jamBitrateDecision() -> JamBitrateDecision {
        guard jam.isLive else { return .inherit }
        return JamSessionReducer.streamDecision(
            quality: PlaybackPreferences.jamStreamQuality,
            latency: jam.gate?.measuredLatency,
            throughputBytesPerSecond: jamThroughput(),
            cellularOnly: ConnectivityMonitor.lastIsCellularOnly)
    }

    private func armJamReactionPrune() {
        jamReactionPruneTask?.cancel()
        jamReactionPruneTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((JamSessionReducer.reactionTTL + 0.4) * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.reduceJam(.prune(now: Date()))
        }
    }

    private func flushPendingJamIfNeeded() {
        guard jam.isLive, let pending = pendingJamSnapshot,
              !applyingSharePlay, !isPlayerTransitioning else { return }
        let shouldSeek = pendingJamSnapshotSeek
        pendingJamSnapshot = nil
        applyJamPlayback(pending, shouldSeek: shouldSeek)
    }

    private func applyJamPlayback(_ snapshot: JamPlaybackSnapshot, shouldSeek: Bool) {
        guard jam.isLive else { return }
        if isPlayerTransitioning || applyingSharePlay {
            pendingJamSnapshot = snapshot
            pendingJamSnapshotSeek = shouldSeek
            return
        }
        guard let track = snapshot.current else {
            return
        }
        if jam.unplayable.contains(track.contentID) {
            reduceJam(.localUnplayable(contentID: track.contentID, title: track.title, now: Date()))
            return
        }
        let sameSong = current.map { jamContentID(for: $0.song) == track.contentID } ?? false
        if sameSong {
            applyingSharePlay = true
            if shouldSeek, let target = JamSessionReducer.correctedPosition(
                local: accurateElapsed(),
                position: snapshot.position,
                isPlaying: snapshot.isPlaying,
                positionAt: snapshot.positionAt,
                now: Date())
            {
                self.seek(to: target, clampToPartialSeekable: false)
            }
            if !jamGateHolding, snapshot.isPlaying != wantsToPlay {
                if snapshot.isPlaying { resume(bypassConnectGate: true) } else { pause() }
            }
            applyingSharePlay = false
            adoptJamUpcoming(snapshot)
            flushPendingJamIfNeeded()
            return
        }

        applyingSharePlay = true
        let revision = snapshot.revision
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.applyingSharePlay = false
                self.flushPendingJamIfNeeded()
            }
            guard let song = await self.resolveJamTrack(track) else {
                self.reduceJam(.localUnplayable(contentID: track.contentID, title: track.title, now: Date()))
                return
            }
            guard self.jam.isLive, self.jam.snapshot?.revision == revision else { return }
            self.cancelAutoplayWork()
            self.context = PlaybackContext(label: "Jam", kind: .mix)
            self.fullContextSongs = [song]
            self.originalContextOrder = []
            self.contextQueue = []
            self.userQueue.removeAll()
            self.history.removeAll()
            if snapshot.isPlaying {
                AudioFocus.shared.claim(.music)
                self.onWillStartPlayback?()
            }
            let holdForGroup = self.jam.gate?.startAt == nil && self.jam.gate != nil && snapshot.isPlaying
            self.setCurrent(QueueItem(song: song), startPlaying: false, allowLowRated: true)
            if holdForGroup {
                self.beginJamGateHold()
            } else if snapshot.isPlaying {
                self.resume(bypassConnectGate: true)
            } else {
                self.pause()
            }
            if !self.jamOpenedNowPlaying {
                self.jamOpenedNowPlaying = true
                NowPlayingPresenter.open()
            }
            if shouldSeek, !holdForGroup {
                self.seekIntoSharedSong(snapshot, songID: song.id)
            }
            let upcoming = await self.resolveJamTracks(snapshot.upcoming)
            guard self.current?.song.id == song.id else { return }
            self.applyingSharePlay = true
            self.userQueue = upcoming.map { QueueItem(song: $0) }
            self.fullContextSongs = [song] + upcoming
            self.resyncUpcomingWindow()
            self.applyingSharePlay = false
        }
    }

    private func seekIntoSharedSong(_ snapshot: JamPlaybackSnapshot, songID: String) {
        sharePlaySeekTask?.cancel()
        sharePlaySeekTask = Task { @MainActor [weak self] in
            defer { self?.sharePlaySeekTask = nil }
            for _ in 0..<80 {
                guard let self, !Task.isCancelled, self.current?.song.id == songID else { return }
                if !self.isRebuilding, self.rebuildDepth == 0,
                   self.player.currentItem?.status == .readyToPlay {
                    let target = JamSessionReducer.correctedPosition(
                        local: self.accurateElapsed(),
                        position: snapshot.position,
                        isPlaying: snapshot.isPlaying,
                        positionAt: snapshot.positionAt,
                        now: Date(),
                        ignoreBelow: 0.45,
                        staleAfter: 20) ?? snapshot.position
                    if target > 1.5 {
                        self.applyingSharePlay = true
                        self.seek(to: target, clampToPartialSeekable: false)
                        self.applyingSharePlay = false
                    }
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    private func adoptJamUpcoming(_ snapshot: JamPlaybackSnapshot) {
        let theirs = snapshot.upcoming.map(\.contentID)
        let ours = peekUpcoming(limit: JamSessionReducer.maxUpcoming).map { jamContentID(for: $0.song) }
        guard theirs != ours else { return }
        let revision = snapshot.revision
        Task { @MainActor [weak self] in
            guard let self else { return }
            let songs = await self.resolveJamTracks(snapshot.upcoming)
            guard self.jam.snapshot?.revision == revision,
                  self.current.map({ self.jamContentID(for: $0.song) }) == snapshot.current?.contentID
            else { return }
            self.applyingSharePlay = true
            self.userQueue = songs.map { QueueItem(song: $0) }
            self.contextQueue.removeAll()
            self.resyncUpcomingWindow()
            self.applyingSharePlay = false
        }
    }

    private func skipUnplayableLocally() {
        guard !isHandlingTrackEnd, !isRebuilding else { return }
        applyingSharePlay = true
        defer { applyingSharePlay = false }
        guard let upNext = peekUpcoming(limit: 8).first(where: {
            !jam.unplayable.contains(jamContentID(for: $0.song))
        }) else { return }
        if let current { history.append(current) }
        consumeFromQueues(upNext)
        setCurrent(upNext, startPlaying: wantsToPlay, allowLowRated: true)
    }

    private func resolveJamTracks(_ tracks: [JamTrackRef]) async -> [Song] {
        var songs: [Song] = []
        var seen = Set<String>()
        for track in tracks {
            guard let song = await resolveJamTrack(track) else {
                if !jam.unplayable.contains(track.contentID) {
                    jam.unplayable.append(track.contentID)
                    jamUnplayableContentIDs = jam.unplayable
                    sharePlayNotice = "“\(track.title)” isn’t in your library — skipped here."
                }
                continue
            }
            let key = jamContentID(for: song)
            if seen.insert(key).inserted {
                songs.append(song)
            }
        }
        return songs
    }

    /// Song ids are per server. Try the id, then title + artist, so a friend
    /// on another Navidrome account can still land on the same recording.
    private func resolveJamTrack(_ track: JamTrackRef) async -> Song? {
        if jam.unplayable.contains(track.contentID) { return nil }
        if let song = try? await client.song(id: track.serverID) { return song }
        let query = [track.title, track.artist].filter { !$0.isEmpty }.joined(separator: " ")
        guard !query.isEmpty else { return nil }
        let result = try? await client.search(query, artistCount: 0, albumCount: 0, songCount: 12)
        let titleKey = LibraryMatcher.normalize(track.title)
        let artistKey = LibraryMatcher.normalize(track.artist)
        return result?.songs.first { song in
            LibraryMatcher.normalize(song.title) == titleKey
                && (artistKey.isEmpty
                    || LibraryMatcher.normalize(song.displayArtist).contains(artistKey)
                    || artistKey.contains(LibraryMatcher.normalize(song.displayArtist)))
        }
    }

    static func sharePlayContentID(for song: Song) -> String {
        JamTrackRef.contentID(title: song.title, artist: song.displayArtist)
    }

    nonisolated static func sharePlayContentID(title: String, artist: String) -> String {
        // Keep the historical entry point. Identity folding lives on JamTrackRef
        // and matches LibraryMatcher.normalize.
        JamTrackRef.contentID(title: title, artist: artist)
    }
}
