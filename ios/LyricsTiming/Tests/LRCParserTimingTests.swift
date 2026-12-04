import XCTest
@testable import LRCParser

final class LRCParserTimingTests: XCTestCase {

    func testParsesCentisecondsAndMilliseconds() {
        let lines = LRCParser.parse("""
            [00:01.50]centiseconds
            [00:02.500]milliseconds
            [00:03.5]single-digit
            """)
        XCTAssertEqual(lines.map(\.startMs), [1500, 2500, 3500])
    }

    func testAppliesEmbeddedOffsetOnce() {
        let result = LRCParser.parseDetailed("""
            [offset:1000]
            [00:10.00]hello
            [00:20.00]world
            """)
        XCTAssertEqual(result.embeddedOffsetMs, 1000)
        XCTAssertEqual(result.lines.map(\.startMs), [11_000, 21_000])
    }

    func testNegativeOffsetClampsAtZero() {
        let lines = LRCParser.parse("""
            [offset:-5000]
            [00:03.00]early
            """)
        XCTAssertEqual(lines.first?.startMs, 0)
    }

    func testScaleStretchesWithinTightBand() {
        let lines = LRCParser.parse("""
            [00:00.00]a
            [01:00.00]b
            """)
        // 2% — inside the ±2.5% near-cut window.
        let scaled = LRCParser.scale(lines, fromDurationMs: 60_000, toDurationMs: 61_200)
        XCTAssertEqual(scaled[1].startMs, 61_200)
    }

    func testScaleRejectsProgressiveDriftBand() {
        let lines = LRCParser.parse("""
            [00:00.00]a
            [01:00.00]b
            """)
        // 10% used to be allowed and caused mid-song drift.
        let scaled = LRCParser.scale(lines, fromDurationMs: 60_000, toDurationMs: 66_000)
        XCTAssertEqual(scaled[1].startMs, 60_000)
        let wild = LRCParser.scale(lines, fromDurationMs: 60_000, toDurationMs: 120_000)
        XCTAssertEqual(wild[1].startMs, 60_000)
    }

    func testActiveLineFollowsStampsOnly() {
        let lines = LRCParser.parse("""
            [00:00.00]one
            [00:05.00]two
            [00:10.00]three
            """)
        XCTAssertEqual(LRCParser.activeLineIndex(lines: lines, atMs: 0), 0)
        XCTAssertEqual(LRCParser.activeLineIndex(lines: lines, atMs: 4_999), 0)
        XCTAssertEqual(LRCParser.activeLineIndex(lines: lines, atMs: 5_000), 1)
        XCTAssertEqual(LRCParser.activeLineIndex(lines: lines, atMs: 9_999), 1)
        XCTAssertEqual(LRCParser.activeLineIndex(lines: lines, atMs: 10_000), 2)
    }

    /// Heard stamp stays put; focus may preview the next line mid-break.
    func testActiveLineStampStaysUntilNextStarts() {
        let lines = LRCParser.parse("""
            [00:00.00]short
            [00:20.00]after break
            """)
        XCTAssertEqual(LRCParser.activeLineIndex(lines: lines, atMs: 10_000), 0)
        XCTAssertEqual(LRCParser.activeLineIndex(lines: lines, atMs: 19_999), 0)
        XCTAssertEqual(LRCParser.activeLineIndex(lines: lines, atMs: 20_000), 1)
    }

    /// Aura: across a break, focus moves halfway between finish and next stamp.
    func testFocusMovesHalfwayAcrossBreak() {
        let lines = makeSong(timesMs: [0, 3_000, 6_000, 9_000, 22_000, 25_000, 28_000, 31_000])
        let finished = LRCParser.lineFinishMs(lines: lines, index: 3)!
        let halfway = finished + (22_000 - finished) / 2
        XCTAssertEqual(LRCParser.focusIndex(lines: lines, after: 3, atMs: halfway - 100), 3)
        XCTAssertEqual(LRCParser.focusIndex(lines: lines, after: 3, atMs: halfway + 100), 4)
    }

    /// Aura: focus never leaves a line before its last interpolated word has lit.
    func testFocusNeverLeavesBeforeLastWord() {
        let lines = makeSong(timesMs: [0, 3_000, 6_000, 9_000, 22_000, 25_000, 28_000, 31_000])
        let lastWord = lines[3].words.last!.startMs
        for step in 0..<260 {
            let time = 9_000 + step * 50
            if LRCParser.focusIndex(lines: lines, after: 3, atMs: time) == 4 {
                XCTAssertGreaterThanOrEqual(time, lastWord)
            }
        }
    }

    /// Aura: ordinary line keeps focus until the next stamp.
    func testOrdinaryLineKeepsFocus() {
        let lines = makeSong(timesMs: [0, 3_000, 6_000, 9_000, 12_000, 15_000, 18_000, 21_000])
        for step in 0..<60 {
            let time = 3_000 + step * 50
            XCTAssertEqual(LRCParser.focusIndex(lines: lines, after: 1, atMs: time), 1)
        }
    }

    func testInterpolatedLineFinishUsesLineEndNotStartPlusBeat() {
        let lines = LRCParser.parse("""
            [00:00.00]hello world today
            [00:10.00]next
            """)
        let finish = LRCParser.lineFinishMs(lines: lines, index: 0)
        XCTAssertNotNil(finish)
        XCTAssertGreaterThan(finish!, 1_500)
        XCTAssertLessThanOrEqual(finish!, 10_000)
        XCTAssertFalse(lines[0].words.contains(where: \.measured))
    }

    func testMeasuredLineFinishIsLastCuePlusBeat() {
        let lines = LRCParser.parse("""
            [00:09.00] <00:09.00>hold <00:10.00>on
            [00:22.00]next
            """)
        XCTAssertTrue(lines[0].words.allSatisfy(\.measured))
        XCTAssertEqual(LRCParser.lineFinishMs(lines: lines, index: 0), 10_600)
    }

    func testRepeatMarkerCyclesWordHighlight() {
        let lines = LRCParser.parse("""
            [00:00.00]hey ya friend x4
            [00:08.00]next
            """)
        let words = lines[0].words
        XCTAssertTrue(words.dropLast().allSatisfy { $0.cycle != nil })
        XCTAssertEqual(words.last?.marker, true)
        let second = words[1]
        let period = second.cycle!.periodMs
        XCTAssertTrue(second.isLit(atMs: second.startMs))
        // Next pass: not yet at this word’s offset into the pass, then lit again.
        XCTAssertFalse(second.isLit(atMs: second.startMs + period - 40))
        XCTAssertTrue(second.isLit(atMs: second.startMs + period))
    }

    /// Aura: ordinary gaps (near song pace) run word windows to the next stamp.
    func testOrdinaryLineWordWindowRunsToNextStamp() {
        // Eight ~40-char lines every 3s → pace ≈ 75ms/char; sung ≈ 3.6s ≥ gap.
        let lines = makeSong(timesMs: [0, 3_000, 6_000, 9_000, 12_000, 15_000, 18_000, 21_000])
        XCTAssertEqual(LRCParser.lineEndMs(lines: lines, index: 1), 6_000)
        XCTAssertEqual(lines[1].words.last?.endMs, 6_000)
    }

    /// Aura: a long instrumental ends the sung window early so words don't crawl.
    func testBreakEndsWordWindowBeforeNextStamp() {
        let lines = makeSong(timesMs: [0, 3_000, 6_000, 9_000, 22_000, 25_000, 28_000, 31_000])
        let end = LRCParser.lineEndMs(lines: lines, index: 3)!
        XCTAssertGreaterThan(end, 9_000)
        XCTAssertLessThan(end, 20_000)
    }

    func testDistributedWordStartsAreMonotonicAcrossLine() {
        let lines = makeSong(timesMs: [0, 3_000, 6_000, 9_000, 12_000, 15_000, 18_000, 21_000])
        let words = lines[1].words
        XCTAssertGreaterThanOrEqual(words.count, 2)
        for i in 1..<words.count {
            XCTAssertGreaterThan(words[i].startMs, words[i - 1].startMs)
        }
        XCTAssertEqual(words.first?.startMs, 3_000)
        XCTAssertEqual(words.last?.endMs, 6_000)
    }

    /// ~40-character lines at the given starts (Aura LyricWordTimingTests helper).
    private func makeSong(timesMs: [Int]) -> [LRCParser.Line] {
        let chunk = String(repeating: "lala ", count: 10).trimmingCharacters(in: .whitespaces)
        let body = timesMs.enumerated().map { idx, ms in
            let m = ms / 60_000
            let s = (ms % 60_000) / 1000
            let cs = (ms % 1000) / 10
            return String(format: "[%02d:%02d.%02d]%@", m, s, cs, chunk)
        }.joined(separator: "\n")
        return LRCParser.parse(body)
    }

    func testEnhancedLRCPreservesWordStarts() {
        let lines = LRCParser.parse("""
            [00:01.00] <00:01.00>Hello <00:01.40>world
            """)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].words.map(\.startMs), [1000, 1400])
        XCTAssertEqual(lines[0].words[0].endMs, 1400)
    }

    func testSyncClockUsesPresentationTimeWithoutLatency() {
        XCTAssertEqual(
            LyricsClock.syncMilliseconds(presentationSeconds: 12.345, userOffsetMs: 0),
            12_345)
        XCTAssertEqual(
            LyricsClock.syncMilliseconds(presentationSeconds: 12.345, userOffsetMs: 200),
            12_545)
        XCTAssertEqual(
            LyricsClock.syncMilliseconds(presentationSeconds: 0.01, userOffsetMs: -500),
            0)
        XCTAssertEqual(
            LyricsClock.syncMilliseconds(presentationSeconds: .nan, userOffsetMs: 10),
            10)
    }

    func testSyncClockAddsRouteLag() {
        XCTAssertEqual(
            LyricsClock.syncMilliseconds(
                presentationSeconds: 10.0, userOffsetMs: 50, routeLagMs: 120),
            10_170)
        XCTAssertEqual(
            LyricsClock.syncMilliseconds(
                presentationSeconds: 0.01, userOffsetMs: -80, routeLagMs: 50),
            0)
    }

    /// Tap-to-sync: hearing the line late → positive nudge; early → negative.
    func testTapSyncOffsetLocksLineToPlayhead() {
        XCTAssertEqual(
            LyricsClock.tapSyncOffsetMs(lineStartMs: 10_000, presentationMs: 9_800),
            200)
        XCTAssertEqual(
            LyricsClock.tapSyncOffsetMs(lineStartMs: 10_000, presentationMs: 10_250),
            -250)
        XCTAssertEqual(
            LyricsClock.tapSyncOffsetMs(lineStartMs: 10_000, presentationMs: 10_000),
            0)
        XCTAssertEqual(
            LyricsClock.tapSyncOffsetMs(lineStartMs: 1_000, presentationMs: 20_000),
            -8_000)
        XCTAssertEqual(
            LyricsClock.tapSyncOffsetMs(lineStartMs: 20_000, presentationMs: 1_000),
            8_000)
    }

    /// After tap-sync, the combined clock lights the line at the heard playhead.
    func testTapSyncThenClockAgreesAtHeardMoment() {
        let lineStart = 45_000
        let heardAt = 44_700
        let routeLag = 100
        let nudge = LyricsClock.tapSyncOffsetMs(
            lineStartMs: lineStart, presentationMs: heardAt + routeLag)
        let synced = LyricsClock.syncMilliseconds(
            presentationSeconds: Double(heardAt) / 1000,
            userOffsetMs: nudge,
            routeLagMs: routeLag)
        XCTAssertEqual(synced, lineStart)
    }

    /// Lead == arrival: unsung at −lead, full brightness exactly on the stamp.
    func testWordArrivalLightsOnTheStamp() {
        let lead = LyricsClock.wordLeadMs
        XCTAssertEqual(LyricsClock.wordArrivalMs, lead)
        XCTAssertEqual(LyricsClock.wordOpacity(elapsedMs: -lead), LyricsClock.unsungOpacity)
        XCTAssertEqual(
            LyricsClock.wordOpacity(elapsedMs: 0), LyricsClock.sungOpacity, accuracy: 0.001)
        XCTAssertEqual(
            LyricsClock.wordOpacity(elapsedMs: lead), LyricsClock.sungOpacity, accuracy: 0.001)
        XCTAssertEqual(LyricsClock.wordOpacity(elapsedMs: 400), LyricsClock.sungOpacity)
        // Mid-ramp halfway through the lead window.
        let mid = LyricsClock.unsungOpacity
            + (LyricsClock.sungOpacity - LyricsClock.unsungOpacity) * 0.5
        XCTAssertEqual(
            LyricsClock.wordOpacity(elapsedMs: -lead / 2), mid, accuracy: 0.001)
    }

    func testAlignedMarkerAndTimingStamp() {
        let raw = """
            [drome-aligned:v3-ctc-seg]
            [00:01.000]<00:01.000>Hello <00:01.400>there
            [00:03.000]<00:03.000>World
            """
        let result = LRCParser.parseDetailed(raw)
        XCTAssertEqual(result.alignedMarker, "[drome-aligned:v3-ctc-seg]")
        let stamp = LRCParser.timingStamp(lines: result.lines, alignedMarker: result.alignedMarker)
        let again = LRCParser.timingStamp(lines: result.lines, alignedMarker: result.alignedMarker)
        XCTAssertEqual(stamp, again)
        let rewritten = LRCParser.timingStamp(
            lines: result.lines,
            alignedMarker: "[drome-aligned:v4-ctc-seg]")
        XCTAssertNotEqual(stamp, rewritten)
        let shifted = LRCParser.timingStamp(
            lines: LRCParser.shift(result.lines, byMs: 50),
            alignedMarker: result.alignedMarker)
        XCTAssertNotEqual(stamp, shifted)
    }

    func testKaraokeResumeTrustsAccurateExceptDuringSeek() {
        XCTAssertEqual(KaraokeResume.chooseElapsed(accurate: 12.5, published: 10, seekInFlight: false), 12.5)
        XCTAssertEqual(KaraokeResume.chooseElapsed(accurate: 0.2, published: 45, seekInFlight: false), 0.2)
        XCTAssertEqual(KaraokeResume.chooseElapsed(accurate: -1, published: 30, seekInFlight: false), 30)
        XCTAssertEqual(KaraokeResume.chooseElapsed(accurate: 0.05, published: 28, seekInFlight: true), 28)
        // Lyric tap / scrub: prefer the requested target over the stale published.
        XCTAssertEqual(
            KaraokeResume.chooseElapsed(
                accurate: 12.0,
                published: 12.0,
                seekInFlight: true,
                seekTarget: 95.5),
            95.5)
    }

    /// Near-zero AV glitch after seek → keep optimistic published. A real
    /// mid-track disagree (scrub landed early) must trust AV immediately.
    func testKaraokeResumePostSeekZeroGlitchOnly() {
        XCTAssertEqual(
            KaraokeResume.chooseElapsed(
                accurate: 0.05,
                published: 95.0,
                seekInFlight: false,
                sinceSeekApplied: 0.2),
            95.0)
        // Scrub asked for near-end; AV landed ~30s earlier — follow AV.
        XCTAssertEqual(
            KaraokeResume.chooseElapsed(
                accurate: 70.0,
                published: 95.0,
                seekInFlight: false,
                sinceSeekApplied: 0.2),
            70.0)
        XCTAssertEqual(
            KaraokeResume.chooseElapsed(
                accurate: 95.1,
                published: 95.0,
                seekInFlight: false,
                sinceSeekApplied: 0.2),
            95.1)
    }

    /// Stall-recovery rebuild: AV often reports ~0 before the resume seek —
    /// prefer the published mid-song playhead so karaoke does not flash line 1.
    func testKaraokeResumeUsesPublishedWhileRebuilding() {
        XCTAssertEqual(
            KaraokeResume.chooseElapsed(
                accurate: 0.1,
                published: 45,
                seekInFlight: false,
                rebuilding: true),
            45)
        // Rebuild flag wins even when accurate looks healthy.
        XCTAssertEqual(
            KaraokeResume.chooseElapsed(
                accurate: 44.8,
                published: 45,
                seekInFlight: false,
                rebuilding: true),
            45)
    }

    /// Post-seek decode: item can still report ~0 for a short window after
    /// `appliedSeekEpoch` lands — keep published until currentTime catches up.
    func testKaraokeResumeHoldsPublishedBrieflyAfterSeekApplied() {
        XCTAssertEqual(
            KaraokeResume.chooseElapsed(
                accurate: 0.05,
                published: 120,
                seekInFlight: false,
                rebuilding: false,
                sinceSeekApplied: 0.2),
            120)
        // Outside the window, trust accurate again (including a real near-zero).
        XCTAssertEqual(
            KaraokeResume.chooseElapsed(
                accurate: 0.2,
                published: 120,
                seekInFlight: false,
                rebuilding: false,
                sinceSeekApplied: 1.0),
            0.2)
    }

    /// Foreground return: published UI playhead can sit ~1 s behind while
    /// `AVPlayer.currentTime` is already correct — karaoke must use accurate.
    func testKaraokeResumeForegroundSnapIgnoresStalePublished() {
        let songTime = 97.4
        let stalePublished = songTime - 1.05
        let chosen = KaraokeResume.chooseElapsed(
            accurate: songTime,
            published: stalePublished,
            seekInFlight: false)
        XCTAssertEqual(chosen, songTime)
        let ms = LyricsClock.syncMilliseconds(presentationSeconds: chosen, userOffsetMs: 0)
        XCTAssertEqual(ms, 97_400)
        // Stale published would light the previous line / word.
        XCTAssertNotEqual(
            LyricsClock.syncMilliseconds(presentationSeconds: stalePublished, userOffsetMs: 0),
            ms)
    }

    /// Walk a word-synced line at display rate; full brightness lands on the stamp (±1 frame).
    func testMeasuredWordsLockToStampsAtFrameRate() {
        let lines = LRCParser.parse("""
            [00:01.00] <00:01.00>Hello <00:01.40>there <00:01.90>world
            [00:03.00]next
            """)
        let words = lines[0].words
        XCTAssertEqual(words.map(\.startMs), [1_000, 1_400, 1_900])
        let clearlyLit = LyricsClock.sungOpacity - 0.02
        for word in words {
            var crossed: Int?
            var step = word.startMs - LyricsClock.wordLeadMs - 16
            while step <= word.startMs + 80 {
                let playhead = LyricsClock.syncMilliseconds(
                    presentationSeconds: Double(step) / 1000,
                    userOffsetMs: 0)
                let opacity = LyricsClock.wordOpacity(elapsedMs: word.elapsed(atMs: playhead))
                if opacity >= clearlyLit {
                    crossed = playhead
                    break
                }
                step += 8
            }
            guard let litAt = crossed else {
                XCTFail("\(word.text) never reached a clear highlight")
                continue
            }
            // Full brightness should land on the stamp (lead == arrival).
            XCTAssertLessThanOrEqual(abs(litAt - word.startMs), 8)
        }
        let atHello = LyricsClock.syncMilliseconds(presentationSeconds: 1.0, userOffsetMs: 0)
        XCTAssertTrue(words[0].isLit(atMs: atHello))
        XCTAssertFalse(words[1].isLit(atMs: atHello))
        XCTAssertEqual(LRCParser.currentLineIndex(lines: lines, atMs: atHello), 0)
        XCTAssertEqual(LRCParser.currentLineIndex(lines: lines, atMs: 2_999), 0)
        XCTAssertEqual(LRCParser.currentLineIndex(lines: lines, atMs: 3_000), 1)
    }

    /// Constant route lag + per-song nudge must not invent progressive drift.
    func testCombinedNudgeIsConstantAcrossSong() {
        let route = 150
        let song = 80
        for t in stride(from: 0, through: 240, by: 30) {
            let a = LyricsClock.syncMilliseconds(
                presentationSeconds: Double(t), userOffsetMs: song, routeLagMs: route)
            let b = LyricsClock.syncMilliseconds(
                presentationSeconds: Double(t + 60), userOffsetMs: song, routeLagMs: route)
            XCTAssertEqual(b - a, 60_000)
        }
    }

    func testSerializeOffsetRoundTrip() {
        let raw = LRCParser.serialize(
            lines: [(startMs: 12_340, text: "hi"), (startMs: 20_000, text: "there")],
            offsetMs: -250)
        let parsed = LRCParser.parseDetailed(raw)
        XCTAssertEqual(parsed.embeddedOffsetMs, -250)
        XCTAssertEqual(parsed.lines[0].startMs, 12_090)
        XCTAssertEqual(parsed.lines[1].startMs, 19_750)
    }

    func testKaraokeSweepDurationUsesEndThenNextWord() {
        let words = [
            LRCParser.Word(text: "held", startMs: 1000, endMs: 2500),
            LRCParser.Word(text: "quick", startMs: 2600),
            LRCParser.Word(text: "x2", startMs: 2650, marker: true),
            LRCParser.Word(text: "last", startMs: 3000),
        ]
        XCTAssertEqual(LyricsClock.sweepDurationMs(words: words, index: 0), 1500)
        // Skips the "x2" marker; 400 ms to "last".
        XCTAssertEqual(LyricsClock.sweepDurationMs(words: words, index: 1), 400)
        XCTAssertEqual(LyricsClock.sweepDurationMs(words: words, index: 3), LyricsClock.sweepFallbackMs)
        let tight = [LRCParser.Word(text: "a", startMs: 0), LRCParser.Word(text: "b", startMs: 30)]
        XCTAssertEqual(LyricsClock.sweepDurationMs(words: tight, index: 0), LyricsClock.sweepMinMs)
    }

    func testKaraokeSweepProgress() {
        let lead = LyricsClock.wordLeadMs
        XCTAssertEqual(LyricsClock.wordSweep(elapsedMs: -lead - 10, durationMs: 400), 0)
        XCTAssertEqual(LyricsClock.wordSweep(elapsedMs: 200 - lead, durationMs: 400), 0.5, accuracy: 0.001)
        XCTAssertEqual(LyricsClock.wordSweep(elapsedMs: 5000, durationMs: 400), 1)
    }

    func testVoiceEndFindsTheSegmentAroundAWord() {
        let segments = [
            VocalSegment(startMs: 1000, endMs: 2400),
            VocalSegment(startMs: 5000, endMs: 9000),
        ]
        // Inside a segment.
        XCTAssertEqual(LyricsClock.voiceEndMs(afterMs: 2000, in: segments), 2400)
        // Stamped a little before the voice comes in.
        XCTAssertEqual(LyricsClock.voiceEndMs(afterMs: 4800, in: segments), 9000)
        // Stamped just after the voice stopped still counts.
        XCTAssertEqual(LyricsClock.voiceEndMs(afterMs: 2600, in: segments), 2400)
        // Nothing sung near it.
        XCTAssertNil(LyricsClock.voiceEndMs(afterMs: 3500, in: segments))
        XCTAssertNil(LyricsClock.voiceEndMs(afterMs: 9800, in: segments))
        XCTAssertNil(LyricsClock.voiceEndMs(afterMs: 100, in: []))
    }

    func testLastWordFillsUntilTheVoiceStopsNotTheNextLine() {
        // Interpolated stamps stretch "night" to the next line at 8000.
        let words = [
            LRCParser.Word(text: "into", startMs: 4000, endMs: 4400),
            LRCParser.Word(text: "the", startMs: 4400, endMs: 4700),
            LRCParser.Word(text: "night", startMs: 4700, endMs: 8000),
        ]
        // Said, then a pause: voice stops at 5100.
        XCTAssertEqual(
            LyricsClock.sweepDurationMs(words: words, index: 2, voiceEndMs: 5100, lineCapMs: 8000), 400)
        // Held into the next line: capped at the next line's start.
        XCTAssertEqual(
            LyricsClock.sweepDurationMs(words: words, index: 2, voiceEndMs: 9000, lineCapMs: 8000), 3300)
        // No timeline: old behaviour.
        XCTAssertEqual(LyricsClock.sweepDurationMs(words: words, index: 2), 3300)
        // Only the last word uses it.
        XCTAssertEqual(
            LyricsClock.sweepDurationMs(words: words, index: 0, voiceEndMs: 5100, lineCapMs: 8000), 400)
    }

    func testBreaksUseMeasuredLineEnds() {
        let lines = [
            LRCParser.Line(startMs: 1000, text: "first line here",
                           words: [LRCParser.Word(text: "first", startMs: 1000)]),
            LRCParser.Line(startMs: 9000, text: "second line here",
                           words: [LRCParser.Word(text: "second", startMs: 9000)]),
        ]
        let measured = LRCParser.breaks(lines: lines, minMs: 4000, finishedMs: { $0 == 0 ? 2000 : nil })
        XCTAssertEqual(measured, [LRCParser.Break(afterIndex: 0, startMs: 2000, endMs: 9000)])
        // Voice runs right up to the next line: no break.
        XCTAssertEqual(LRCParser.breaks(lines: lines, minMs: 4000, finishedMs: { _ in 8800 }), [])
    }
}
