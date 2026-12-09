import Foundation

/// Pure decision helpers for stall / silence recovery / stream selection.
/// Kept free of AVFoundation so unit tests can compile this file alone.
enum PlaybackResilience {
    /// Outputs only the listener hears (or that they chose on purpose):
    /// headphones, Bluetooth, a car, USB audio, AirPlay. `AVAudioSession.Port`
    /// raw values, so this stays testable without AVFoundation.
    static let personalOutputPorts: Set<String> = [
        "Headphones", "BluetoothA2DPOutput", "BluetoothLE", "BluetoothHFP",
        "USBAudio", "CarAudio", "AirPlay",
    ]

    /// Headphones (etc.) went away and only the phone's own speaker is left:
    /// pause for real, like Apple Music. Otherwise music meant for AirPods
    /// sits "wanting to play", and the next reseat — opening the app — starts
    /// it out of the speaker. A hand-off to other headphones doesn't pause.
    static func shouldPauseWhenRouteLost(previousOutputs: [String], currentOutputs: [String]) -> Bool {
        let hadPersonal = previousOutputs.contains(where: personalOutputPorts.contains)
        let hasPersonal = currentOutputs.contains(where: personalOutputPorts.contains)
        return hadPersonal && !hasPersonal
    }

    /// Interruptions shorter than this (Siri, a timer chime) still resume.
    static let shortInterruptionSeconds: TimeInterval = 8

    /// After another app (YouTube, a video in Safari…) took the audio, stay
    /// paused instead of starting again the moment it lets go. Phone calls,
    /// short blips, AirPods route flaps, and interruptions that end while
    /// Drome is on screen still resume.
    static func shouldResumeAfterInterruption(
        duration: TimeInterval,
        involvedCall: Bool,
        appActive: Bool,
        routeDisconnected: Bool
    ) -> Bool {
        if involvedCall || appActive || routeDisconnected { return true }
        return duration < shortInterruptionSeconds
    }

    /// Reasons that must pierce post-rebuild quiet periods.
    /// Note: `network-regained` is intentionally NOT hard — flaky Tailscale
    /// regain storms were burning the rebuild circuit breaker and skipping tracks.
    static func isHardFailure(_ reason: String) -> Bool {
        reason == "failedToEnd"
            || reason == "current-item-failed"
            || reason == "item-failed-waiting"
            || reason == "ready-timeout-failed"
            || reason.hasPrefix("failed")
    }

    /// Quiet exists to ignore brief buffering after insert. The paused-wanting
    /// dead state (UI playing, AV rate=0) must still recover during that window —
    /// especially after long idle when the first kick's `play()` no-ops.
    static func piercesRecoveryQuiet(_ reason: String) -> Bool {
        if isHardFailure(reason) { return true }
        return reason.contains("paused-wanting")
    }

    /// After long suspend, `playImmediately` alone can leave rate=0 until a real
    /// pause→play cycle re-seats the transport (the user workaround).
    /// Use on the first stalled recovery attempt, or immediately when returning
    /// from background — not on a speculative first health nudge.
    static func shouldCyclePausePlayAfterForce(
        forcePlayAttempt: Int,
        reason: String
    ) -> Bool {
        if reason.contains("foreground") || reason.contains("become-active") {
            return true
        }
        return forcePlayAttempt >= 1
    }

    /// Minimum acceptable on-disk MP3 cache size for a track of `duration` seconds.
    static func minimumStreamCacheBytes(durationSeconds: Int?) -> Int {
        guard let duration = durationSeconds, duration > 15 else { return 48_000 }
        let eighth = (duration * 128_000 / 8) / 8
        return max(48_000, min(eighth, 400_000))
    }

    /// Whether a playhead sample counts as forward progress.
    static func playheadAdvanced(
        previous: TimeInterval,
        next: TimeInterval,
        minimumDelta: TimeInterval = 0.3
    ) -> Bool {
        next >= previous + minimumDelta
    }

    /// Tick threshold before declaring playback stuck.
    /// Empty/waiting recovers sooner; playing-but-frozen (BT silence) waits longer.
    /// `pausedWhileWanting` is the "UI says play, AVPlayer is paused" dead state.
    static func stuckTickThreshold(
        bufferEmpty: Bool,
        waiting: Bool,
        playingFrozen: Bool,
        pausedWhileWanting: Bool = false
    ) -> Int {
        if pausedWhileWanting { return 4 }          // ~2s — kick play() soon
        if bufferEmpty || waiting { return 6 }      // ~3s at 0.5s cadence
        if playingFrozen { return 10 }              // ~5s
        return 8
    }

    /// True when intent says play but the transport is fully stopped.
    static func isPausedWhileWanting(wantsToPlay: Bool, isPaused: Bool, rate: Double) -> Bool {
        wantsToPlay && isPaused && rate < 0.01
    }

    /// Max resilient rebuilds for one track before skipping.
    static let maxRebuildsPerTrack = 3

    /// Whether the Nth rebuild of a song should throw away its saved copy.
    /// Saved copies are byte-exact (the loader checks the length before it
    /// calls a song saved), so a stall on one is AVPlayer's, not the file's:
    /// the 1st rebuild reuses it and only a song that fails again is fetched
    /// fresh. A healthy-buffer `paused-wanting` refusal never refetches.
    static func shouldInvalidateCache(rebuildAttempt: Int, reason: String = "") -> Bool {
        if reason.contains("paused-wanting"), !reason.contains("underrun") {
            return false
        }
        return rebuildAttempt >= 2
    }

    /// Sticky play intent + paused transport with a ready buffer should force
    /// `playImmediately` instead of soft-seeking or tearing the queue down.
    static func shouldForcePlayImmediately(
        reason: String,
        itemReady: Bool,
        bufferEmpty: Bool
    ) -> Bool {
        reason.contains("paused-wanting")
            && !reason.contains("underrun")
            && itemReady
            && !bufferEmpty
    }

    /// How many force-play attempts before a paused-wanting episode may rebuild.
    static let maxPausedWantingForcePlays = 2

    /// Seconds to wait after a force-play before judging it. `playImmediately`
    /// sets rate=1 synchronously and AVPlayer drops it back to 0 a moment
    /// later, so checking the rate straight away always looked like success
    /// (Candy Cane Lane, 2026-12-03: force-played every second, never rebuilt).
    static let forcePlayVerifySeconds: TimeInterval = 1.2

    /// What a paused-wanting rebuild should change. AVPlayer refusing a ready,
    /// fully buffered item fails the same way every time, so each step must
    /// differ: first the server MP3 transcode, then also drop the EQ tap, then
    /// give up on the track rather than force-play forever.
    enum PausedWantingStep: Equatable {
        case rebuildCompressed
        case rebuildCompressedDry
        case skipTrack
    }

    /// Rebuilds before giving up on a refused track: one MP3, one MP3 without
    /// EQ. A third would repeat the second.
    static let maxPausedWantingRebuilds = 2

    static func pausedWantingRebuildStep(attempt: Int, maxRebuilds: Int = maxPausedWantingRebuilds) -> PausedWantingStep {
        if attempt > maxRebuilds { return .skipTrack }
        return attempt <= 1 ? .rebuildCompressed : .rebuildCompressedDry
    }

    /// After giving up on a refused track: skip once, but if the previous
    /// track was also refused (nothing has played since), the cause isn't
    /// the track — pause rather than silently skip through the queue.
    static func shouldPauseInsteadOfSkipping(consecutiveUnplayableSkips: Int) -> Bool {
        consecutiveUnplayableSkips >= 1
    }

    /// Healthy-buffer paused-wanting (AVPlayer refuses to run a ready item),
    /// as opposed to an underrun, which is a network problem.
    static func isPausedWantingRefusal(_ reason: String) -> Bool {
        reason.contains("paused-wanting") && !reason.contains("underrun")
    }

    /// Karaoke instrumental in trouble: give up on it (play the normal track)
    /// unless this is the first stall or refused play. Failed items and a
    /// companion that never sends a first byte don't get better by retrying
    /// the same file, and the MP3/no-EQ ladder doesn't apply to it.
    static func shouldAbandonSingAlong(
        reason: String, rebuildsSoFar: Int, awaitingFirstByte: Bool
    ) -> Bool {
        // A refused play right after a swap/seek is common over a slow link
        // (the new item isn't playable yet) — retry once, like a stall.
        if rebuildsSoFar >= 1 || awaitingFirstByte { return true }
        let hard = ["failed", "first-byte", "ready-timeout", "rebuild-stuck"]
        return hard.contains { reason.contains($0) }
    }

    /// Empty buffer / playhead past loaded ranges is an HTTP underrun — force
    /// playImmediately cannot refill a dead pipe (Saturn report: playhead 121s
    /// with loadedRanges ending at 91s and bufEmpty=true).
    static func pausedWantingNeedsBufferRecovery(
        bufferEmpty: Bool,
        playhead: TimeInterval,
        loadedRanges: [(start: TimeInterval, end: TimeInterval)]
    ) -> Bool {
        if bufferEmpty { return true }
        if loadedRanges.isEmpty { return playhead > 1.0 }
        return !loadedRangesContain(target: playhead, ranges: loadedRanges, slack: 1.0)
    }

    /// Soft-seek allowed only on the first stall of a fresh track.
    static func canSoftSeek(
        softSeekCount: Int,
        rebuildCount: Int,
        reason: String,
        hasCachedFile: Bool
    ) -> Bool {
        softSeekCount < 1
            && rebuildCount == 0
            && !hasCachedFile
            && !isHardFailure(reason)
    }

    /// Prefer the accurate transport clock captured at failure. Only fall back
    /// to the throttled UI playhead when AV still reports ~0 mid-track.
    /// `pendingResume` wins over a post-rebuild AV/UI zero while a deferred
    /// recovery seek is still in flight (stall rebuild used to lose 119s → 0).
    static func recoveryElapsed(
        accurate: TimeInterval,
        published: TimeInterval,
        pendingResume: TimeInterval? = nil
    ) -> TimeInterval {
        if let pending = pendingResume, pending > 0.5 {
            // Trust AV only once it has actually left the post-rebuild zero.
            if accurate >= max(2.0, pending - 1.5) { return accurate }
            return pending
        }
        if accurate >= 0.5 { return accurate }
        if published > 2.0 { return published }
        return max(0, max(accurate, published))
    }

    /// After `silence+clear` (volume ≈ 0), restore ReplayGain — never force 1.0.
    /// Returns `nil` when no write should happen (crossfade / ramp active, or
    /// volume already above the silence floor).
    static func replayGainRestoreTarget(
        currentVolume: Float,
        replayGainVolume: Float,
        preserveCrossfade: Bool
    ) -> Float? {
        if preserveCrossfade { return nil }
        // Only lift from the muted floor used by silence+clear.
        guard currentVolume <= 0.001 else { return nil }
        return min(1.0, max(0.15, replayGainVolume))
    }

    /// Mid-song FLAC upgrade after leaving cellular/resilient MP3. Defer to the
    /// next track (like downgrades) unless the current item is stalled/failed.
    static func shouldRebuildForLosslessUpgrade(
        wasCompressed: Bool,
        nowCompressed: Bool,
        itemFailed: Bool,
        stalledOrForcedResilient: Bool
    ) -> Bool {
        guard wasCompressed, !nowCompressed else { return false }
        return itemFailed || stalledOrForcedResilient
    }

    /// A Bluetooth connect/disconnect mid-song. Every format we play (local
    /// file, cached FLAC/MP3, raw or transcoded stream) plays fine over
    /// Bluetooth, so the MP3-for-Bluetooth preference waits for the next track.
    /// Tearing the item down mid-song loses the playhead — a transcoded stream
    /// often can't seek back to it and restarts the song. Only rebuild when
    /// the current item is already broken. AirPlay still rebuilds.
    static func shouldRebuildForBluetoothRouteChange(
        airPlayChanged: Bool,
        itemFailed: Bool,
        stalledOrForcedResilient: Bool
    ) -> Bool {
        if airPlayChanged { return true }
        return itemFailed || stalledOrForcedResilient
    }

    /// Keep `lastCellularCompressed` aligned with the live item format so a
    /// later path notification does not spuriously rebuild.
    static func syncedCompressedFlag(
        currentStreamCompressed: Bool?,
        routeWantsCompressed: Bool
    ) -> Bool {
        currentStreamCompressed ?? routeWantsCompressed
    }

    /// Exact seek tolerance only for local files or targets already inside a
    /// loaded range. Recovery seeks into unbuffered HTTP keep ~1s slack —
    /// exact seeks on transcoded streams with estimateContentLength can
    /// re-read from byte 0.
    static func seekToleranceSeconds(
        isFileURL: Bool,
        isRecovery: Bool,
        targetInsideLoadedRange: Bool
    ) -> TimeInterval {
        if isFileURL || targetInsideLoadedRange { return 0 }
        // Recovery into unbuffered HTTP still needs slack.
        _ = isRecovery
        return 1.0
    }

    /// Soft recovery can re-assert `play()` without seeking when the buffer
    /// already covers the resume point and the item is healthy.
    static func shouldPlayWithoutSeek(
        itemReady: Bool,
        bufferEmpty: Bool,
        targetInsideLoadedRange: Bool
    ) -> Bool {
        itemReady && !bufferEmpty && targetInsideLoadedRange
    }

    static func loadedRangesContain(
        target: TimeInterval,
        ranges: [(start: TimeInterval, end: TimeInterval)],
        slack: TimeInterval = 0.25
    ) -> Bool {
        for r in ranges {
            guard r.start.isFinite, r.end.isFinite, r.end > r.start else { continue }
            if target + slack >= r.start, target <= r.end + slack { return true }
        }
        return false
    }

    /// Late-track stalls should advance, not soft-seek/rebuild back into the song.
    ///
    /// Underruns with almost no buffer ahead get a wider window — soft-seeking
    /// ~10s from the end into a dead HTTP pipe (I'm On Fire 148/159) just sat
    /// paused-wanting until the user reopened the app.
    static func shouldAdvanceNearEnd(
        position: TimeInterval,
        duration: TimeInterval,
        threshold: TimeInterval = 2.5,
        reason: String = "",
        bufferAhead: TimeInterval? = nil
    ) -> Bool {
        guard duration > 8 else { return false }
        var effective = threshold
        let underrun = reason.contains("underrun")
            || reason.contains("playbackStalled")
            || reason.contains("stalled")
        if underrun {
            effective = max(effective, 12.0)
        }
        if let ahead = bufferAhead, ahead.isFinite, ahead < 1.0, underrun {
            effective = max(effective, 15.0)
        }
        return position >= max(0, duration - effective)
    }

    /// Seconds of loaded media still ahead of the playhead (0 if unknown/empty).
    static func bufferAhead(
        playhead: TimeInterval,
        loadedRanges: [(start: TimeInterval, end: TimeInterval)]
    ) -> TimeInterval {
        var best: TimeInterval = 0
        for r in loadedRanges {
            guard r.start.isFinite, r.end.isFinite, r.end > r.start else { continue }
            if playhead + 0.25 >= r.start, playhead <= r.end + 0.25 {
                best = max(best, r.end - playhead)
            }
        }
        return max(0, best)
    }

    /// Soft-seek escalation must not treat the seek's own playhead jump as
    /// healthy progress. Only a live playing transport cancels the rebuild.
    static func stallEscalationStillNeeded(
        timeControlPlaying: Bool,
        rate: Double,
        bufferEmpty: Bool,
        itemFailed: Bool
    ) -> Bool {
        if itemFailed { return true }
        if bufferEmpty { return true }
        if !timeControlPlaying { return true }
        return rate < 0.01
    }

    /// Whether a seekable window is far enough along to honor a recovery seek
    /// without clamping the target down to a few buffered seconds.
    static func seekableCovers(
        target: TimeInterval,
        seekableEnd: TimeInterval?,
        tolerance: TimeInterval = 1.5
    ) -> Bool {
        guard let end = seekableEnd, end.isFinite, end > 0 else { return false }
        return end + tolerance >= target
    }

    /// Playhead advancing while AVPlayer.volume is still at the mute floor —
    /// the live-report "says playing / can't hear" state.
    static func isMutedWhilePlaying(
        wantsToPlay: Bool,
        isEngaged: Bool,
        volume: Float,
        playheadAdvancing: Bool
    ) -> Bool {
        wantsToPlay && isEngaged && volume <= 0.001 && playheadAdvancing
    }

    /// Best duration for scrubber / remaining-time UI.
    static func reconciledDuration(
        metadata: TimeInterval,
        reported: TimeInterval?,
        elapsed: TimeInterval,
        current: TimeInterval
    ) -> TimeInterval {
        var best: TimeInterval = 0
        if current.isFinite, current > 0 { best = current }
        if metadata.isFinite, metadata > 0 { best = max(best, metadata) }

        if let reported, reported.isFinite, reported > 0 {
            if metadata.isFinite, metadata > 0 {
                let cap = max(metadata + 30, metadata * 1.25)
                if reported <= cap {
                    best = max(best, reported)
                }
            } else {
                best = max(best, reported)
            }
        }

        if best > 0.5, elapsed.isFinite, elapsed > 1, elapsed >= best - 0.05 {
            best = max(best, elapsed + 1.25)
        }
        return best
    }

    // MARK: - Library format / stream URL choice

    /// Library file is already lossy MP3/AAC — request `format=raw` / download
    /// so Navidrome sends static bytes with a real Content-Length (no ffmpeg).
    static func libraryIsAlreadyLossy(suffix: String?, contentType: String?) -> Bool {
        let s = (suffix ?? "").lowercased()
        let t = (contentType ?? "").lowercased()
        if s == "mp3" || s == "m4a" || s == "aac" || s == "mp4" { return true }
        if t.contains("mpeg") || t.contains("mp3") || t.contains("aac") || t.contains("mp4") {
            return true
        }
        return false
    }

    /// AirPlay / SharePlay keep a 320 kbps transcode only for lossless library
    /// files. Bluetooth / cellular / remote use the resilient bitrate instead.
    enum CompressedStreamKind: Equatable {
        case rawStatic
        case transcode(bitRate: Int)
    }

    static func compressedStreamKind(
        libraryAlreadyLossy: Bool,
        route: CompressedRoute,
        resilientBitRate: Int
    ) -> CompressedStreamKind {
        if libraryAlreadyLossy { return .rawStatic }
        switch route {
        case .airPlay, .sharePlay:
            return .transcode(bitRate: 320)
        case .bluetooth, .cellularOrRemote, .stallForced:
            return .transcode(bitRate: resilientBitRate)
        }
    }

    enum CompressedRoute: Equatable {
        case airPlay
        case sharePlay
        case bluetooth
        case cellularOrRemote
        case stallForced
    }

    // MARK: - First-buffer ladder

    /// Seconds with zero loaded bytes before escalating the first-buffer ladder.
    static let firstByteTimeoutSeconds: TimeInterval = 8

    /// Live-transcode bitrate steps after a no-first-byte timeout.
    /// Final `nil` means "download this song only" (device cache), not skip.
    static func firstBufferLadderBitRate(attempt: Int, baseline: Int) -> Int? {
        // attempt 0 = initial baseline (already tried)
        switch attempt {
        case 0: return baseline
        case 1: return min(160, baseline)
        case 2: return 128
        default: return nil // download-only / surface slow connection
        }
    }

    /// Whether to auto-skip after failed first-buffer attempts.
    /// Slow connections must NOT skip — surface UI instead.
    static func shouldAutoSkipAfterFirstBufferFailure(attempt: Int) -> Bool {
        _ = attempt
        return false
    }

    /// Pick a starting bitrate from a quick link probe.
    /// - Parameters:
    ///   - rttMs: round-trip milliseconds (nil = unknown)
    ///   - firstByteMs: time-to-first-byte (nil = unknown)
    ///   - baseline: cellular/remote default
    static func probedStartingBitRate(
        rttMs: Double?,
        firstByteMs: Double?,
        baseline: Int
    ) -> (bitRate: Int, reason: String) {
        let rtt = rttMs ?? -1
        let ttfb = firstByteMs ?? -1
        if ttfb > 2500 || rtt > 400 {
            return (128, "probe-slow ttfb=\(Int(ttfb))ms rtt=\(Int(rtt))ms")
        }
        if ttfb > 1200 || rtt > 200 {
            return (min(160, baseline), "probe-medium ttfb=\(Int(ttfb))ms rtt=\(Int(rtt))ms")
        }
        if rtt >= 0 || ttfb >= 0 {
            return (baseline, "probe-ok ttfb=\(Int(ttfb))ms rtt=\(Int(rtt))ms")
        }
        return (baseline, "probe-skipped baseline=\(baseline)")
    }

    /// Treat VPN (utun/ipsec / high RTT) like a remote host for resilient streaming.
    static func pathLooksLikeVPN(interfaceSummary: String) -> Bool {
        let s = interfaceSummary.lowercased()
        return s.contains("utun") || s.contains("ipsec") || s.contains("vpn")
            || s.contains("other") // NWPath often maps tunnel ifaces to `.other`
    }

    /// How long rebuild may await EQ `loadTracks` before inserting dry.
    /// Remote assets can hang indefinitely when the stream host is unreachable;
    /// local files should resolve quickly so they get a little more headroom.
    /// Remote gets 3s: until 2026-12-03 this timeout never actually fired
    /// (see `withDeadline`), so EQ always attached eventually. 1.2s dropped EQ
    /// on slow away links (~0.5s RTT); 3s keeps it and still bounds a hang.
    static func equalizerAttachTimeoutSeconds(isFileURL: Bool) -> TimeInterval {
        isFileURL ? 2.0 : 3.0
    }

    /// How long a song that went in without EQ (slow first bytes) keeps
    /// trying to get it before it starts. Past the loader's 10 s first-byte
    /// reconnect, so one slow server start doesn't cost the EQ.
    static let equalizerLateAttachSeconds: TimeInterval = 20

    /// Seconds before an unfinished rebuild is abandoned. Normal rebuilds take
    /// <0.3s and EQ attach is capped at 2s, so this only fires on a real hang.
    static let rebuildWatchdogSeconds: TimeInterval = 6

    // MARK: - Deadlines

    /// Run `work`, giving up after `seconds`. Returns `nil` on timeout (or if
    /// the caller is cancelled) and cancels `work`.
    ///
    /// Don't race a sleep inside `withTaskGroup` for this: a group can't
    /// return until every child finishes, so a child that ignores
    /// cancellation (AVAsset `loadTracks` on a dead network) blocks it
    /// forever. That left a rebuild stuck with item=nil on 2026-12-03.
    static func withDeadline<T>(
        seconds: TimeInterval,
        _ work: @escaping () async -> T
    ) async -> T? {
        let gate = DeadlineGate<T>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
                gate.install(continuation)
                let worker = Task { gate.finish(await work()) }
                gate.setWorker(worker)
                Task {
                    let ns = UInt64(max(seconds, 0.05) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: ns)
                    gate.finish(nil)
                }
            }
        } onCancel: {
            gate.finish(nil)
        }
    }
}

/// Resumes a continuation exactly once: with the work's value, or `nil` on
/// timeout / cancellation (which also cancels the work).
private final class DeadlineGate<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?
    private var worker: Task<Void, Never>?
    private var done = false
    /// Result that arrived before the continuation was installed.
    private var early: T??

    func install(_ continuation: CheckedContinuation<T?, Never>) {
        lock.lock()
        if let value = early {
            lock.unlock()
            continuation.resume(returning: value)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func setWorker(_ task: Task<Void, Never>) {
        lock.lock()
        let cancelNow = done
        if !done { worker = task }
        lock.unlock()
        if cancelNow { task.cancel() }
    }

    func finish(_ value: T?) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        let continuation = self.continuation
        self.continuation = nil
        let worker = self.worker
        self.worker = nil
        if continuation == nil { early = .some(value) }
        lock.unlock()
        if value == nil { worker?.cancel() }
        continuation?.resume(returning: value)
    }
}
