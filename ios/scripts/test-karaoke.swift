import Foundation

// Karaoke scoring (Core/Karaoke): the melody file, the live pitch tracker,
// the judge (pitch, timing, steadiness, vibrato, slides, dynamics, phrasing,
// lag, octaves, rapped songs, party turns) and the voice match. Everything
// runs on synthetic voices and singers, so it needs no audio files.

@main
struct KaraokeTests {
    static var failures = 0

    static func check(_ condition: @autoclosure () -> Bool, _ name: String) {
        if condition() {
            print("PASS  \(name)")
        } else {
            failures += 1
            print("FAIL  \(name)")
        }
    }

    static func main() {
        pitchMath()
        melodyDecoding()
        pitchTracker()
        resampler()
        expression()
        scoring()
        slidesAndVibrato()
        spoken()
        party()
        voiceProfiles()
        if failures > 0 {
            print("\(failures) karaoke check(s) failed")
            exit(1)
        }
        print("All karaoke checks passed")
    }

    // MARK: - Randomness

    struct Rng {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func uniform() -> Double { Double(next() >> 11) / Double(UInt64(1) << 53) }

        mutating func gauss() -> Double {
            let u = max(uniform(), 1e-12)
            let v = uniform()
            return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
        }
    }

    // MARK: - Pitch math

    static func pitchMath() {
        check(abs(PitchMath.cents(hz: 440) - 6900) < 1e-9, "A4 is 6900 cents")
        check(abs(PitchMath.hz(cents: 5700) - 220) < 1e-6, "A3 is 220 Hz")
        check(PitchMath.foldedDistance(6900, 5700) == 0, "an octave apart is no distance")
        check(PitchMath.foldedDistance(7000, 6900) == 100, "a semitone sharp is +100")
        check(PitchMath.foldedDistance(7600, 6900) == -500, "a fifth up folds to a fourth down")
        check(PitchMath.foldedDistance(5600, 6900) == -100, "a semitone flat an octave down is -100")
        check(PitchMath.octaveOffset(5700, from: 6900) == -1, "octave offset down")
        check(PitchMath.nearestOctave(8110, to: 6900) == 6910, "nearest octave")
        check(PitchMath.noteName(cents: 6900) == "A4" && PitchMath.noteName(cents: 6000) == "C4", "note names")
    }

    // MARK: - Melody file

    static func melodyDecoding() {
        let json = """
        {"version":1,"hopMs":20,"durationMs":200,"tracker":"swiftf0",
         "pitch":[0,6000,6005,99999,6010,6000,0,0],
         "level":[10,70,72,140,71,-5,0,0,0,0,0,0],
         "notes":[[20,100,6003],[80,160,6400],[160,170,6500],[170,200,999]],
         "key":{"tonic":9,"mode":"minor","confidence":0.8}}
        """
        guard let melody = try? KaraokeMelody.decode(Data(json.utf8)) else {
            check(false, "a valid melody decodes")
            return
        }
        check(melody.hopMs == 20 && melody.durationMs == 200 && melody.tracker == "swiftf0", "header fields")
        check(melody.pitch.count == 10 && melody.level.count == 10, "tracks fit the duration")
        check(melody.pitch[3] == 0, "an impossible pitch becomes silence")
        check(melody.level[3] == 0 && melody.level[5] == 0, "out-of-range levels become silence")
        check(melody.notes.count == 2, "tiny and out-of-range notes are dropped")
        check(melody.notes.count == 2 && melody.notes[1].startMs == 100, "an overlapping note is trimmed")
        check(melody.key?.label == "A minor" && melody.key?.confidence == 0.8, "the key")
        check(melody.noteIndex(atMs: 50) == 0 && melody.noteIndex(atMs: 120) == 1 && melody.noteIndex(atMs: 170) == nil,
              "finding the note at a time")
        check(melody.notes(from: 90, to: 110).count == 2, "notes overlapping a span")
        let up = melody.transposed(by: 2)
        check(up.notes[0].cents == 6203 && up.pitch[1] == 6200 && up.pitch[0] == 0 && up.key?.tonic == 11,
              "transposing moves notes, pitch and key")

        let future = #"{"version":2,"hopMs":20,"durationMs":100,"pitch":[],"notes":[]}"#
        do {
            _ = try KaraokeMelody.decode(Data(future.utf8))
            check(false, "a newer melody version is refused")
        } catch let error as KaraokeMelody.DecodeError {
            check(error == .unsupportedVersion(2), "a newer melody version is refused")
        } catch {
            check(false, "a newer melody version is refused")
        }
        check((try? KaraokeMelody.decode(Data(#"{"version":1}"#.utf8))) == nil, "a broken melody is refused")
        check((try? KaraokeMelody.decode(Data(#"{"version":1,"hopMs":1,"durationMs":100,"pitch":[],"notes":[]}"#.utf8))) == nil,
              "a silly hop is refused")
    }

    // MARK: - Pitch tracker

    static func tone(seconds: Double, rate: Double = 16_000, amplitude: Double = 0.3,
                     harmonics: [Double] = [1], noise: Double = 0, seed: UInt64 = 7,
                     hz: (Double) -> Double) -> [Float] {
        var rng = Rng(state: seed)
        let n = Int(seconds * rate)
        var phase = 0.0
        var out = [Float](repeating: 0, count: n)
        let norm = harmonics.reduce(0) { $0 + abs($1) }
        for i in 0..<n {
            phase += 2 * .pi * hz(Double(i) / rate) / rate
            var s = 0.0
            for (k, a) in harmonics.enumerated() { s += a * sin(Double(k + 1) * phase) }
            out[i] = Float(amplitude * s / max(norm, 1e-9) + noise * rng.gauss())
        }
        return out
    }

    static func medianVoiced(_ frames: [PitchFrame]) -> Double? {
        KaraokeExpression.median(frames.filter(\.voiced).map(\.cents))
    }

    static func pitchTracker() {
        let sine = PitchTracker.analyze(tone(seconds: 1) { _ in 220 })
        let voicedShare = Double(sine.filter(\.voiced).count) / Double(max(1, sine.count))
        check(voicedShare > 0.95, "a steady tone is voiced (\(voicedShare))")
        check(abs((medianVoiced(sine) ?? 0) - 5700) < 3, "220 Hz reads as A3 (\(medianVoiced(sine) ?? 0))")

        // A buzzy, voice-like 110 Hz: no octave slips.
        let buzz = PitchTracker.analyze(tone(seconds: 1, harmonics: (1...12).map { 1 / Double($0) }) { _ in 110 })
        let voicedBuzz = buzz.filter(\.voiced)
        let slips = voicedBuzz.filter { abs($0.cents - 4500) > 50 }.count
        check(voicedBuzz.count > 80 && slips == 0, "a buzzy low voice tracks without octave slips (\(slips))")

        // Strong second harmonic over a weaker fundamental.
        let hollow = PitchTracker.analyze(tone(seconds: 1, harmonics: [0.5, 1, 0.3]) { _ in 200 })
        check(abs((medianVoiced(hollow) ?? 0) - PitchMath.cents(hz: 200)) < 10, "a weak fundamental is still the pitch")

        let silence = PitchTracker.analyze([Float](repeating: 0, count: 16_000))
        check(silence.allSatisfy { !$0.voiced }, "silence is unvoiced")
        let hiss = PitchTracker.analyze(tone(seconds: 1, amplitude: 0, noise: 0.1) { _ in 100 })
        check(Double(hiss.filter(\.voiced).count) < Double(hiss.count) * 0.1, "noise is mostly unvoiced")
        let faint = PitchTracker.analyze(tone(seconds: 0.5, amplitude: 0.0015) { _ in 300 })
        check(faint.allSatisfy { !$0.voiced }, "a tone under the gate is silence")

        // A glide from 200 to 400 Hz rises the whole way.
        let glide = PitchTracker.analyze(tone(seconds: 1) { t in 200 * pow(2, t) }).filter(\.voiced)
        var falls = 0
        for i in 1..<glide.count where glide[i].cents < glide[i - 1].cents - 5 { falls += 1 }
        check(glide.count > 80 && falls == 0, "a glide rises smoothly")
        if let first = glide.first, let last = glide.last {
            check(abs(first.cents - PitchMath.cents(hz: 200 * pow(2, first.timeMs / 1000))) < 15
                    && abs(last.cents - PitchMath.cents(hz: 200 * pow(2, last.timeMs / 1000))) < 15,
                  "glide frames carry the right times")
        }
        check(abs((sine.first?.timeMs ?? 0) - 20) < 0.01 && abs(sine[1].timeMs - sine[0].timeMs - 10) < 0.01,
              "frames are 10 ms apart, timed at the window centre")
    }

    static func resampler() {
        let rate = 48_000.0
        let audio = tone(seconds: 1, rate: rate) { _ in 440 }
        let tracker = PitchTracker()
        var frames: [PitchFrame] = []
        for (k, start) in stride(from: 0, to: audio.count, by: 480).enumerated() {
            let chunk = Array(audio[start..<min(start + 480, audio.count)])
            frames += chunk.withUnsafeBufferPointer { tracker.process($0, inputRate: rate, songMs: 1000 + Double(k) * 10) }
        }
        check(abs((medianVoiced(frames) ?? 0) - 6900) < 4, "48 kHz input is resampled and tracked (\(medianVoiced(frames) ?? 0))")
        check(abs((frames.first?.timeMs ?? 0) - 1020) < 3, "frames land on the song's timeline (\(frames.first?.timeMs ?? 0))")
        check(frames.count >= 90, "a second of audio gives about 100 frames (\(frames.count))")
        // A seek just passes the new position.
        let more = Array(audio[0..<4800])
        let after = more.withUnsafeBufferPointer { tracker.process($0, inputRate: rate, songMs: 60_000) }
        // Windows begun before the jump keep the old timeline; the rest follow the new one.
        check(after.allSatisfy { $0.timeMs < 2_100 || $0.timeMs > 59_900 } && (after.last?.timeMs ?? 0) > 59_950,
              "a jump in song time carries over")
        // 3 kHz must not alias into the voice range at 16 kHz.
        let high = PitchTracker()
        let whistle = tone(seconds: 0.5, rate: rate, amplitude: 0.3) { _ in 9_500 }
        let aliased = whistle.withUnsafeBufferPointer { high.process($0, inputRate: rate, songMs: 0) }
        check(Double(aliased.filter(\.voiced).count) < Double(max(1, aliased.count)) * 0.1,
              "a 9.5 kHz whistle is filtered out, not folded into the voice range")
    }

    // MARK: - Expression

    static func contour(ms: Double, hop: Double, base: Double = 6000, jitter: Double = 0, seed: UInt64 = 3,
                        shape: (Double) -> Double) -> [Double] {
        var rng = Rng(state: seed)
        return stride(from: 0.0, to: ms, by: hop).map { base + shape($0 / 1000) + jitter * rng.gauss() }
    }

    static func expression() {
        let wide = KaraokeExpression.vibrato(in: contour(ms: 800, hop: 10, jitter: 3) { 50 * sin(2 * .pi * 6 * $0) }, hopMs: 10)
        check(wide != nil && abs((wide?.rate ?? 0) - 6) < 0.3 && abs((wide?.extent ?? 0) - 50) < 8,
              "6 Hz ±50 vibrato is measured (\(wide.map { "\($0.rate) Hz ±\($0.extent)" } ?? "none"))")
        let coarse = KaraokeExpression.vibrato(in: contour(ms: 900, hop: 20) { 60 * sin(2 * .pi * 5.5 * $0) }, hopMs: 20)
        check(coarse != nil && abs((coarse?.rate ?? 0) - 5.5) < 0.4, "vibrato reads from the artist's 20 ms track too")
        check(KaraokeExpression.vibrato(in: contour(ms: 800, hop: 10, jitter: 5) { _ in 0 }, hopMs: 10) == nil,
              "a straight note has no vibrato")
        check(KaraokeExpression.vibrato(in: contour(ms: 1000, hop: 10, jitter: 2) { 100 * $0 }, hopMs: 10) == nil,
              "a slow drift is not vibrato")
        check(KaraokeExpression.vibrato(in: contour(ms: 1000, hop: 10) { 40 * sin(2 * .pi * 2 * $0) }, hopMs: 10) == nil,
              "a slow 2 Hz wobble is not vibrato")
        check(KaraokeExpression.vibrato(in: contour(ms: 1000, hop: 10) { 30 * sin(2 * .pi * 12 * $0) }, hopMs: 10) == nil,
              "a fast 12 Hz tremor is not vibrato")
        check(KaraokeExpression.vibrato(in: contour(ms: 300, hop: 10) { 50 * sin(2 * .pi * 6 * $0) }, hopMs: 10) == nil,
              "too short to tell")

        typealias S = KaraokeExpression.Sample
        // Scoop: comes in from silence 200 cents low and rises over 120 ms.
        var scoop: [S] = []
        for t in stride(from: 900.0, to: 1500, by: 10) {
            let rise = min(1, (t - 900) / 120)
            scoop.append(S(t: t, c: 6000 - 200 * (1 - rise)))
        }
        check(KaraokeExpression.scoop(scoop, target: 6000, noteStart: 1000), "a scoop into the note is heard")
        // A plain step up from a held lower note is not a scoop.
        var step: [S] = []
        for t in stride(from: 500.0, to: 1500, by: 10) { step.append(S(t: t, c: t < 1000 ? 5800 : 6000)) }
        check(!KaraokeExpression.scoop(step, target: 6000, noteStart: 1000), "stepping up from the last note is not a scoop")
        let clean = stride(from: 1000.0, to: 1500, by: 10).map { S(t: $0, c: 6000) }
        check(!KaraokeExpression.scoop(clean, target: 6000, noteStart: 1000), "a clean start is not a scoop")

        // Fall: drops 400 cents off the end and stops.
        var fall = stride(from: 1000.0, to: 2000, by: 10).map { S(t: $0, c: 6000) }
        for t in stride(from: 2000.0, to: 2160, by: 10) { fall.append(S(t: t, c: 6000 - 400 * (t - 2000) / 160)) }
        check(KaraokeExpression.fall(fall, target: 6000, noteEnd: 2000), "a fall off the note is heard")
        var slide = fall
        for t in stride(from: 2160.0, to: 2800, by: 10) { slide.append(S(t: t, c: 5600)) }
        check(!KaraokeExpression.fall(slide, target: 6000, noteEnd: 2000), "sliding on into a lower note is not a fall")
        check(!KaraokeExpression.fall(clean, target: 6000, noteEnd: 1500), "a clean ending is not a fall")

        let unwrapped = KaraokeExpression.unwrap([4800, 6000, 4810, 4790], near: 6000)
        check(unwrapped == [6000, 6000, 6010, 5990], "octave slips are undone and the line sits near the note")
        let gappy = [S(t: 0, c: 1), S(t: 10, c: 2), S(t: 200, c: 3), S(t: 210, c: 4), S(t: 220, c: 5), S(t: 230, c: 6)]
        check(KaraokeExpression.uniformRun(gappy, hopMs: 10, maxGapMs: 45) == [3, 4, 5, 6], "the longest gap-free run")
        check(KaraokeExpression.uniformRun([S(t: 0, c: 0), S(t: 20, c: 20)], hopMs: 10, maxGapMs: 45) == [0, 10, 20],
              "runs are resampled evenly")
        check(abs((KaraokeExpression.pearson([1, 2, 3, 4], [2, 4, 6, 8]) ?? 0) - 1) < 1e-9
                && abs((KaraokeExpression.pearson([1, 2, 3, 4], [8, 6, 4, 2]) ?? 0) + 1) < 1e-9
                && KaraokeExpression.pearson([1, 1, 1], [1, 2, 3]) == nil, "correlation")
        check(abs(KaraokeExpression.wobble((0..<50).map { Double($0) * 3 })) < 1e-9, "a straight drift has no wobble")
        let bend: [Double] = (0..<40).map { i -> Double in
            let x = Double(i)
            return 5 + 2 * x + 0.1 * x * x
        }
        let detrended = KaraokeExpression.detrended(bend)
        check(detrended.allSatisfy { abs($0) < 1e-6 }, "a quadratic bend is removed whole")
        let db: [Double] = [-80, -80, -80, -30, -28, -29, -70, -70, -31, -30, -30]
        let onsets = KaraokeExpression.onsets(times: (0..<db.count).map { Double($0) * 20 }, db: db,
                                              floor: -50, minRise: 6, span: 2, minGapMs: 60)
        check(onsets == [60, 160], "syllable onsets (\(onsets))")
    }

    // MARK: - Songs and singers

    struct NoteSpec {
        var start: Int
        var end: Int
        var cents: Int
        var vibrato = false
        var scoop = false
        var fall = false
        var level = 75
    }

    static func melody(_ specs: [NoteSpec], durationMs: Int, hop: Int = 20) -> KaraokeMelody {
        let count = (durationMs + hop - 1) / hop
        var pitch = [Int](repeating: 0, count: count)
        var level = [Int](repeating: 0, count: count)
        for spec in specs {
            let s = Double(spec.start)
            let e = Double(spec.end)
            let lo = max(0, (spec.start - 120) / hop)
            let hi = min(count, (spec.end + 200) / hop + 1)
            for j in lo..<hi {
                let t = Double(j * hop)
                if t >= s, t < e {
                    var c = Double(spec.cents)
                    if spec.vibrato, t >= s + 150 { c += 60 * sin(2 * .pi * 5.5 * (t - s - 150) / 1000) }
                    pitch[j] = Int(c.rounded())
                    level[j] = spec.level
                } else if spec.scoop, t >= s - 100, t < s {
                    pitch[j] = Int((Double(spec.cents) - 150 * (1 - (t - (s - 100)) / 100)).rounded())
                    level[j] = spec.level - 6
                } else if spec.fall, t >= e, t < e + 150 {
                    pitch[j] = Int((Double(spec.cents) - 400 * (t - e) / 150).rounded())
                    level[j] = spec.level - 10
                }
            }
        }
        let notes = specs.enumerated().map {
            KaraokeMelody.Note(index: $0.offset, startMs: $0.element.start, endMs: $0.element.end, cents: $0.element.cents)
        }
        return KaraokeMelody(hopMs: hop, durationMs: durationMs, tracker: "test", pitch: pitch, level: level, notes: notes)
    }

    /// Phrases of 4–6 notes on a C major scale, a breath between phrases.
    static func song(seconds: Int, seed: UInt64, longNotes: Bool = false, vibrato: Bool = false,
                     slides: Bool = false) -> KaraokeMelody {
        var rng = Rng(state: seed)
        let scale = [0, 200, 400, 500, 700, 900, 1100, 1200]
        var specs: [NoteSpec] = []
        var t = 2000
        while t < seconds * 1000 - 3000 {
            let count = 4 + Int(rng.uniform() * 3)
            for k in 0..<count {
                let length = longNotes && k == count - 1 ? 900 : [250, 350, 450, 600][Int(rng.uniform() * 4)]
                specs.append(NoteSpec(start: t, end: t + length, cents: 6000 + scale[Int(rng.uniform() * Double(scale.count))],
                                      vibrato: vibrato && length >= 600, scoop: slides && k == 0,
                                      fall: slides && k == count - 1, level: 60 + Int(rng.uniform() * 25)))
                t += length + 40
            }
            t += 700
        }
        return melody(specs, durationMs: seconds * 1000)
    }

    struct Singer {
        var offsetCents = 0.0
        var octave = 0
        var lagMs = 0.0
        var jitter = 4.0
        /// Sing the bare notes: none of the artist's vibrato or slides.
        var straight = false
        var randomPitch = false
        var silentAfterMs = Double.infinity
        var flatDynamics = false
        var seed: UInt64 = 11
    }

    static func sing(_ melody: KaraokeMelody, _ singer: Singer) -> [PitchFrame] {
        var rng = Rng(state: singer.seed)
        var frames: [PitchFrame] = []
        var t = 0.0
        while t < Double(melody.durationMs) {
            let heard = t - singer.lagMs
            var cents = 0.0
            var db = -75 + rng.gauss()
            if t < singer.silentAfterMs, heard >= 0 {
                if singer.straight {
                    if let i = melody.noteIndex(atMs: heard) { cents = Double(melody.notes[i].cents) }
                } else {
                    let p = melody.pitch(atMs: heard)
                    if p > 0 { cents = Double(p) }
                }
                if cents > 0 {
                    if singer.randomPitch { cents = 4800 + rng.uniform() * 2400 }
                    cents += singer.offsetCents + Double(singer.octave * 1200) + rng.gauss() * singer.jitter
                    let j = min(melody.frameCount - 1, Int(heard / Double(melody.hopMs)))
                    db = singer.flatDynamics ? -25 + rng.gauss() : Double(melody.level[j]) - 100 + rng.gauss()
                }
            }
            frames.append(PitchFrame(timeMs: t, cents: cents, clarity: cents > 0 ? 0.9 : 0.2, db: db))
            t += 10
        }
        return frames
    }

    static func perform(_ melody: KaraokeMelody, _ singer: Singer, _ difficulty: KaraokeDifficulty = .normal,
                        spoken: Bool? = nil) -> (KaraokeResult, KaraokeJudge) {
        let judge = KaraokeJudge(melody: melody, difficulty: difficulty, spoken: spoken)
        judge.add(sing(melody, singer))
        return (judge.finish(artistName: "Test Artist"), judge)
    }

    // MARK: - Scoring

    static func scoring() {
        let credit = KaraokeDifficulty.normal
        check(credit.pitchCredit(0) == 1 && credit.pitchCredit(50) == 1 && abs(credit.pitchCredit(100) - 0.5) < 1e-9
                && credit.pitchCredit(150) == 0 && credit.pitchCredit(-100) == credit.pitchCredit(100),
              "pitch credit: full, half, none")
        check(credit.timingCredit(0) == 1 && credit.timingCredit(400) == 0 && credit.timingCredit(-185) == 0.5,
              "timing credit")

        let song = song(seconds: 45, seed: 5)
        let (perfect, judge) = perform(song, Singer())
        check(!judge.spoken && judge.units.count > 40, "a sung song is judged note by note (\(judge.units.count))")
        check(perfect.total >= 95, "a singer on every note scores 95+ (\(perfect.total))")
        check(abs(perfect.lagMs) <= 20, "an on-time singer has no lag (\(perfect.lagMs))")
        check(perfect.perfect >= perfect.noteCount * 9 / 10, "nearly every note is Perfect (\(perfect.perfect)/\(perfect.noteCount))")
        check(perfect.octaveShift == 0 && perfect.sungShare > 0.99, "sang it all, in the artist's octave")
        check((perfect.dynamics ?? 0) >= 80, "following the artist's loud and soft parts matches dynamics (\(perfect.dynamics ?? -1))")
        check((perfect.phrasing ?? 0) >= 90, "breathing with the artist is good phrasing (\(perfect.phrasing ?? -1))")
        check((perfect.stability ?? 0) >= 90, "steady held notes (\(perfect.stability ?? -1))")

        let (down, _) = perform(song, Singer(octave: -1))
        check(down.total >= 93 && down.octaveShift == -1, "an octave down still scores and is noted (\(down.total))")
        let (up, _) = perform(song, Singer(octave: 1))
        check(up.total >= 93 && up.octaveShift == 1, "an octave up too")

        let (offKey, _) = perform(song, Singer(offsetCents: 300))
        check(offKey.total < 45 && abs(offKey.lagMs) <= 40, "a minor third off scores low (\(offKey.total), lag \(offKey.lagMs))")
        let (random, _) = perform(song, Singer(randomPitch: true))
        check(random.total < 40, "random notes score low (\(random.total))")

        let (late, _) = perform(song, Singer(lagMs: 180))
        check(abs(late.lagMs - 180) <= 25, "a steady 180 ms lag is found (\(late.lagMs))")
        check(late.total >= 92, "and forgiven (\(late.total))")
        let (early, _) = perform(song, Singer(lagMs: -120))
        check(abs(early.lagMs + 120) <= 25 && early.total >= 92, "a singer ahead of the track too (\(early.lagMs))")
        let (dragging, _) = perform(song, Singer(lagMs: 420))
        check(dragging.total < late.total && dragging.tips.contains { $0.contains("behind") },
              "dragging far behind costs rhythm (\(dragging.total), \(dragging.tips))")

        let easy = perform(song, Singer(offsetCents: 70), .easy).0.total
        let normal = perform(song, Singer(offsetCents: 70), .normal).0.total
        let hard = perform(song, Singer(offsetCents: 70), .hard).0.total
        check(easy > normal && normal > hard && easy >= 95, "70 cents sharp: easy \(easy) > normal \(normal) > hard \(hard)")

        let (flat, _) = perform(song, Singer(offsetCents: -40), .hard)
        check(abs((flat.tendencyCents ?? 0) + 40) <= 10 && flat.tips.contains { $0.contains("flat") },
              "a flat singer hears so (\(flat.tendencyCents ?? 0))")

        let (silent, _) = perform(song, Singer(silentAfterMs: 0))
        check(silent.total == 0 && silent.sungShare == 0, "silence scores zero")
        let (half, _) = perform(song, Singer(silentAfterMs: 22_500))
        check(half.total > 30 && half.total < 75 && abs(half.sungShare - 0.5) < 0.15,
              "singing half the song scores about half (\(half.total), \(half.sungShare))")
        check(half.tips.contains { $0.contains("sat out") }, "and says so")

        let (monotone, _) = perform(song, Singer(flatDynamics: true))
        check((monotone.dynamics ?? 100) < 30, "ignoring the artist's dynamics scores low there (\(monotone.dynamics ?? -1))")

        // Live: frames in 100 ms batches, notes judged as the song passes them.
        let live = KaraokeJudge(melody: song)
        let frames = sing(song, Singer())
        var judged = 0
        for start in stride(from: 0, to: frames.count, by: 10) {
            let batch = Array(frames[start..<min(start + 10, frames.count)])
            live.add(batch)
            judged += live.advance(toSongMs: batch[batch.count - 1].timeMs).count
        }
        check(judged == live.units.count, "every note is judged live (\(judged)/\(live.units.count))")
        check(live.liveScore >= 95 && live.bestCombo >= live.units.count * 9 / 10, "live score and combo (\(live.liveScore))")
        let note = song.notes[3]
        let onPitch = PitchFrame(timeMs: Double(note.startMs + 100), cents: Double(note.cents) - 1180, clarity: 0.9, db: -20)
        check(live.isOnPitch(onPitch) == true, "an octave-down frame on the note is on pitch")
        var offPitch = onPitch
        offPitch.cents += 400
        check(live.isOnPitch(offPitch) == false, "a frame far off the note is not")
        let final = live.finish()
        check(abs(final.total - perfect.total) < 1, "the final score matches judging all at once")

        // Frames arriving out of order land in order.
        let shuffled = KaraokeJudge(melody: song)
        var batches = stride(from: 0, to: frames.count, by: 50).map { Array(frames[$0..<min($0 + 50, frames.count)]) }
        batches.swapAt(10, 11)
        for batch in batches { shuffled.add(batch) }
        check(zip(shuffled.frames, shuffled.frames.dropFirst()).allSatisfy { $0.timeMs <= $1.timeMs },
              "late frames are slotted into place")

        // A stopped song scores what was sung.
        let stopped = KaraokeJudge(melody: song)
        stopped.add(Array(frames.prefix(2000)))
        let partial = stopped.finish(upToMs: 20_000)
        check(partial.noteCount < perfect.noteCount && partial.total >= 93, "stopping early scores the part you sang (\(partial.total))")

        let empty = KaraokeJudge(melody: KaraokeMelody(hopMs: 20, durationMs: 1000, pitch: Array(repeating: 0, count: 50),
                                                       level: Array(repeating: 0, count: 50), notes: []), spoken: false)
        empty.add(frames.prefix(100).map { $0 })
        check(empty.finish().total == 0, "a melody with no notes scores zero without crashing")
    }

    static func slidesAndVibrato() {
        let song = song(seconds: 50, seed: 9, longNotes: true, vibrato: true, slides: true)
        let artist = KaraokeJudge(melody: song)
        if let vibrato = artist.artistVibrato() {
            check(abs(vibrato.rate - 5.5) < 0.6 && abs(vibrato.extent - 60) < 15,
                  "the artist's vibrato is measured (\(vibrato.rate) Hz ±\(vibrato.extent))")
        } else {
            check(false, "the artist's vibrato is measured")
        }

        let (copy, copyJudge) = perform(song, Singer())
        check(copy.vibratoChances >= 3 && copy.vibratoMatched == copy.vibratoChances,
              "copying the artist's vibrato is matched (\(copy.vibratoMatched)/\(copy.vibratoChances))")
        check(copy.slideChances >= 6 && copy.slidesMatched >= copy.slideChances * 8 / 10,
              "copying scoops and falls is matched (\(copy.slidesMatched)/\(copy.slideChances))")
        check(copyJudge.singerVibrato() != nil, "the singer's vibrato is measured for the voice match")

        let (plain, _) = perform(song, Singer(straight: true))
        check(plain.vibratoMatched == 0 && plain.slidesMatched == 0, "singing the bare notes copies none of it")
        check((copy.expression ?? 0) > (plain.expression ?? 0) + 20,
              "expression rewards singing like the artist (\(copy.expression ?? -1) vs \(plain.expression ?? -1))")
        check(copy.total > plain.total, "and so does the total (\(copy.total) vs \(plain.total))")
        check(plain.tips.contains { $0.contains("vibrato") || $0.contains("slides") }, "tips point at what was missing (\(plain.tips))")

        let (hard, _) = perform(song, Singer(), .hard)
        check(hard.pitch >= 90, "vibrato doesn't cost pitch, even on Hard (\(hard.pitch))")

        // A shaky singer: irregular wobble (about ±40 cents) on held notes.
        let judge = KaraokeJudge(melody: song)
        var rng = Rng(state: 99)
        var wander = 0.0
        let wobbly = sing(song, Singer(straight: true)).map { frame -> PitchFrame in
            var frame = frame
            wander = 0.9 * wander + rng.gauss() * 18
            if frame.voiced { frame.cents += wander }
            return frame
        }
        judge.add(wobbly)
        let shaky = judge.finish()
        check((shaky.stability ?? 100) < (plain.stability ?? 0) - 15,
              "a wandering voice is less stable (\(shaky.stability ?? -1) vs \(plain.stability ?? -1))")
    }

    // MARK: - Rapped songs

    /// Lines of syllables: 120 ms loud, 80 ms softer, 800 ms between lines.
    static func rap(seconds: Int) -> KaraokeMelody {
        let hop = 20
        let count = seconds * 1000 / hop
        var level = [Int](repeating: 10, count: count)
        var t = 1000
        while t < seconds * 1000 - 3000 {
            let lineEnd = t + 2400
            while t < lineEnd {
                for ms in stride(from: t, to: t + 200, by: hop) where ms / hop < count {
                    level[ms / hop] = ms - t < 120 ? 78 : 45
                }
                t += 200
            }
            t += 800
        }
        return KaraokeMelody(hopMs: hop, durationMs: seconds * 1000, pitch: Array(repeating: 0, count: count),
                             level: level, notes: [])
    }

    static func rapper(_ melody: KaraokeMelody, lagMs: Double = 0, noise: Bool = false) -> [PitchFrame] {
        var rng = Rng(state: 5)
        return stride(from: 0.0, to: Double(melody.durationMs), by: 10).map { t in
            if noise { return PitchFrame(timeMs: t, cents: 0, clarity: 0.3, db: -30 + rng.gauss()) }
            let j = Int((t - lagMs) / Double(melody.hopMs))
            let level = j >= 0 && j < melody.frameCount ? melody.level[j] : 10
            let loud = level >= 70
            return PitchFrame(timeMs: t, cents: loud ? 5200 + rng.gauss() * 80 : 0, clarity: loud ? 0.8 : 0.2,
                              db: Double(level) - 100 + rng.gauss())
        }
    }

    static func spoken() {
        let song = rap(seconds: 40)
        check(song.isMostlySpoken, "a melody with no held notes reads as rapped")
        let judge = KaraokeJudge(melody: song)
        check(judge.spoken && judge.units.count >= 10, "rapped songs are judged line by line (\(judge.units.count))")
        judge.add(rapper(song))
        let good = judge.finish(artistName: "Test Artist")
        check(good.spoken && good.total >= 85, "rapping with the artist scores well (\(good.total))")
        check((good.rhythm ?? 0) >= 85, "syllables on the beat (\(good.rhythm ?? -1))")

        let noise = KaraokeJudge(melody: song)
        noise.add(rapper(song, noise: true))
        let droning = noise.finish()
        check(droning.total < good.total - 25, "a steady drone isn't rapping (\(droning.total))")

        let quiet = KaraokeJudge(melody: song)
        quiet.add(stride(from: 0.0, to: 40_000, by: 10).map { PitchFrame(timeMs: $0, cents: 0, clarity: 0, db: -80) })
        check(quiet.finish().total == 0, "a silent rapper scores zero")
    }

    // MARK: - Party

    static func party() {
        let song = song(seconds: 90, seed: 21)
        let judge = KaraokeJudge(melody: song)
        let turns = judge.turns(players: 3, targetMs: 20_000)
        check(turns.count >= 3, "a long song splits into turns (\(turns.count))")
        check(turns.enumerated().allSatisfy { $0.element.player == $0.offset % 3 }, "players take turns in order")
        check(turns.first?.units.lowerBound == 0 && turns.last?.units.upperBound == judge.units.count
                && zip(turns, turns.dropFirst()).allSatisfy { $0.units.upperBound == $1.units.lowerBound },
              "turns cover every note once")
        check(turns.dropLast().allSatisfy { $0.endMs - $0.startMs >= 20_000 }, "turns are at least the target length")
        check(judge.turns(players: 1).count == 1, "one player sings it all")

        judge.add(sing(song, Singer(silentAfterMs: Double(turns[0].endMs) + 300)))
        _ = judge.finish()
        let first = judge.summarize(Array(turns[0].units))
        let second = judge.summarize(Array(turns[1].units))
        check(first.total >= 90 && second.total == 0, "each turn scores its own singer (\(first.total), \(second.total))")
    }

    // MARK: - Voice match

    /// A sung vowel: harmonics shaped by formant peaks and a spectral tilt.
    static func voice(formants: [(Double, Double)], tilt: Double, breath: Double = 0, seed: UInt64,
                      seconds: Double = 3, f0: (Double) -> Double) -> [Float] {
        let rate = 16_000.0
        var rng = Rng(state: seed)
        let n = Int(seconds * rate)
        var phase = 0.0
        var out = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let f = f0(Double(i) / rate)
            phase += 2 * .pi * f / rate
            var s = 0.0
            var k = 1
            while Double(k) * f < 7_000 {
                let hz = Double(k) * f
                var envelope = 0.0
                for (centre, width) in formants { envelope += 1 / (1 + pow((hz - centre) / width, 2)) }
                s += envelope * pow(1 + hz / 1000, -tilt) * sin(Double(k) * phase)
                k += 1
            }
            out[i] = s
        }
        let rms = (out.reduce(0) { $0 + $1 * $1 } / Double(n)).squareRoot()
        return out.map { Float(0.1 * $0 / max(rms, 1e-9) + breath * rng.gauss()) }
    }

    static func profile(_ audio: [Float]) -> VoiceProfile? {
        let builder = VoiceProfileBuilder()
        _ = PitchTracker.analyze(audio) { window, frame in builder.add(window, frame: frame) }
        return builder.profile()
    }

    static func voiceProfiles() {
        let open = [(700.0, 110.0), (1220.0, 120.0), (2600.0, 160.0)]
        let close = [(300.0, 70.0), (2300.0, 140.0), (3000.0, 200.0)]
        let melodyA: (Double) -> Double = { 220 * pow(2, 0.25 * sin(2 * .pi * 0.5 * $0)) }
        let melodyB: (Double) -> Double = { 205 * pow(2, 0.2 * sin(2 * .pi * 0.7 * $0 + 1)) }
        guard let a1 = profile(voice(formants: open, tilt: 1, seed: 1, f0: melodyA)),
              let a2 = profile(voice(formants: open, tilt: 1, seed: 2, f0: melodyB)),
              let b = profile(voice(formants: close, tilt: 0.4, seed: 3, f0: melodyA)),
              let airy = profile(voice(formants: open, tilt: 1, breath: 0.02, seed: 4, f0: melodyB)),
              let low = profile(voice(formants: open, tilt: 1, seed: 5) { melodyA($0) / 2 }) else {
            check(false, "voice profiles build from three seconds of singing")
            return
        }
        check(a1.frames >= VoiceProfile.minimumFrames && a1.mfcc.count == 12, "a profile has 12 cepstral coefficients")
        let same = a2.compared(to: a1, artistName: "A")
        let other = b.compared(to: a1, artistName: "A")
        check(same.score >= 75, "the same voice on another tune matches (\(same.score))")
        check(other.score <= same.score - 15, "a different voice matches less (\(other.score) vs \(same.score))")
        check(b.brightness > a1.brightness, "the brighter voice measures brighter")
        check(airy.breathiness > a1.breathiness + 0.02, "a breathy voice measures breathier (\(airy.breathiness) vs \(a1.breathiness))")
        let lower = low.compared(to: a1, artistName: "A")
        check(lower.notes.contains("Lower voice than A") && abs(low.medianCents - (a1.medianCents - 1200)) < 60,
              "an octave lower is noted (\(lower.notes))")
        check(a1.compared(to: a1, artistName: "A").score == 100, "a voice matches itself fully")
        let encoded = try? JSONEncoder().encode(a1)
        check(encoded.flatMap { try? JSONDecoder().decode(VoiceProfile.self, from: $0) } == a1, "profiles round-trip as JSON")
        let builder = VoiceProfileBuilder()
        check(builder.profile() == nil, "no profile from too little singing")
    }
}
