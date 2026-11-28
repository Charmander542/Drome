import Foundation

/// Pure decision helpers for stall / silence recovery.
/// Kept free of AVFoundation so we can reason about thrash loops without a device.
enum PlaybackResilience {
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

    /// Whether the Nth rebuild should invalidate the on-disk stream cache.
    /// Invalidate from attempt 1 — mid-size truncated files passed the byte
    /// floor and got reused once, wasting a rebuild before the old >=2 rule.
    static func shouldInvalidateCache(rebuildAttempt: Int) -> Bool {
        rebuildAttempt >= 1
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
    static func recoveryElapsed(accurate: TimeInterval, published: TimeInterval) -> TimeInterval {
        if accurate >= 0.5 { return accurate }
        if published > 2.0 { return published }
        return max(0, max(accurate, published))
    }

    /// After `silence+clear` (volume ≈ 0), restore ReplayGain — never force 1.0.
    /// Returns `nil` when no write should happen (crossfade in progress, or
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

    /// Keep `lastCellularCompressed` aligned with the live item format so a
    /// later path notification does not spuriously rebuild.
    static func syncedCompressedFlag(
        currentStreamCompressed: Bool?,
        routeWantsCompressed: Bool
    ) -> Bool {
        currentStreamCompressed ?? routeWantsCompressed
    }

    /// Zero seek tolerance when the target is already inside a loaded range
    /// (or for recovery seeks). Keep slack only for user scrubs into gaps.
    static func seekToleranceSeconds(
        isFileURL: Bool,
        isRecovery: Bool,
        targetInsideLoadedRange: Bool
    ) -> TimeInterval {
        if isFileURL || isRecovery || targetInsideLoadedRange { return 0 }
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
    static func shouldAdvanceNearEnd(
        position: TimeInterval,
        duration: TimeInterval,
        threshold: TimeInterval = 2.5
    ) -> Bool {
        duration > 8 && position >= max(0, duration - threshold)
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

    /// Best duration for scrubber / remaining-time UI.
    ///
    /// Library tags and AVPlayer's non-precise MP3 estimates are often a few
    /// seconds short. Taking the max of known signals (and never reporting a
    /// duration behind the live playhead) stops the scrubber from showing
    /// "0 left" while audio is still playing.
    ///
    /// Wild AV over-estimates (broken Content-Length / live-ish streams) are
    /// capped relative to metadata so the bar doesn't stretch to nonsense.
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
                // Allow AV to stretch past the tag a bit (encoder delay, gapless
                // padding, integer-second truncation) but ignore absurd outliers.
                let cap = max(metadata + 30, metadata * 1.25)
                if reported <= cap {
                    best = max(best, reported)
                }
            } else {
                best = max(best, reported)
            }
        }

        // Playhead past every estimate means the file is longer than we thought.
        // Keep a short open tail so remaining doesn't read 0:00 / "0 left" for
        // several seconds of audio that is still playing. Require a real
        // baseline duration so an unknown track at 0:00 doesn't invent 1.25s.
        if best > 0.5, elapsed.isFinite, elapsed > 1, elapsed >= best - 0.05 {
            best = max(best, elapsed + 1.25)
        }
        return best
    }
}
