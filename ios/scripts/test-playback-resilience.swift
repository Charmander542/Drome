import Foundation

// Compiles against the real PlaybackResilience.swift — do not mirror helpers here.
// Run: ios/scripts/run-playback-resilience-tests.sh

@main
enum PlaybackResilienceTests {
    static var failures = 0

    static func expect(_ cond: Bool, _ message: String) {
        if cond {
            print("PASS  \(message)")
        } else {
            failures += 1
            print("FAIL  \(message)")
        }
    }

    /// Runs async checks on a background thread and waits, so `main` stays sync.
    static func blocking(_ body: @escaping () async -> Void) {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await body()
            done.signal()
        }
        done.wait()
    }

    static func runDeadlineChecks() {
        // Work that never finishes and ignores cancellation — like loadTracks
        // over a dead network. The old task-group race never returned here.
        var hungResult: Int?? = .some(.some(1))
        var hungElapsed: TimeInterval = 99
        blocking {
            let start = Date()
            hungResult = .some(await PlaybackResilience.withDeadline(seconds: 0.3) { () -> Int in
                // Deaf to cancellation; only finishes long after the deadline.
                await withCheckedContinuation { (c: CheckedContinuation<Int, Never>) in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 3) { c.resume(returning: 1) }
                }
            })
            hungElapsed = Date().timeIntervalSince(start)
        }
        expect(hungResult == .some(nil), "hung work returns nil")
        expect(hungElapsed < 0.6, "hung work gives up within 2× the deadline (\(String(format: "%.2f", hungElapsed))s)")

        var fast: Int?
        blocking {
            fast = await PlaybackResilience.withDeadline(seconds: 2) { () -> Int in 7 }
        }
        expect(fast == 7, "fast work returns its value")

        // A finished-but-empty result (no audio track → dry) must not look like a timeout.
        var emptyFinished: String??
        blocking {
            emptyFinished = await PlaybackResilience.withDeadline(seconds: 2) { () -> String? in nil }
        }
        expect(emptyFinished == .some(nil), "work that returns nil is not a timeout")

        var cancelled = false
        blocking {
            let worker = Task { () -> Void in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                cancelled = Task.isCancelled
            }
            _ = await PlaybackResilience.withDeadline(seconds: 0.1) { () -> Int in
                await worker.value
                return 0
            }
            worker.cancel()
            await worker.value
        }
        expect(cancelled, "timed-out work sees cancellation")
    }

    static func main() {
        print("=== keepUp flicker must NOT look like hard failure ===")
        expect(!PlaybackResilience.isHardFailure("silent-buffer"), "silent-buffer is soft")
        expect(!PlaybackResilience.isHardFailure("waiting"), "waiting is soft")
        expect(PlaybackResilience.isHardFailure("failedToEnd"), "failedToEnd is hard")
        expect(!PlaybackResilience.isHardFailure("network-regained"), "network-regained is soft (won\'t burn circuit)")

        print("=== playhead health ===")
        expect(PlaybackResilience.playheadAdvanced(previous: 10, next: 10.4), "0.4s advance counts")
        expect(!PlaybackResilience.playheadAdvanced(previous: 10, next: 10.1), "0.1s jitter ignored")

        print("=== stuck thresholds ===")
        expect(
            PlaybackResilience.stuckTickThreshold(bufferEmpty: false, waiting: false, playingFrozen: true) >= 10,
            "playing-frozen needs ≥5s before recover")
        expect(
            PlaybackResilience.stuckTickThreshold(bufferEmpty: true, waiting: false, playingFrozen: false) == 6,
            "empty buffer recovers at ~3s")

        print("=== corrupt cache loop ===")
        expect(!PlaybackResilience.shouldInvalidateCache(rebuildAttempt: 1), "1st rebuild reuses the saved copy")
        expect(PlaybackResilience.shouldInvalidateCache(rebuildAttempt: 2), "2nd rebuild fetches it again")
        expect(
            !PlaybackResilience.shouldInvalidateCache(
                rebuildAttempt: 2, reason: "paused-wanting-retry"),
            "paused-wanting keeps warm cache")
        expect(PlaybackResilience.maxRebuildsPerTrack == 3, "circuit breaker at 3")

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
                bufferEmpty: false, waiting: false, playingFrozen: false,
                pausedWhileWanting: true) == 4,
            "paused-wanting recovers ~2s")
        expect(
            PlaybackResilience.shouldForcePlayImmediately(
                reason: "paused-wanting", itemReady: true, bufferEmpty: false),
            "ready buffered paused-wanting forces playImmediately")
        expect(
            !PlaybackResilience.shouldForcePlayImmediately(
                reason: "paused-wanting", itemReady: true, bufferEmpty: true),
            "empty buffer does not force playImmediately")
        expect(
            !PlaybackResilience.shouldForcePlayImmediately(
                reason: "waiting", itemReady: true, bufferEmpty: false),
            "plain waiting uses normal play path")
        expect(
            PlaybackResilience.maxPausedWantingForcePlays == 2,
            "force-play twice before rebuild")
        expect(
            PlaybackResilience.piercesRecoveryQuiet("paused-wanting"),
            "paused-wanting pierces post-rebuild quiet")
        expect(
            PlaybackResilience.piercesRecoveryQuiet("paused-wanting-foreground"),
            "foreground paused-wanting pierces quiet")
        expect(
            PlaybackResilience.piercesRecoveryQuiet("failedToEnd"),
            "hard failures still pierce quiet")
        expect(
            !PlaybackResilience.piercesRecoveryQuiet("waiting"),
            "plain waiting stays soft under quiet")
        expect(
            PlaybackResilience.shouldCyclePausePlayAfterForce(
                forcePlayAttempt: 1, reason: "paused-wanting"),
            "recovery attempt cycles pause→play")
        expect(
            PlaybackResilience.shouldCyclePausePlayAfterForce(
                forcePlayAttempt: 0, reason: "paused-wanting-foreground"),
            "foreground reseat cycles pause→play immediately")
        expect(
            !PlaybackResilience.shouldCyclePausePlayAfterForce(
                forcePlayAttempt: 0, reason: "paused-wanting"),
            "first health nudge can try playImmediately alone")
        expect(
            PlaybackResilience.pausedWantingNeedsBufferRecovery(
                bufferEmpty: true, playhead: 121, loadedRanges: [(0, 91)]),
            "empty buffer needs underrun recovery")
        expect(
            PlaybackResilience.pausedWantingNeedsBufferRecovery(
                bufferEmpty: false, playhead: 121, loadedRanges: [(0, 91)]),
            "playhead past loadedRanges needs underrun recovery")
        expect(
            !PlaybackResilience.pausedWantingNeedsBufferRecovery(
                bufferEmpty: false, playhead: 40, loadedRanges: [(0, 91)]),
            "healthy buffer inside ranges stays force-play")
        expect(
            !PlaybackResilience.shouldForcePlayImmediately(
                reason: "paused-wanting-underrun", itemReady: true, bufferEmpty: false),
            "underrun never force-plays even if bufEmpty flag cleared")
        expect(
            PlaybackResilience.shouldInvalidateCache(
                rebuildAttempt: 2, reason: "paused-wanting-underrun"),
            "repeat underrun rebuild may refetch the saved copy")
        expect(
            !PlaybackResilience.shouldInvalidateCache(
                rebuildAttempt: 1, reason: "paused-wanting-underrun"),
            "first underrun rebuild reuses the saved copy")
        expect(
            !PlaybackResilience.shouldInvalidateCache(
                rebuildAttempt: 2, reason: "paused-wanting"),
            "healthy paused-wanting still keeps warm cache")

        print("=== soft seek policy ===")
        expect(
            PlaybackResilience.canSoftSeek(softSeekCount: 0, rebuildCount: 0, reason: "waiting", hasCachedFile: false),
            "first wait can soft-seek")
        expect(
            !PlaybackResilience.canSoftSeek(softSeekCount: 0, rebuildCount: 0, reason: "failedToEnd", hasCachedFile: false),
            "hard failure skips soft-seek")

        print("=== late-track recovery seek policy ===")
        expect(
            PlaybackResilience.recoveryElapsed(accurate: 0, published: 180) == 180,
            "AV zero mid-track prefers published playhead")
        expect(
            PlaybackResilience.recoveryElapsed(accurate: 181, published: 180) == 181,
            "healthy accurate playhead wins")
        expect(
            PlaybackResilience.recoveryElapsed(
                accurate: 0, published: 0, pendingResume: 119) == 119,
            "pending stall resume survives post-rebuild AV/UI zero")
        expect(
            PlaybackResilience.recoveryElapsed(
                accurate: 50, published: 0, pendingResume: 119) == 119,
            "pending resume holds while AV is still far from target")
        expect(
            PlaybackResilience.recoveryElapsed(
                accurate: 120, published: 0, pendingResume: 119) == 120,
            "accurate near pending resume takes over")
        expect(
            PlaybackResilience.shouldAdvanceNearEnd(position: 208, duration: 210),
            "stall in last 2.5s advances")
        expect(
            !PlaybackResilience.shouldAdvanceNearEnd(position: 148, duration: 159),
            "healthy mid/late track does not advance at 11s remaining")
        expect(
            PlaybackResilience.shouldAdvanceNearEnd(
                position: 148, duration: 159,
                reason: "paused-wanting-underrun", bufferAhead: 0.1),
            "underrun with empty ahead near end advances (I'm On Fire case)")
        expect(
            PlaybackResilience.bufferAhead(
                playhead: 148,
                loadedRanges: [(start: 0, end: 148.1)]) < 0.2,
            "buffer ahead is ~0 when playhead is at loaded end")
        expect(
            PlaybackResilience.stallEscalationStillNeeded(
                timeControlPlaying: false, rate: 0, bufferEmpty: true, itemFailed: false),
            "paused empty buffer still needs rebuild after soft seek")
        expect(
            !PlaybackResilience.stallEscalationStillNeeded(
                timeControlPlaying: true, rate: 1.0, bufferEmpty: false, itemFailed: false),
            "live playing transport cancels rebuild escalation")
        expect(
            !PlaybackResilience.seekableCovers(target: 180, seekableEnd: 5),
            "5s seekable window must NOT cover 180s resume")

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
            !PlaybackResilience.shouldRebuildForBluetoothRouteChange(
                airPlayChanged: false, itemFailed: false, stalledOrForcedResilient: false),
            "healthy song keeps playing through a Bluetooth connect")
        expect(
            PlaybackResilience.shouldRebuildForBluetoothRouteChange(
                airPlayChanged: false, itemFailed: true, stalledOrForcedResilient: false),
            "failed item may rebuild on Bluetooth connect")
        expect(
            PlaybackResilience.shouldRebuildForBluetoothRouteChange(
                airPlayChanged: true, itemFailed: false, stalledOrForcedResilient: false),
            "AirPlay change still rebuilds")
        expect(
            PlaybackResilience.syncedCompressedFlag(
                currentStreamCompressed: false, routeWantsCompressed: true) == false,
            "live FLAC wins over stale cellular sticky flag")

        print("=== seek tolerance ===")
        expect(
            PlaybackResilience.seekToleranceSeconds(
                isFileURL: true, isRecovery: true, targetInsideLoadedRange: false) == 0,
            "local file → zero tolerance")
        expect(
            PlaybackResilience.seekToleranceSeconds(
                isFileURL: false, isRecovery: true, targetInsideLoadedRange: false) == 1.0,
            "recovery into unbuffered HTTP keeps 1s slack")
        expect(
            PlaybackResilience.seekToleranceSeconds(
                isFileURL: false, isRecovery: true, targetInsideLoadedRange: true) == 0,
            "recovery inside loaded ranges → zero tolerance")
        expect(
            PlaybackResilience.seekToleranceSeconds(
                isFileURL: false, isRecovery: false, targetInsideLoadedRange: false) == 1.0,
            "user scrub into unbuffered gap keeps 1s slack")

        print("=== library already lossy / compressed kind ===")
        expect(
            PlaybackResilience.libraryIsAlreadyLossy(suffix: "mp3", contentType: nil),
            "mp3 suffix is already lossy")
        expect(
            !PlaybackResilience.libraryIsAlreadyLossy(suffix: "flac", contentType: "audio/flac"),
            "flac is not already lossy")
        expect(
            PlaybackResilience.compressedStreamKind(
                libraryAlreadyLossy: true, route: .bluetooth, resilientBitRate: 256) == .rawStatic,
            "already-mp3 → raw static (no live transcode)")
        expect(
            PlaybackResilience.compressedStreamKind(
                libraryAlreadyLossy: false, route: .bluetooth, resilientBitRate: 256)
                == .transcode(bitRate: 256),
            "Bluetooth uses resilient bitrate, not 320")
        expect(
            PlaybackResilience.compressedStreamKind(
                libraryAlreadyLossy: false, route: .airPlay, resilientBitRate: 256)
                == .transcode(bitRate: 320),
            "AirPlay keeps 320 for lossless library files")

        print("=== first-buffer ladder ===")
        expect(
            PlaybackResilience.firstBufferLadderBitRate(attempt: 1, baseline: 256) == 160,
            "ladder step 1 → 160")
        expect(
            PlaybackResilience.firstBufferLadderBitRate(attempt: 2, baseline: 256) == 128,
            "ladder step 2 → 128")
        expect(
            PlaybackResilience.firstBufferLadderBitRate(attempt: 3, baseline: 256) == nil,
            "ladder exhausted → download-only")
        expect(
            !PlaybackResilience.shouldAutoSkipAfterFirstBufferFailure(attempt: 3),
            "never auto-skip on slow connection")

        print("=== link probe bitrate ===")
        expect(
            PlaybackResilience.probedStartingBitRate(rttMs: 50, firstByteMs: 80, baseline: 256).bitRate == 256,
            "fast probe keeps baseline")
        expect(
            PlaybackResilience.probedStartingBitRate(rttMs: 500, firstByteMs: 3000, baseline: 256).bitRate == 128,
            "slow probe drops to 128")
        expect(
            PlaybackResilience.pathLooksLikeVPN(interfaceSummary: "wifi+utun"),
            "utun path looks like VPN")

        print("=== rebuild EQ attach timeout ===")
        expect(
            PlaybackResilience.equalizerAttachTimeoutSeconds(isFileURL: false) <= 3.0,
            "remote EQ attach is bounded")
        expect(
            PlaybackResilience.equalizerAttachTimeoutSeconds(isFileURL: false) >= 2.0,
            "remote EQ attach survives a slow away link (~0.5s RTT)")

        print("=== paused-wanting ladder (Candy Cane Lane, 2026-12-03) ===")
        expect(
            PlaybackResilience.pausedWantingRebuildStep(attempt: 1) == .rebuildCompressed,
            "1st rebuild switches to the MP3 transcode")
        expect(
            PlaybackResilience.pausedWantingRebuildStep(attempt: 2) == .rebuildCompressedDry,
            "2nd rebuild also drops the EQ tap")
        expect(
            PlaybackResilience.pausedWantingRebuildStep(attempt: 3) == .skipTrack,
            "after two different rebuilds, give up instead of force-playing forever")
        expect(
            !PlaybackResilience.shouldPauseInsteadOfSkipping(consecutiveUnplayableSkips: 0),
            "first refused track is skipped")
        expect(
            PlaybackResilience.shouldPauseInsteadOfSkipping(consecutiveUnplayableSkips: 1),
            "second refused track in a row pauses (don't burn the queue)")
        expect(PlaybackResilience.isPausedWantingRefusal("paused-wanting-retry"), "retry is a refusal")
        expect(!PlaybackResilience.isPausedWantingRefusal("paused-wanting-underrun"), "underrun is a network problem")
        expect(PlaybackResilience.forcePlayVerifySeconds >= 0.8, "force-play is judged after AVPlayer settles")

        print("=== headphones removed ===")
        expect(
            PlaybackResilience.shouldPauseWhenRouteLost(
                previousOutputs: ["BluetoothA2DPOutput"], currentOutputs: ["Speaker"]),
            "AirPods → phone speaker pauses")
        expect(
            PlaybackResilience.shouldPauseWhenRouteLost(
                previousOutputs: ["Headphones"], currentOutputs: []),
            "wired unplugged with no output yet pauses")
        expect(
            PlaybackResilience.shouldPauseWhenRouteLost(
                previousOutputs: ["CarAudio"], currentOutputs: ["Speaker"]),
            "leaving the car doesn't blast the speaker")
        expect(
            !PlaybackResilience.shouldPauseWhenRouteLost(
                previousOutputs: ["BluetoothA2DPOutput"], currentOutputs: ["Headphones"]),
            "hand-off to other headphones keeps playing")
        expect(
            !PlaybackResilience.shouldPauseWhenRouteLost(
                previousOutputs: ["Speaker"], currentOutputs: ["Receiver"]),
            "speaker-only changes don't pause")

        print("=== interruptions from other apps ===")
        expect(
            !PlaybackResilience.shouldResumeAfterInterruption(
                duration: 240, involvedCall: false, appActive: false, routeDisconnected: false),
            "YouTube for 4 minutes in the background → stays paused")
        expect(
            PlaybackResilience.shouldResumeAfterInterruption(
                duration: 3, involvedCall: false, appActive: false, routeDisconnected: false),
            "Siri blip resumes")
        expect(
            PlaybackResilience.shouldResumeAfterInterruption(
                duration: 600, involvedCall: true, appActive: false, routeDisconnected: false),
            "phone call resumes after hanging up")
        expect(
            PlaybackResilience.shouldResumeAfterInterruption(
                duration: 60, involvedCall: false, appActive: true, routeDisconnected: false),
            "interruption ending while Drome is on screen resumes")
        expect(
            PlaybackResilience.shouldResumeAfterInterruption(
                duration: 60, involvedCall: false, appActive: false, routeDisconnected: true),
            "AirPods route flap still resumes")

        print("=== karaoke instrumental fallback ===")
        expect(
            !PlaybackResilience.shouldAbandonSingAlong(
                reason: "stalled", rebuildsSoFar: 0, awaitingFirstByte: false),
            "first plain stall retries the instrumental")
        expect(
            PlaybackResilience.shouldAbandonSingAlong(
                reason: "stalled", rebuildsSoFar: 1, awaitingFirstByte: false),
            "second stall goes back to the normal track")
        for reason in ["failedToEnd", "current-item-failed", "first-byte-timeout",
                       "ready-timeout", "rebuild-stuck"] {
            expect(
                PlaybackResilience.shouldAbandonSingAlong(
                    reason: reason, rebuildsSoFar: 0, awaitingFirstByte: false),
                "\(reason) abandons the instrumental right away")
        }
        expect(
            PlaybackResilience.shouldAbandonSingAlong(
                reason: "stalled", rebuildsSoFar: 0, awaitingFirstByte: true),
            "companion never sent a byte → normal track")
        expect(
            !PlaybackResilience.shouldAbandonSingAlong(
                reason: "paused-wanting-underrun", rebuildsSoFar: 0, awaitingFirstByte: false),
            "an underrun is a stall, retried once")
        expect(
            !PlaybackResilience.shouldAbandonSingAlong(
                reason: "paused-wanting-retry", rebuildsSoFar: 0, awaitingFirstByte: false),
            "one refused play after a swap retries the instrumental")
        expect(
            PlaybackResilience.shouldAbandonSingAlong(
                reason: "paused-wanting-retry", rebuildsSoFar: 1, awaitingFirstByte: false),
            "refused again → normal track")

        print("=== rebuild watchdog ===")
        expect(
            PlaybackResilience.rebuildWatchdogSeconds
                >= PlaybackResilience.equalizerAttachTimeoutSeconds(isFileURL: false) * 2,
            "watchdog leaves room for a slow-but-healthy EQ attach")
        expect(
            PlaybackResilience.rebuildWatchdogSeconds < PlaybackResilience.firstByteTimeoutSeconds,
            "watchdog fires before the first-byte timeout (which bails while rebuilding)")

        print("=== deadline helper (EQ attach hang, 2026-12-03) ===")
        runDeadlineChecks()

        print("")
        if failures == 0 {
            print("All playback resilience simulations passed.")
        } else {
            print("\(failures) simulation(s) failed.")
            fatalError("playback resilience tests failed")
        }
    }
}
