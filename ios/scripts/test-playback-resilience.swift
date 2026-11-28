#!/usr/bin/env swift
import Foundation

// Mirror of PlaybackResilience — keep in sync when changing policy.
// Run: swift ios/scripts/test-playback-resilience.swift

enum PlaybackResilience {
    static func isHardFailure(_ reason: String) -> Bool {
        reason == "failedToEnd"
            || reason == "current-item-failed"
            || reason == "item-failed-waiting"
            || reason == "ready-timeout-failed"
            || reason.hasPrefix("failed")
    }

    static func minimumStreamCacheBytes(durationSeconds: Int?) -> Int {
        guard let duration = durationSeconds, duration > 15 else { return 48_000 }
        let eighth = (duration * 128_000 / 8) / 8
        return max(48_000, min(eighth, 400_000))
    }

    static func playheadAdvanced(
        previous: TimeInterval,
        next: TimeInterval,
        minimumDelta: TimeInterval = 0.3
    ) -> Bool {
        next >= previous + minimumDelta
    }

    static func stuckTickThreshold(
        bufferEmpty: Bool,
        waiting: Bool,
        playingFrozen: Bool,
        pausedWhileWanting: Bool = false
    ) -> Int {
        if pausedWhileWanting { return 4 }
        if bufferEmpty || waiting { return 6 }
        if playingFrozen { return 10 }
        return 8
    }

    static func isPausedWhileWanting(wantsToPlay: Bool, isPaused: Bool, rate: Double) -> Bool {
        wantsToPlay && isPaused && rate < 0.01
    }

    static let maxRebuildsPerTrack = 3

    static func shouldInvalidateCache(rebuildAttempt: Int) -> Bool {
        rebuildAttempt >= 1
    }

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

    static func recoveryElapsed(accurate: TimeInterval, published: TimeInterval) -> TimeInterval {
        if accurate >= 0.5 { return accurate }
        if published > 2.0 { return published }
        return max(0, max(accurate, published))
    }

    static func replayGainRestoreTarget(
        currentVolume: Float,
        replayGainVolume: Float,
        preserveCrossfade: Bool
    ) -> Float? {
        if preserveCrossfade { return nil }
        guard currentVolume <= 0.001 else { return nil }
        return min(1.0, max(0.15, replayGainVolume))
    }

    static func shouldRebuildForLosslessUpgrade(
        wasCompressed: Bool,
        nowCompressed: Bool,
        itemFailed: Bool,
        stalledOrForcedResilient: Bool
    ) -> Bool {
        guard wasCompressed, !nowCompressed else { return false }
        return itemFailed || stalledOrForcedResilient
    }

    static func syncedCompressedFlag(
        currentStreamCompressed: Bool?,
        routeWantsCompressed: Bool
    ) -> Bool {
        currentStreamCompressed ?? routeWantsCompressed
    }

    static func seekToleranceSeconds(
        isFileURL: Bool,
        isRecovery: Bool,
        targetInsideLoadedRange: Bool
    ) -> TimeInterval {
        if isFileURL || isRecovery || targetInsideLoadedRange { return 0 }
        return 1.0
    }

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

    static func shouldAdvanceNearEnd(
        position: TimeInterval,
        duration: TimeInterval,
        threshold: TimeInterval = 2.5
    ) -> Bool {
        duration > 8 && position >= max(0, duration - threshold)
    }

    static func seekableCovers(
        target: TimeInterval,
        seekableEnd: TimeInterval?,
        tolerance: TimeInterval = 1.5
    ) -> Bool {
        guard let end = seekableEnd, end.isFinite, end > 0 else { return false }
        return end + tolerance >= target
    }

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
}

var failures = 0
func expect(_ cond: Bool, _ message: String) {
    if cond {
        print("PASS  \(message)")
    } else {
        failures += 1
        print("FAIL  \(message)")
    }
}

// --- Simulated scenarios ---

print("=== keepUp flicker must NOT look like hard failure ===")
expect(!PlaybackResilience.isHardFailure("silent-buffer"), "silent-buffer is soft")
expect(!PlaybackResilience.isHardFailure("waiting"), "waiting is soft")
expect(PlaybackResilience.isHardFailure("failedToEnd"), "failedToEnd is hard")
expect(!PlaybackResilience.isHardFailure("network-regained"), "network-regained is soft (won't burn circuit)")

print("=== playhead health ===")
expect(PlaybackResilience.playheadAdvanced(previous: 10, next: 10.4), "0.4s advance counts")
expect(!PlaybackResilience.playheadAdvanced(previous: 10, next: 10.1), "0.1s jitter ignored")

print("=== stuck thresholds (1s thrash prevention) ===")
expect(
    PlaybackResilience.stuckTickThreshold(bufferEmpty: false, waiting: false, playingFrozen: true) >= 10,
    "playing-frozen needs ≥5s before recover")
expect(
    PlaybackResilience.stuckTickThreshold(bufferEmpty: true, waiting: false, playingFrozen: false) == 6,
    "empty buffer recovers at ~3s")

print("=== corrupt cache loop ===")
expect(PlaybackResilience.shouldInvalidateCache(rebuildAttempt: 1), "1st rebuild nukes cache")
expect(PlaybackResilience.shouldInvalidateCache(rebuildAttempt: 2), "2nd rebuild still nukes cache")
expect(PlaybackResilience.maxRebuildsPerTrack == 3, "circuit breaker at 3")

print("=== soft seek policy ===")
expect(
    PlaybackResilience.canSoftSeek(softSeekCount: 0, rebuildCount: 0, reason: "waiting", hasCachedFile: false),
    "first wait can soft-seek")
expect(
    !PlaybackResilience.canSoftSeek(softSeekCount: 0, rebuildCount: 0, reason: "failedToEnd", hasCachedFile: false),
    "hard failure skips soft-seek")
expect(
    !PlaybackResilience.canSoftSeek(softSeekCount: 0, rebuildCount: 0, reason: "waiting", hasCachedFile: true),
    "cached file skips soft-seek → rebuild/cache path")

print("=== stub cache rejection ===")
expect(PlaybackResilience.minimumStreamCacheBytes(durationSeconds: nil) == 48_000, "default min 48KB")
expect(PlaybackResilience.minimumStreamCacheBytes(durationSeconds: 240) > 48_000, "long tracks need larger cache")
let stubSize = 20_000
expect(stubSize < PlaybackResilience.minimumStreamCacheBytes(durationSeconds: 180), "20KB stub rejected for 3min song")

// Simulate the old 1s thrash: keepUp flicker every 0.5s while playhead advances.
print("=== simulate old thrash vs new policy ===")
var ticks = 0
var playhead: TimeInterval = 0
var wouldRecover = false
for step in 0..<20 { // 10 seconds
    playhead += 0.5
    let keepUpFlicker = step % 2 == 0 // old bug used this
    let advanced = PlaybackResilience.playheadAdvanced(previous: playhead - 0.5, next: playhead)
    if !advanced && keepUpFlicker {
        ticks += 1
    } else if advanced {
        ticks = 0
    }
    if ticks >= 5 { wouldRecover = true }
}
expect(!wouldRecover, "advancing playhead never trips recovery despite keepUp flicker")

// Simulate true freeze: playhead stuck, buffer empty.
ticks = 0
wouldRecover = false
let frozen: TimeInterval = 42
var last = frozen
for _ in 0..<12 {
    let advanced = PlaybackResilience.playheadAdvanced(previous: last, next: frozen)
    let threshold = PlaybackResilience.stuckTickThreshold(
        bufferEmpty: true, waiting: false, playingFrozen: true)
    if !advanced {
        ticks += 1
        if ticks >= threshold { wouldRecover = true }
    }
}
expect(wouldRecover, "frozen playhead + empty buffer eventually recovers")

print("=== paused while wanting (live-report dead state) ===")
expect(
    PlaybackResilience.isPausedWhileWanting(wantsToPlay: true, isPaused: true, rate: 0),
    "want+paused+rate0 is dead state")
expect(
    !PlaybackResilience.isPausedWhileWanting(wantsToPlay: true, isPaused: false, rate: 1),
    "actually playing is not dead state")
expect(
    !PlaybackResilience.isPausedWhileWanting(wantsToPlay: false, isPaused: true, rate: 0),
    "user pause is not dead state")
expect(
    PlaybackResilience.stuckTickThreshold(
        bufferEmpty: false, waiting: false, playingFrozen: false, pausedWhileWanting: true) == 4,
    "paused-while-wanting recovers at ~2s")

// Simulate the live report: wantsToPlay, tcs=paused, full buffer, playhead stuck.
ticks = 0
wouldRecover = false
for _ in 0..<8 {
    let pausedWanting = PlaybackResilience.isPausedWhileWanting(
        wantsToPlay: true, isPaused: true, rate: 0)
    let threshold = PlaybackResilience.stuckTickThreshold(
        bufferEmpty: false, waiting: false, playingFrozen: false,
        pausedWhileWanting: pausedWanting)
    if pausedWanting {
        ticks += 1
        if ticks >= threshold { wouldRecover = true }
    }
}
expect(wouldRecover, "paused-while-wanting trips recovery within ~2s")

print("=== late-track recovery seek policy ===")
expect(
    PlaybackResilience.recoveryElapsed(accurate: 0, published: 180) == 180,
    "AV zero mid-track prefers published playhead")
expect(
    PlaybackResilience.recoveryElapsed(accurate: 181, published: 180) == 181,
    "healthy accurate playhead wins")
expect(
    PlaybackResilience.shouldAdvanceNearEnd(position: 208, duration: 210),
    "stall in last 2.5s advances")
expect(
    !PlaybackResilience.shouldAdvanceNearEnd(position: 150, duration: 210),
    "mid-track stall does not advance")
expect(
    !PlaybackResilience.seekableCovers(target: 180, seekableEnd: 5),
    "5s seekable window must NOT cover 180s resume")
expect(
    PlaybackResilience.seekableCovers(target: 180, seekableEnd: 179),
    "seekable near target is enough")

print("=== scrubber duration reconciliation ===")
expect(
    abs(PlaybackResilience.reconciledDuration(
        metadata: 180, reported: 175, elapsed: 10, current: 175) - 180) < 0.01,
    "short AV estimate keeps longer library tag")
expect(
    abs(PlaybackResilience.reconciledDuration(
        metadata: 180, reported: 183, elapsed: 10, current: 180) - 183) < 0.01,
    "slightly longer AV duration wins")
let pastEnd = PlaybackResilience.reconciledDuration(
    metadata: 180, reported: 175, elapsed: 182, current: 180)
expect(pastEnd >= 183.2 && pastEnd <= 183.3,
    "playhead past duration keeps a short open remaining tail")
expect(
    abs(PlaybackResilience.reconciledDuration(
        metadata: 180, reported: 900, elapsed: 10, current: 180) - 180) < 0.01,
    "absurd AV over-estimate is ignored vs metadata")
expect(
    abs(PlaybackResilience.reconciledDuration(
        metadata: 0, reported: 210, elapsed: 5, current: 0) - 210) < 0.01,
    "no metadata → trust AV duration")

print("=== ReplayGain restore target ===")
expect(
    PlaybackResilience.replayGainRestoreTarget(
        currentVolume: 0, replayGainVolume: 0.5, preserveCrossfade: false) == 0.5,
    "silence floor restores ReplayGain (~0.5)")
expect(
    PlaybackResilience.replayGainRestoreTarget(
        currentVolume: 1.0, replayGainVolume: 0.5, preserveCrossfade: false) == nil,
    "non-muted volume is left alone (never force 1.0)")
expect(
    PlaybackResilience.replayGainRestoreTarget(
        currentVolume: 0, replayGainVolume: 0.5, preserveCrossfade: true) == nil,
    "crossfade window preserves outgoing fade")
expect(
    PlaybackResilience.replayGainRestoreTarget(
        currentVolume: 0, replayGainVolume: 0.05, preserveCrossfade: false) == 0.15,
    "ReplayGain floor clamps to 0.15")

print("=== defer FLAC upgrade mid-song ===")
expect(
    !PlaybackResilience.shouldRebuildForLosslessUpgrade(
        wasCompressed: true, nowCompressed: false,
        itemFailed: false, stalledOrForcedResilient: false),
    "healthy play defers FLAC upgrade to next track")
expect(
    PlaybackResilience.shouldRebuildForLosslessUpgrade(
        wasCompressed: true, nowCompressed: false,
        itemFailed: false, stalledOrForcedResilient: true),
    "stalled item may upgrade now")
expect(
    !PlaybackResilience.shouldRebuildForLosslessUpgrade(
        wasCompressed: false, nowCompressed: false,
        itemFailed: false, stalledOrForcedResilient: false),
    "already lossless → no upgrade rebuild")
expect(
    PlaybackResilience.syncedCompressedFlag(
        currentStreamCompressed: false, routeWantsCompressed: true) == false,
    "live FLAC wins over stale cellular sticky flag")
expect(
    PlaybackResilience.syncedCompressedFlag(
        currentStreamCompressed: nil, routeWantsCompressed: true) == true,
    "unknown format falls back to route preference")

print("=== seek tolerance / play-without-seek ===")
expect(
    PlaybackResilience.seekToleranceSeconds(
        isFileURL: false, isRecovery: true, targetInsideLoadedRange: false) == 0,
    "recovery seeks use zero tolerance")
expect(
    PlaybackResilience.seekToleranceSeconds(
        isFileURL: false, isRecovery: false, targetInsideLoadedRange: true) == 0,
    "inside loaded ranges → zero tolerance")
expect(
    PlaybackResilience.seekToleranceSeconds(
        isFileURL: false, isRecovery: false, targetInsideLoadedRange: false) == 1.0,
    "user scrub into unbuffered gap keeps 1s slack")
expect(
    PlaybackResilience.loadedRangesContain(
        target: 42, ranges: [(40, 50)]),
    "target inside loaded range")
expect(
    !PlaybackResilience.loadedRangesContain(
        target: 10, ranges: [(40, 50)]),
    "target outside loaded range")
expect(
    PlaybackResilience.shouldPlayWithoutSeek(
        itemReady: true, bufferEmpty: false, targetInsideLoadedRange: true),
    "paused+buffered+ready → play() without seek")
expect(
    !PlaybackResilience.shouldPlayWithoutSeek(
        itemReady: true, bufferEmpty: true, targetInsideLoadedRange: true),
    "empty buffer still needs seek/rebuild")

print("")
if failures == 0 {
    print("All playback resilience simulations passed.")
    exit(0)
} else {
    print("\(failures) simulation(s) failed.")
    exit(1)
}
