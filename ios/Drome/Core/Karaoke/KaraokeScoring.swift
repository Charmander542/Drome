import Foundation

// MARK: - Difficulty

/// How strict the judge is about pitch, timing and steadiness.
enum KaraokeDifficulty: String, CaseIterable, Codable, Sendable, Identifiable {
    case easy, normal, hard

    var id: String { rawValue }

    var title: String {
        switch self {
        case .easy: return "Easy"
        case .normal: return "Normal"
        case .hard: return "Hard"
        }
    }

    var blurb: String {
        switch self {
        case .easy: return "Close to the note counts"
        case .normal: return "Find the right note"
        case .hard: return "Dead on pitch, right on time"
        }
    }

    /// Cents off the note (octaves ignored) that still earns half credit.
    var toleranceCents: Double {
        switch self {
        case .easy: return 200
        case .normal: return 100
        case .hard: return 50
        }
    }

    /// Full credit within half the tolerance, half at the tolerance, none
    /// past one and a half.
    func pitchCredit(_ cents: Double) -> Double {
        let d = abs(cents)
        let t = toleranceCents
        if d <= t / 2 { return 1 }
        if d >= t * 1.5 { return 0 }
        return 0.5 + 0.5 * cos(.pi * (d - t / 2) / t)
    }

    /// Onset error (ms) with full timing credit, and the error with none.
    private var timingWindow: (full: Double, none: Double) {
        switch self {
        case .easy: return (110, 420)
        case .normal: return (70, 300)
        case .hard: return (45, 220)
        }
    }

    func timingCredit(_ errorMs: Double) -> Double {
        Self.ramp(abs(errorMs), full: timingWindow.full, none: timingWindow.none)
    }

    /// Wobble on a held note (cents RMS) that still counts as steady, and
    /// the wobble that earns nothing.
    private var wobbleWindow: (full: Double, none: Double) {
        switch self {
        case .easy: return (20, 90)
        case .normal: return (12, 60)
        case .hard: return (8, 40)
        }
    }

    func stabilityCredit(_ wobbleCents: Double) -> Double {
        Self.ramp(wobbleCents, full: wobbleWindow.full, none: wobbleWindow.none)
    }

    private static func ramp(_ x: Double, full: Double, none: Double) -> Double {
        if x <= full { return 1 }
        if x >= none { return 0 }
        return 1 - (x - full) / (none - full)
    }
}

// MARK: - Results

enum KaraokeJudgement: String, Codable, Sendable, CaseIterable {
    case perfect, great, good, miss

    init(score: Double) {
        if score >= 0.9 {
            self = .perfect
        } else if score >= 0.75 {
            self = .great
        } else if score >= 0.5 {
            self = .good
        } else {
            self = .miss
        }
    }

    var title: String {
        switch self {
        case .perfect: return "Perfect"
        case .great: return "Great"
        case .good: return "Good"
        case .miss: return "Miss"
        }
    }
}

/// How one note (or, in a rapped song, one line) went.
struct KaraokeNoteResult: Equatable, Sendable {
    var index: Int
    /// 0…1: mostly pitch and how much of the note you held, a little timing.
    var score: Double = 0
    var judgement: KaraokeJudgement = .miss
    /// Share of the note you sang, 0…1.
    var coverage: Double = 0
    /// How in tune you were while singing it, 0…1 (sung notes).
    var pitch: Double?
    /// What counts toward the Pitch (or Flow) score: in tune and held, 0…1.
    /// Nil when you didn't sing the note.
    var accuracy: Double?
    /// Your median distance from the note, cents (+ sharp), octaves ignored.
    var offsetCents: Double?
    /// Your octave against the artist's (-1 = an octave down).
    var octave: Int?
    /// When you came in against the artist, ms (+ late), after your steady lag.
    var timingMs: Double?
    /// Timing credit, 0…1 (rapped lines: share of syllables on the beat).
    var timing: Double?
    /// Held notes: how steady, 0…1.
    var stability: Double?
    var vibrato: KaraokeExpression.Vibrato?
    var scoop = false
    var fall = false

    var sung: Bool { accuracy != nil }
}

/// A finished performance.
struct KaraokeResult: Codable, Equatable, Sendable {
    /// 0…100, two decimals, like a karaoke bar's machine.
    var total: Double = 0
    /// Pitch (Flow for rapped songs), 0…100.
    var pitch: Double = 0
    var rhythm: Double?
    var stability: Double?
    /// How much like the artist: dynamics, vibrato, slides, phrasing. 0…100.
    var expression: Double?
    var spoken = false
    var difficulty: KaraokeDifficulty = .normal
    var keyShift = 0
    /// The singer's steady lag behind the track, ms.
    var lagMs = 0
    var octaveShift = 0
    /// Mean distance from the notes, cents (+ sharp).
    var tendencyCents: Double?
    /// Median onset against the artist after the steady lag, ms (+ late).
    var timingMs: Double?
    var noteCount = 0
    var perfect = 0
    var great = 0
    var good = 0
    var miss = 0
    var bestCombo = 0
    /// Share of the notes you sang at all.
    var sungShare: Double = 0
    var dynamics: Double?
    var vibratoMatched = 0
    var vibratoChances = 0
    var singerVibratoNotes = 0
    var slidesMatched = 0
    var slideChances = 0
    var phrasing: Double?
    /// How much your voice sounds like the artist's, 0…100.
    var voiceMatch: Double?
    var voiceNotes: [String] = []
    var tips: [String] = []

    var grade: String {
        switch total {
        case 97...: return "S"
        case 90..<97: return "A+"
        case 80..<90: return "A"
        case 70..<80: return "B"
        case 55..<70: return "C"
        default: return "D"
        }
    }

    /// Raw 0…1 to the 0…100 the singer sees: lifts the middle so a decent
    /// go lands in the 70s and 80s, the way bar machines feel.
    static func curve(_ raw: Double) -> Double {
        100 * pow(min(max(raw, 0), 1), 0.78)
    }
}

// MARK: - Expression analysis

/// Pitch-contour measurements shared by the singer and the artist.
enum KaraokeExpression {
    struct Vibrato: Codable, Equatable, Sendable {
        /// Hz.
        var rate: Double
        /// ± cents around the note.
        var extent: Double
        /// 0…1: how evenly it repeats.
        var regularity: Double
    }

    /// A voiced moment: song ms and MIDI cents.
    struct Sample: Equatable, Sendable {
        var t: Double
        var c: Double
    }

    /// Vibrato in a held contour (cents, one every `hopMs`): a steady
    /// 3.5–9.5 Hz swing of at least ±15 cents.
    static func vibrato(in contour: [Double], hopMs: Double) -> Vibrato? {
        let n = contour.count
        guard hopMs > 0, n >= 8, Double(n - 1) * hopMs >= 380 else { return nil }
        let fs = 1000 / hopMs
        let residual = detrended(contour)
        let minLag = max(2, Int(fs / 9.5))
        // At least one and a half cycles must fit.
        let maxLag = min(Int((fs / 3.5).rounded(.up)), Int(Double(n) / 1.6))
        guard maxLag > minLag, maxLag + 1 < n else { return nil }
        func autocorrelation(_ lag: Int) -> Double {
            var xy = 0.0
            var xx = 0.0
            var yy = 0.0
            for i in 0..<(n - lag) {
                let a = residual[i]
                let b = residual[i + lag]
                xy += a * b
                xx += a * a
                yy += b * b
            }
            let d = (xx * yy).squareRoot()
            return d > 0 ? xy / d : 0
        }
        var values = [Double](repeating: 0, count: maxLag + 2)
        for lag in (minLag - 1)...(maxLag + 1) { values[lag] = autocorrelation(lag) }
        var bestLag = 0
        var best = 0.3
        for lag in minLag...maxLag where values[lag] > best && values[lag] >= values[lag - 1] && values[lag] >= values[lag + 1] {
            best = values[lag]
            bestLag = lag
        }
        guard bestLag > 0 else { return nil }
        // A faster wobble also repeats at a half or a third of the lag: a
        // tremor, not vibrato.
        for divisor in [2.0, 3.0] {
            let sub = Int((Double(bestLag) / divisor).rounded())
            if sub >= 2, autocorrelation(sub) > 0.5 * best { return nil }
        }
        var period = Double(bestLag)
        let a = values[bestLag - 1]
        let b = values[bestLag]
        let c = values[bestLag + 1]
        let denominator = a - 2 * b + c
        if denominator < -1e-9 {
            period += max(-0.5, min(0.5, 0.5 * (a - c) / denominator))
        }
        let rms = (residual.reduce(0) { $0 + $1 * $1 } / Double(n)).squareRoot()
        let extent = rms * 2.0.squareRoot()
        let rate = fs / period
        guard extent >= 15, extent <= 250, rate >= 3.5, rate <= 9.5 else { return nil }
        return Vibrato(rate: rate, extent: extent, regularity: best)
    }

    /// A scoop: the voice starts at least 80 cents under `target` and slides
    /// up into it as the note begins (not a slide over from the last note).
    static func scoop(_ samples: [Sample], target: Double, noteStart: Double) -> Bool {
        guard let arrival = samples.firstIndex(where: {
            $0.t >= noteStart - 120 && abs(PitchMath.foldedDistance($0.c, target)) <= 50
        }), samples[arrival].t <= noteStart + 250 else { return false }
        var previous = samples[arrival]
        var relative = PitchMath.foldedDistance(previous.c, target)
        var lowest = relative
        var earliest = relative
        var count = 0
        var i = arrival - 1
        while i >= 0, previous.t - samples[i].t <= 45 {
            // Voiced well before: carried over from the note before.
            guard samples[arrival].t - samples[i].t <= 220 else { return false }
            relative += PitchMath.foldedDistance(samples[i].c, previous.c)
            lowest = min(lowest, relative)
            earliest = relative
            previous = samples[i]
            count += 1
            i -= 1
        }
        return count >= 2 && lowest <= -80 && earliest <= -60 && lowest >= -700
    }

    /// A fall: the voice leaves `target` near the note's end, drops at least
    /// 150 cents and stops (not a slide on into the next note).
    static func fall(_ samples: [Sample], target: Double, noteEnd: Double) -> Bool {
        guard let leave = samples.lastIndex(where: {
            $0.t >= noteEnd - 300 && $0.t <= noteEnd + 80 && abs(PitchMath.foldedDistance($0.c, target)) <= 50
        }) else { return false }
        var previous = samples[leave]
        var relative = PitchMath.foldedDistance(previous.c, target)
        var lowest = relative
        var count = 0
        var i = leave + 1
        while i < samples.count, samples[i].t - previous.t <= 45 {
            guard samples[i].t - samples[leave].t <= 350 else { return false }
            relative += PitchMath.foldedDistance(samples[i].c, previous.c)
            lowest = min(lowest, relative)
            previous = samples[i]
            count += 1
            i += 1
        }
        return count >= 2 && lowest <= -150 && lowest >= -1300
    }

    /// Cents moved by whole octaves to follow on from each other (undoing a
    /// tracker's octave slips), the whole line then sat nearest `anchor`.
    static func unwrap(_ cents: [Double], near anchor: Double) -> [Double] {
        guard let first = cents.first else { return [] }
        var out: [Double] = []
        out.reserveCapacity(cents.count)
        var previous = PitchMath.nearestOctave(first, to: anchor)
        out.append(previous)
        for c in cents.dropFirst() {
            previous = PitchMath.nearestOctave(c, to: previous)
            out.append(previous)
        }
        if let middle = median(out) {
            let shift = 1200 * Double(PitchMath.octaveOffset(anchor, from: middle))
            if shift != 0 { out = out.map { $0 + shift } }
        }
        return out
    }

    /// The longest stretch without a gap over `maxGapMs`, resampled every
    /// `hopMs`.
    static func uniformRun(_ samples: [Sample], hopMs: Double, maxGapMs: Double) -> [Double] {
        guard samples.count >= 2, hopMs > 0 else { return samples.map(\.c) }
        var best = 0..<1
        var start = 0
        for i in 1...samples.count where i == samples.count || samples[i].t - samples[i - 1].t > maxGapMs {
            if samples[i - 1].t - samples[start].t > samples[best.upperBound - 1].t - samples[best.lowerBound].t {
                best = start..<i
            }
            start = i
        }
        let run = samples[best]
        guard let first = run.first, let last = run.last, last.t > first.t else { return run.map(\.c) }
        var out: [Double] = []
        var k = run.startIndex
        var t = first.t
        while t <= last.t + 1e-6 {
            while k + 1 < run.endIndex, run[k + 1].t <= t { k += 1 }
            if k + 1 < run.endIndex {
                let a = run[k]
                let b = run[k + 1]
                let f = b.t > a.t ? (t - a.t) / (b.t - a.t) : 0
                out.append(a.c + (b.c - a.c) * f)
            } else {
                out.append(run[k].c)
            }
            t += hopMs
        }
        return out
    }

    static func movingAverage(_ x: [Double], radius: Int) -> [Double] {
        guard radius > 0, x.count > 1 else { return x }
        var prefix = [0.0]
        prefix.reserveCapacity(x.count + 1)
        for v in x { prefix.append(prefix[prefix.count - 1] + v) }
        return x.indices.map { i in
            let lo = max(0, i - radius)
            let hi = min(x.count - 1, i + radius)
            return (prefix[hi + 1] - prefix[lo]) / Double(hi - lo + 1)
        }
    }

    /// `x` minus its least-squares quadratic (slow drift and bends).
    static func detrended(_ x: [Double]) -> [Double] {
        let n = x.count
        guard n >= 4 else {
            let mean = x.isEmpty ? 0 : x.reduce(0, +) / Double(n)
            return x.map { $0 - mean }
        }
        func u(_ i: Int) -> Double { 2 * Double(i) / Double(n - 1) - 1 }
        var s = [Double](repeating: 0, count: 5)
        var t = [Double](repeating: 0, count: 3)
        for i in 0..<n {
            var p = 1.0
            for k in 0..<5 {
                s[k] += p
                if k < 3 { t[k] += x[i] * p }
                p *= u(i)
            }
        }
        let m = [[s[0], s[1], s[2]], [s[1], s[2], s[3]], [s[2], s[3], s[4]]]
        guard let fit = solve3(m, t) else {
            let mean = x.reduce(0, +) / Double(n)
            return x.map { $0 - mean }
        }
        return (0..<n).map { i in
            let v = u(i)
            return x[i] - (fit[0] + fit[1] * v + fit[2] * v * v)
        }
    }

    /// RMS distance from the least-squares line: wobble, with a slow drift
    /// left to the pitch score.
    static func wobble(_ x: [Double]) -> Double {
        guard x.count >= 3 else { return 0 }
        let n = Double(x.count)
        let meanIndex = (n - 1) / 2
        let mean = x.reduce(0, +) / n
        var sxy = 0.0
        var sxx = 0.0
        for (i, v) in x.enumerated() {
            let di = Double(i) - meanIndex
            sxy += di * (v - mean)
            sxx += di * di
        }
        let slope = sxx > 0 ? sxy / sxx : 0
        var squares = 0.0
        for (i, v) in x.enumerated() {
            let fit = mean + slope * (Double(i) - meanIndex)
            squares += (v - fit) * (v - fit)
        }
        return (squares / n).squareRoot()
    }

    static func pearson(_ a: [Double], _ b: [Double]) -> Double? {
        let n = min(a.count, b.count)
        guard n >= 3 else { return nil }
        let ma = a.prefix(n).reduce(0, +) / Double(n)
        let mb = b.prefix(n).reduce(0, +) / Double(n)
        var sab = 0.0
        var saa = 0.0
        var sbb = 0.0
        for i in 0..<n {
            let da = a[i] - ma
            let db = b[i] - mb
            sab += da * db
            saa += da * da
            sbb += db * db
        }
        guard saa > 1e-9, sbb > 1e-9 else { return nil }
        return sab / (saa * sbb).squareRoot()
    }

    static func median(_ x: [Double]) -> Double? {
        guard !x.isEmpty else { return nil }
        let s = x.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    /// Syllable starts: loudness (`db`) rising at least `minRise` over `span`
    /// steps, at the peak of that rise, above `floor`, `minGapMs` apart.
    static func onsets(times: [Double], db: [Double], floor: Double, minRise: Double,
                       span: Int, minGapMs: Double) -> [Double] {
        let n = min(times.count, db.count)
        guard span > 0, n > span + 1 else { return [] }
        var rise = [Double](repeating: 0, count: n)
        for i in span..<n { rise[i] = db[i] - db[i - span] }
        var out: [Double] = []
        for i in span..<n where rise[i] >= minRise && db[i] >= floor {
            let next = i + 1 < n ? rise[i + 1] : -Double.infinity
            guard rise[i] >= rise[i - 1], rise[i] > next else { continue }
            // Report where the rise began.
            let start = times[i - span + 1]
            if let last = out.last, start - last < minGapMs { continue }
            out.append(start)
        }
        return out
    }

    private static func solve3(_ m: [[Double]], _ v: [Double]) -> [Double]? {
        func det(_ a: [[Double]]) -> Double {
            a[0][0] * (a[1][1] * a[2][2] - a[1][2] * a[2][1])
                - a[0][1] * (a[1][0] * a[2][2] - a[1][2] * a[2][0])
                + a[0][2] * (a[1][0] * a[2][1] - a[1][1] * a[2][0])
        }
        let d = det(m)
        guard abs(d) > 1e-12 else { return nil }
        return (0..<3).map { column in
            var replaced = m
            for row in 0..<3 { replaced[row][column] = v[row] }
            return det(replaced) / d
        }
    }
}

// MARK: - Judge

/// Scores a singer against the artist's melody, live and at the end.
///
/// Frames arrive on the song's timeline as the singer heard it. Whatever
/// steady lag is left (reaction time, an unreported output delay) is found
/// by trying every lag from -300 to +500 ms and keeping the one where the
/// singer's voice lines up best with the artist's: singing where they sing,
/// and holding one steady interval to their pitch (any interval, so a singer
/// stuck a third off still lines up). Notes are judged at that lag. Octaves
/// never count against anyone.
///
/// Main-thread only.
final class KaraokeJudge {
    /// What gets judged: the melody's notes, or for a rapped song its lines.
    struct Unit: Equatable, Sendable {
        var index: Int
        var startMs: Int
        var endMs: Int
        /// The note, MIDI cents; nil for a rapped line.
        var cents: Int?

        var durationMs: Int { endMs - startMs }
    }

    /// Mic-passing turns for a party.
    struct Turn: Equatable, Sendable {
        var player: Int
        var units: Range<Int>
        var startMs: Int
        var endMs: Int
    }

    /// Steady lags tried, ms (+ the singer behind the track).
    static let lagCandidates: [Double] = Array(stride(from: -300.0, through: 500.0, by: 20.0))

    let melody: KaraokeMelody
    let difficulty: KaraokeDifficulty
    let spoken: Bool
    let units: [Unit]
    /// Singer frames at least this loud (dBFS) count as voice even unpitched.
    var activeDb: Double

    private(set) var frames: [PitchFrame] = []
    private(set) var results: [KaraokeNoteResult?]
    /// Units `0..<judgedCount` have results.
    private(set) var judgedCount = 0
    private(set) var lagMs: Double
    private(set) var combo = 0
    private(set) var bestCombo = 0

    private let priorLagMs: Double
    private let artistActiveLevel: Int
    private var lagScores: [Double]
    /// Per lag, how far the singer sat from the artist: 24 bins of 50 cents
    /// round the octave.
    private var lagIntervals: [[Double]]
    private var lagFrames = 0
    private var artist: [ArtistTraits] = []
    private var artistOnsets: [Double] = []
    /// Units with an onset to time (not a note tied to the same note before it).
    private var timed: [Bool] = []

    private struct ArtistTraits {
        var vibrato: KaraokeExpression.Vibrato?
        var scoop = false
        var fall = false
    }

    init(melody: KaraokeMelody, difficulty: KaraokeDifficulty = .normal, spoken: Bool? = nil,
         priorLagMs: Double = 0, activeDb: Double = -50) {
        let isSpoken = spoken ?? melody.isMostlySpoken
        let levels = melody.level.filter { $0 > 0 }.sorted()
        let activeLevel = levels.isEmpty ? Int.max : max(30, levels[levels.count / 2] - 15)
        let lag = min(max(priorLagMs, Self.lagCandidates[0]), Self.lagCandidates[Self.lagCandidates.count - 1])
        let units = isSpoken
            ? Self.lines(in: melody, activeLevel: activeLevel)
            : melody.notes.map { Unit(index: $0.index, startMs: $0.startMs, endMs: $0.endMs, cents: $0.cents) }
        self.melody = melody
        self.difficulty = difficulty
        self.spoken = isSpoken
        self.activeDb = activeDb
        self.priorLagMs = lag
        self.lagMs = lag
        self.artistActiveLevel = activeLevel
        self.units = units
        results = Array(repeating: nil, count: units.count)
        lagScores = Array(repeating: 0, count: Self.lagCandidates.count)
        lagIntervals = Array(repeating: Array(repeating: 0, count: 24), count: Self.lagCandidates.count)
        prepareArtist()
    }

    // MARK: Live

    func add(_ newFrames: [PitchFrame]) {
        for frame in newFrames {
            if let last = frames.last, frame.timeMs < last.timeMs {
                frames.insert(frame, at: lowerBound(frame.timeMs))
            } else {
                frames.append(frame)
            }
            accumulateLag(frame)
        }
    }

    /// Judges every unit the song has moved past, returning the new results.
    @discardableResult
    func advance(toSongMs now: Double) -> [KaraokeNoteResult] {
        updateLag()
        var judged: [KaraokeNoteResult] = []
        while judgedCount < units.count {
            let unit = units[judgedCount]
            guard now >= Double(unit.endMs) + max(0, lagMs) + 150 else { break }
            let result = judge(unit, lag: lagMs)
            results[judgedCount] = result
            judgedCount += 1
            if result.judgement == .miss {
                combo = 0
            } else {
                combo += 1
                bestCombo = max(bestCombo, combo)
            }
            judged.append(result)
        }
        return judged
    }

    /// Drops what was heard from `ms` on (a resume replays a moment before
    /// the pause) and reopens the notes that hadn't finished by then.
    func rewind(toMs ms: Double) {
        frames.removeSubrange(lowerBound(ms)..<frames.count)
        while judgedCount > 0, Double(units[judgedCount - 1].endMs) + max(0, lagMs) + 150 > ms {
            judgedCount -= 1
            results[judgedCount] = nil
        }
        combo = 0
    }

    /// Running score over what's been judged, 0…100.
    var liveScore: Double {
        var weights = 0.0
        var sum = 0.0
        for i in 0..<judgedCount {
            guard let result = results[i] else { continue }
            let w = Self.weight(units[i])
            weights += w
            sum += w * result.score
        }
        return weights > 0 ? KaraokeResult.curve(sum / weights) : 0
    }

    var progress: Double { units.isEmpty ? 0 : Double(judgedCount) / Double(units.count) }

    /// Whether a live frame sits on the note playing (nil between notes, for
    /// rapped songs, or when unvoiced).
    func isOnPitch(_ frame: PitchFrame) -> Bool? {
        guard !spoken, frame.voiced, let i = melody.noteIndex(atMs: frame.timeMs - lagMs) else { return nil }
        return abs(PitchMath.foldedDistance(frame.cents, Double(melody.notes[i].cents))) <= difficulty.toleranceCents
    }

    // MARK: Final

    /// Re-judges everything at the best lag for the whole song and scores
    /// the units that started before `upToMs` (where a stopped song ended).
    func finish(upToMs: Double = .infinity, artistName: String = "",
                singerVoice: VoiceProfile? = nil, artistVoice: VoiceProfile? = nil) -> KaraokeResult {
        updateLag(minimumFrames: 100)
        for i in units.indices { results[i] = judge(units[i], lag: lagMs) }
        judgedCount = units.count
        let included = units.indices.filter { Double(units[$0].startMs) < upToMs - 300 }
        return summarize(Array(included), artistName: artistName, singerVoice: singerVoice, artistVoice: artistVoice)
    }

    /// Scores a set of judged units (a party player's turns, say).
    func summarize(_ indices: [Int], artistName: String = "",
                   singerVoice: VoiceProfile? = nil, artistVoice: VoiceProfile? = nil) -> KaraokeResult {
        let name = artistName.isEmpty ? "the artist" : artistName
        let picked: [(unit: Unit, result: KaraokeNoteResult)] = indices.compactMap { i in
            guard units.indices.contains(i), let result = results[i] else { return nil }
            return (units[i], result)
        }
        var out = KaraokeResult()
        out.spoken = spoken
        out.difficulty = difficulty
        out.lagMs = Int(lagMs.rounded())
        out.noteCount = picked.count
        guard !picked.isEmpty else { return out }

        var run = 0
        for item in picked {
            switch item.result.judgement {
            case .perfect: out.perfect += 1
            case .great: out.great += 1
            case .good: out.good += 1
            case .miss: out.miss += 1
            }
            run = item.result.judgement == .miss ? 0 : run + 1
            out.bestCombo = max(out.bestCombo, run)
        }
        let sung = picked.filter { $0.result.sung }
        out.sungShare = Double(sung.count) / Double(picked.count)
        guard out.sungShare >= 0.03 else {
            out.tips = ["Sing along! The mic didn't hear you."]
            return out
        }

        // Pitch (or flow): every unit counts, unsung ones as zero.
        let pitch = Self.weightedMean(picked.map { ($0.result.accuracy ?? 0, Self.weight($0.unit)) }) ?? 0

        // Rhythm: onsets, unsung ones as zero, less for singing over rests
        // or dragging far behind.
        var rhythmItems: [(Double, Double)] = []
        for item in picked where timed[item.unit.index] {
            if item.result.sung {
                if let timing = item.result.timing { rhythmItems.append((timing, Self.weight(item.unit))) }
            } else {
                rhythmItems.append((0, Self.weight(item.unit)))
            }
        }
        var rhythm = rhythmItems.count >= 3 ? Self.weightedMean(rhythmItems) : nil
        if let value = rhythm {
            let span = (Double(picked[0].unit.startMs), Double(picked[picked.count - 1].unit.endMs))
            let extra = extraShare(from: span.0, to: span.1)
            let drag = min(0.4, max(0, abs(lagMs) - 200) / 750)
            rhythm = value * (1 - 0.5 * extra) * (1 - drag)
        }

        // Stability: held notes, unheld ones as zero.
        var stability: Double?
        if !spoken {
            let held = picked.filter { $0.unit.durationMs >= 400 }
            if held.count >= 2 {
                stability = Self.weightedMean(held.map { ($0.result.stability ?? 0, Self.weight($0.unit)) })
            }
        }

        // Expression: how like the artist.
        var parts: [(Double, Double)] = []
        if let r = dynamicsCorrelation(picked.map { $0.unit }) {
            let credit = min(1, max(0, (r - 0.1) / 0.6)) * out.sungShare
            out.dynamics = (credit * 1000).rounded() / 10
            parts.append((credit, 0.35))
        }
        if !spoken {
            var vibratoCredit = 0.0
            var slideMatched = 0
            var slideChances = 0
            var slideExtra = 0
            for item in picked {
                let traits = artist[item.unit.index]
                let mine = item.result
                if mine.vibrato != nil { out.singerVibratoNotes += 1 }
                if let theirs = traits.vibrato {
                    out.vibratoChances += 1
                    if let yours = mine.vibrato {
                        out.vibratoMatched += 1
                        vibratoCredit += 0.5 + 0.5 * exp(-abs(yours.rate - theirs.rate) / 1.5)
                            * exp(-abs(yours.extent - theirs.extent) / 50)
                    }
                }
                if traits.scoop {
                    slideChances += 1
                    if mine.scoop { slideMatched += 1 }
                } else if mine.scoop {
                    slideExtra += 1
                }
                if traits.fall {
                    slideChances += 1
                    if mine.fall { slideMatched += 1 }
                } else if mine.fall {
                    slideExtra += 1
                }
            }
            out.slidesMatched = slideMatched
            out.slideChances = slideChances
            if out.vibratoChances >= 1 {
                parts.append((vibratoCredit / Double(out.vibratoChances), 0.25))
            }
            if slideChances >= 2 {
                let credit = Double(slideMatched) / Double(slideChances)
                    - 0.25 * Double(slideExtra) / Double(max(slideChances, 4))
                parts.append((min(1, max(0, credit)), 0.2))
            }
        }
        if let phrasing = phrasing(picked) {
            out.phrasing = (phrasing * 1000).rounded() / 10
            parts.append((phrasing, 0.2))
        }
        let expression = Self.weightedMean(parts)

        var components: [(Double, Double)] = [(pitch, 0.6)]
        if let rhythm { components.append((rhythm, 0.15)) }
        if let stability { components.append((stability, 0.1)) }
        if let expression {
            // Phrasing and dynamics mean little on the wrong notes: the total
            // counts expression in full once you're mostly on pitch, down to
            // 30% at none. The breakdown still shows what you did.
            let onNotes = spoken ? 1 : 0.3 + 0.7 * min(1, pitch / 0.7)
            components.append((expression * onNotes, 0.15))
        }
        let raw = Self.weightedMean(components) ?? 0
        out.total = (KaraokeResult.curve(raw) * 100).rounded() / 100
        out.pitch = (pitch * 1000).rounded() / 10
        out.rhythm = rhythm.map { ($0 * 1000).rounded() / 10 }
        out.stability = stability.map { ($0 * 1000).rounded() / 10 }
        out.expression = expression.map { ($0 * 1000).rounded() / 10 }

        let offsets = sung.compactMap { item in item.result.offsetCents.map { ($0, Self.weight(item.unit)) } }
        out.tendencyCents = Self.weightedMean(offsets).map { $0.rounded() }
        out.timingMs = KaraokeExpression.median(sung.compactMap { $0.result.timingMs }).map { $0.rounded() }
        let octaves = sung.compactMap { $0.result.octave }.map(Double.init)
        out.octaveShift = Int(KaraokeExpression.median(octaves)?.rounded() ?? 0)

        if let singerVoice, let artistVoice {
            let comparison = singerVoice.compared(to: artistVoice, artistName: artistName)
            out.voiceMatch = comparison.score
            out.voiceNotes = comparison.notes
        }
        out.tips = tips(for: out, picked: picked, pitch: pitch, rhythm: rhythm, stability: stability, name: name)
        return out
    }

    /// The song cut into mic-passing turns of about `targetMs`, at rests,
    /// players taking them in order.
    func turns(players: Int, targetMs: Int = 20_000) -> [Turn] {
        guard let first = units.first, let last = units.last else { return [] }
        guard players > 1 else {
            return [Turn(player: 0, units: 0..<units.count, startMs: first.startMs, endMs: last.endMs)]
        }
        var turns: [Turn] = []
        var start = 0
        for i in units.indices {
            let isLast = i == units.count - 1
            let span = units[i].endMs - units[start].startMs
            let gap = isLast ? Int.max : units[i + 1].startMs - units[i].endMs
            if isLast || (span >= targetMs && gap >= 500) || (span >= targetMs * 2 && gap >= 150) {
                turns.append(Turn(player: turns.count % players, units: start..<(i + 1),
                                  startMs: units[start].startMs, endMs: units[i].endMs))
                start = i + 1
            }
        }
        // A short tail joins the turn before it.
        if turns.count >= 2, let tail = turns.last, tail.endMs - tail.startMs < targetMs / 3 {
            turns.removeLast()
            let previous = turns.removeLast()
            turns.append(Turn(player: previous.player, units: previous.units.lowerBound..<tail.units.upperBound,
                              startMs: previous.startMs, endMs: tail.endMs))
        }
        return turns
    }

    /// Vibrato across the singer's notes (median of the notes that had it).
    func singerVibrato() -> (rate: Double, extent: Double)? {
        Self.typical(results.compactMap { $0?.vibrato })
    }

    /// Vibrato across the artist's notes.
    func artistVibrato() -> (rate: Double, extent: Double)? {
        Self.typical(artist.compactMap(\.vibrato))
    }

    // MARK: Lag

    private func accumulateLag(_ frame: PitchFrame) {
        guard frame.voiced || frame.db >= activeDb else { return }
        lagFrames += 1
        let hop = Double(melody.hopMs)
        let count = melody.frameCount
        for (k, lag) in Self.lagCandidates.enumerated() {
            let j = Int(((frame.timeMs - lag) / hop).rounded(.down))
            guard j >= 0, j < count else {
                lagScores[k] -= 1
                continue
            }
            let artistPitch = melody.pitch[j]
            lagScores[k] += artistPitch > 0 || melody.level[j] >= artistActiveLevel ? 1 : -1
            if !spoken, frame.voiced, artistPitch > 0 {
                let x = (PitchMath.foldedDistance(frame.cents, Double(artistPitch)) + 600) / 50
                let bin = Int(x.rounded(.down))
                let fraction = x - Double(bin)
                lagIntervals[k][bin % 24] += 1 - fraction
                lagIntervals[k][(bin + 1) % 24] += fraction
            }
        }
    }

    private func updateLag(minimumFrames: Int = 300) {
        guard lagFrames >= minimumFrames else {
            lagMs = priorLagMs
            return
        }
        let n = Double(lagFrames)
        // Activity plus the strongest 100-cent interval band, with a slight
        // pull toward the lag this route had before.
        let values = Self.lagCandidates.enumerated().map { k, lag -> Double in
            let bins = lagIntervals[k]
            var peak = 0.0
            for b in 0..<24 { peak = max(peak, bins[b] + bins[(b + 1) % 24]) }
            return (lagScores[k] + peak) / n - 0.02 * abs(lag - priorLagMs) / 100
        }
        var best = 0
        for k in values.indices where values[k] > values[best] { best = k }
        var lag = Self.lagCandidates[best]
        if best > 0, best < values.count - 1 {
            let a = values[best - 1]
            let b = values[best]
            let c = values[best + 1]
            let denominator = a - 2 * b + c
            if denominator < -1e-9 {
                lag += 20 * max(-0.5, min(0.5, 0.5 * (a - c) / denominator))
            }
        }
        lagMs = lag
    }

    // MARK: Judging units

    private func judge(_ unit: Unit, lag: Double) -> KaraokeNoteResult {
        if let cents = unit.cents {
            return judgeNote(unit, target: Double(cents), lag: lag)
        }
        return judgeLine(unit, lag: lag)
    }

    private func judgeNote(_ unit: Unit, target: Double, lag: Double) -> KaraokeNoteResult {
        let s = Double(unit.startMs)
        let e = Double(unit.endMs)
        let duration = e - s
        let voiced = frames[frameRange(from: s + lag, to: e + lag)].filter(\.voiced)
        let coverage = min(1, Double(voiced.count) / max(1, duration / 10))
        var result = KaraokeNoteResult(index: unit.index, coverage: coverage)
        guard coverage >= 0.15, voiced.count >= 3 else { return result }

        let contour = KaraokeExpression.unwrap(voiced.map(\.cents), near: target)
        let attack = min(80, duration * 0.25)
        var held: [KaraokeExpression.Sample] = []
        for (frame, c) in zip(voiced, contour) where frame.timeMs - lag >= s + attack {
            held.append(.init(t: frame.timeMs - lag, c: c))
        }
        if held.count < 3 {
            held = zip(voiced, contour).map { .init(t: $0.timeMs - lag, c: $1) }
        }

        // Vibrato first, then pitch on the line with the vibrato smoothed out.
        var vibrato: KaraokeExpression.Vibrato?
        if duration >= 420 {
            let run = KaraokeExpression.uniformRun(held.filter { $0.t <= e - 40 }, hopMs: 10, maxGapMs: 45)
            vibrato = KaraokeExpression.vibrato(in: run, hopMs: 10)
        }
        let radius = vibrato.map { max(2, Int((50 / $0.rate).rounded())) } ?? 3
        let smooth = KaraokeExpression.movingAverage(held.map(\.c), radius: radius)
        let core = smooth.count > 2 * radius + 6 ? Array(smooth[radius..<(smooth.count - radius)]) : smooth
        let offsets = core.map { $0 - target }
        let median = KaraokeExpression.median(offsets) ?? 0
        let frameCredit = offsets.reduce(0) { $0 + difficulty.pitchCredit($1) } / Double(max(1, offsets.count))
        let pitch = 0.4 * difficulty.pitchCredit(median) + 0.6 * frameCredit
        let accuracy = pitch * min(1, coverage / 0.6)

        result.pitch = pitch
        result.accuracy = accuracy
        result.offsetCents = median
        result.octave = KaraokeExpression.median(voiced.map(\.cents)).map { PitchMath.octaveOffset($0, from: target) }
        if duration >= 400, coverage >= 0.5, core.count >= 20 {
            result.stability = difficulty.stabilityCredit(KaraokeExpression.wobble(core))
        }
        if timed[unit.index] {
            result.timingMs = onsetError(unit, target: target, lag: lag)
            result.timing = result.timingMs.map(difficulty.timingCredit)
        }
        result.vibrato = vibrato
        // Slides against where this singer centres the note.
        let reference = target + median
        let around = singerSamples(from: s - 250, to: e + 500, lag: lag)
        result.scoop = KaraokeExpression.scoop(around, target: reference, noteStart: s)
        result.fall = KaraokeExpression.fall(around, target: reference, noteEnd: e)
        result.score = 0.8 * accuracy + 0.2 * (result.timing ?? accuracy)
        result.judgement = KaraokeJudgement(score: result.score)
        return result
    }

    /// When the singer arrived on the note, ms against its start.
    private func onsetError(_ unit: Unit, target: Double, lag: Double) -> Double? {
        let s = Double(unit.startMs)
        var searchFrom = s - 200
        var tolerance = max(difficulty.toleranceCents, 100)
        var afterRest = true
        if unit.index > 0 {
            let previous = units[unit.index - 1]
            searchFrom = max(searchFrom, Double(previous.endMs) - 20)
            afterRest = unit.startMs - previous.endMs >= 150
            if let cents = previous.cents {
                let interval = abs(PitchMath.foldedDistance(Double(cents), target))
                tolerance = min(tolerance, max(50, interval * 0.5))
            }
        }
        let searchTo = s + min(350, Double(unit.durationMs) + 100)
        let window = Array(frames[frameRange(from: searchFrom + lag, to: searchTo + lag)])
        func onNote(_ f: PitchFrame) -> Bool {
            f.voiced && abs(PitchMath.foldedDistance(f.cents, target)) <= tolerance
        }
        for i in window.indices where onNote(window[i]) {
            let ahead = window[(i + 1)..<min(i + 4, window.count)]
            let agree = ahead.filter(onNote).count
            if agree >= 2 || (ahead.count < 3 && agree == ahead.count) {
                return window[i].timeMs - lag - s
            }
        }
        // Off the note: when the voice came in after the rest will do.
        guard afterRest else { return nil }
        var quiet = 0
        for frame in window {
            if frame.voiced {
                if quiet >= 5 { return frame.timeMs - lag - s }
                quiet = 0
            } else {
                quiet += 1
            }
        }
        return nil
    }

    private func judgeLine(_ unit: Unit, lag: Double) -> KaraokeNoteResult {
        let hop = Double(melody.hopMs)
        let s = Double(unit.startMs)
        let e = Double(unit.endMs)
        var activeHops = 0
        var matched = 0
        let lo = max(0, Int(s / hop))
        let hi = min(melody.frameCount, Int((e / hop).rounded(.up)))
        if lo < hi {
            for j in lo..<hi where artistActive(j) {
                activeHops += 1
                let range = frameRange(from: Double(j) * hop + lag, to: Double(j + 1) * hop + lag)
                if frames[range].contains(where: { $0.voiced || $0.db >= activeDb }) { matched += 1 }
            }
        }
        let coverage = activeHops > 0 ? Double(matched) / Double(activeHops) : 0
        var result = KaraokeNoteResult(index: unit.index, coverage: coverage)
        guard coverage >= 0.15 else { return result }

        let theirs = artistOnsets(in: unit)
        let window = frames[frameRange(from: s - 150 + lag, to: e + 150 + lag)]
        let yours = KaraokeExpression.onsets(times: window.map { $0.timeMs - lag }, db: window.map(\.db),
                                             floor: activeDb, minRise: 6, span: 3, minGapMs: 80)
        var offsets: [Double] = []
        for onset in theirs {
            if let nearest = yours.min(by: { abs($0 - onset) < abs($1 - onset) }), abs(nearest - onset) <= 120 {
                offsets.append(nearest - onset)
            }
        }
        let flow = min(1, coverage / 0.7)
        let onTime: Double? = theirs.count >= 2 ? Double(offsets.count) / Double(theirs.count) : nil
        let accuracy = onTime.map { 0.5 * flow + 0.5 * $0 } ?? flow
        result.accuracy = accuracy
        result.timing = onTime
        result.timingMs = KaraokeExpression.median(offsets)
        result.score = accuracy
        result.judgement = KaraokeJudgement(score: accuracy)
        return result
    }

    // MARK: Song-wide measures

    /// Share of the singer's voice over the span that fell well away from any
    /// note while the artist was silent.
    private func extraShare(from start: Double, to end: Double) -> Double {
        let hop = Double(melody.hopMs)
        var voiced = 0
        var extra = 0
        var u = 0
        for frame in frames[frameRange(from: start + lagMs, to: end + lagMs)] where frame.voiced {
            voiced += 1
            let t = frame.timeMs - lagMs
            while u < units.count, Double(units[u].endMs) + 250 < t { u += 1 }
            let nearUnit = u < units.count && Double(units[u].startMs) - 250 <= t
            if nearUnit { continue }
            let j = Int(t / hop)
            if j >= 0, j < melody.frameCount, artistActive(j) { continue }
            extra += 1
        }
        return voiced >= 50 ? Double(extra) / Double(voiced) : 0
    }

    /// How the singer's loudness followed the artist's, Pearson r.
    private func dynamicsCorrelation(_ picked: [Unit]) -> Double? {
        let hop = Double(melody.hopMs)
        var yours: [Double] = []
        var theirs: [Double] = []
        for unit in picked {
            guard let result = results[unit.index], result.coverage >= 0.3 else { continue }
            let lo = max(0, Int((Double(unit.startMs) / hop).rounded(.up)))
            let hi = min(melody.frameCount, Int(Double(unit.endMs) / hop))
            guard lo < hi else { continue }
            var a: [Double] = []
            var b: [Double] = []
            for j in lo..<hi {
                let level = melody.level[j]
                guard level > 0, spoken || melody.pitch[j] > 0 else { continue }
                let range = frameRange(from: Double(j) * hop + lagMs, to: Double(j + 1) * hop + lagMs)
                let loud = frames[range].filter { $0.voiced || $0.db >= activeDb }
                guard !loud.isEmpty else { continue }
                a.append(loud.reduce(0) { $0 + $1.db } / Double(loud.count))
                b.append(Double(level))
            }
            yours += KaraokeExpression.movingAverage(a, radius: 3)
            theirs += KaraokeExpression.movingAverage(b, radius: 3)
        }
        guard yours.count >= 120 else { return nil }
        return KaraokeExpression.pearson(yours, theirs)
    }

    /// Holding line endings and breathing in the rests, like the artist.
    private func phrasing(_ picked: [(unit: Unit, result: KaraokeNoteResult)]) -> Double? {
        var credits: [Double] = []
        for item in picked {
            let unit = item.unit
            guard unit.index + 1 < units.count else { continue }
            let next = units[unit.index + 1]
            guard next.startMs - unit.endMs >= 350 else { continue }
            if unit.durationMs >= 250 {
                let held = voicedShare(from: Double(unit.endMs) - 0.35 * Double(unit.durationMs), to: Double(unit.endMs))
                credits.append(min(1, held / 0.6))
            }
            if item.result.coverage >= 0.4 {
                let quiet = 1 - voicedShare(from: Double(unit.endMs) + 100, to: Double(next.startMs) - 100)
                credits.append(min(1, quiet / 0.6))
            }
        }
        guard credits.count >= 4 else { return nil }
        return credits.reduce(0, +) / Double(credits.count)
    }

    private func voicedShare(from start: Double, to end: Double) -> Double {
        guard end - start >= 20 else { return 0 }
        let count = frames[frameRange(from: start + lagMs, to: end + lagMs)]
            .filter { $0.voiced || (spoken && $0.db >= activeDb) }.count
        return min(1, Double(count) / ((end - start) / 10))
    }

    private func tips(for result: KaraokeResult, picked: [(unit: Unit, result: KaraokeNoteResult)],
                      pitch: Double, rhythm: Double?, stability: Double?, name: String) -> [String] {
        var tips: [(size: Double, text: String)] = []
        if result.sungShare < 0.85 {
            let skipped = Int(((1 - result.sungShare) * 100).rounded())
            tips.append(((1 - result.sungShare) * 2.5, "Sing every line: you sat out \(skipped)% of the \(spoken ? "lines" : "notes")"))
        }
        if !spoken {
            if let tendency = result.tendencyCents, abs(tendency) >= 25, pitch < 0.92 {
                tips.append((abs(tendency) / 40, tendency < 0
                    ? "You sang a little flat: aim a touch higher"
                    : "You sang a little sharp: ease off the top of the notes"))
            }
            // High or low notes much worse than the rest: a key change helps.
            let sung = picked.filter { $0.result.sung && $0.unit.cents != nil }
            if sung.count >= 12 {
                let ordered = sung.sorted { ($0.unit.cents ?? 0) < ($1.unit.cents ?? 0) }
                let quarter = ordered.count / 4
                func mean(_ items: ArraySlice<(unit: Unit, result: KaraokeNoteResult)>) -> Double {
                    items.reduce(0) { $0 + ($1.result.pitch ?? 0) } / Double(max(1, items.count))
                }
                let low = mean(ordered.prefix(quarter))
                let high = mean(ordered.suffix(quarter))
                let middle = mean(ordered.dropFirst(quarter).dropLast(quarter))
                if middle - high > 0.2 {
                    tips.append(((middle - high) * 3, "The high notes were a stretch: try the key a step or two lower"))
                } else if middle - low > 0.2 {
                    tips.append(((middle - low) * 3, "The low notes got lost: try the key a step higher"))
                }
            }
            if let stability, stability < 0.7 {
                tips.append(((0.7 - stability) * 2, "Hold long notes steadier: keep the air flowing"))
            }
            if result.vibratoChances >= 2, Double(result.vibratoMatched) < Double(result.vibratoChances) * 0.4 {
                let subject = name.prefix(1).uppercased() + String(name.dropFirst())
                tips.append((0.6, "\(subject) adds vibrato on long notes: let yours shimmer too"))
            }
            if result.slideChances >= 3, Double(result.slidesMatched) < Double(result.slideChances) * 0.35 {
                tips.append((0.5, "Copy how \(name) slides into and off notes"))
            }
        }
        if let rhythm, rhythm < 0.7 {
            tips.append(((0.7 - rhythm) * 2, spoken ? "Lock every word to the beat" : "Come in right as each note starts"))
        }
        if let dynamics = result.dynamics, dynamics < 50 {
            tips.append(((50 - dynamics) / 60, "Follow \(name)'s loud and soft moments"))
        }
        if let phrasing = result.phrasing, phrasing < 60 {
            tips.append(((60 - phrasing) / 60, "Breathe where \(name) breathes and hold the line endings"))
        }
        if result.lagMs > 220 {
            tips.append((Double(result.lagMs - 200) / 300, "You ran behind the track: read a word ahead"))
        }
        return tips.sorted { $0.size > $1.size }.prefix(3).map { $0.text }
    }

    // MARK: Artist side

    private func prepareArtist() {
        let hop = Double(melody.hopMs)
        if spoken {
            let times = (0..<melody.frameCount).map { Double($0) * hop }
            artistOnsets = KaraokeExpression.onsets(times: times, db: melody.level.map(Double.init),
                                                    floor: Double(min(artistActiveLevel, 100)), minRise: 6,
                                                    span: 2, minGapMs: 100)
            artist = units.map { _ in ArtistTraits() }
            timed = units.map { artistOnsets(in: $0).count >= 2 }
            return
        }
        artist = units.map { unit in
            guard let cents = unit.cents else { return ArtistTraits() }
            let target = Double(cents)
            let s = Double(unit.startMs)
            let e = Double(unit.endMs)
            let around = artistSamples(from: s - 250, to: e + 500)
            var traits = ArtistTraits()
            traits.scoop = KaraokeExpression.scoop(around, target: target, noteStart: s)
            traits.fall = KaraokeExpression.fall(around, target: target, noteEnd: e)
            if e - s >= 420 {
                let attack = min(120, (e - s) * 0.2)
                let held = around.filter { $0.t >= s + attack && $0.t <= e - 40 }
                let contour = KaraokeExpression.unwrap(held.map(\.c), near: target)
                let samples = zip(held, contour).map { KaraokeExpression.Sample(t: $0.t, c: $1) }
                let run = KaraokeExpression.uniformRun(samples, hopMs: hop, maxGapMs: max(45, hop * 2.5))
                traits.vibrato = KaraokeExpression.vibrato(in: run, hopMs: hop)
            }
            return traits
        }
        timed = units.map { unit in
            guard unit.index > 0, let previous = units[unit.index - 1].cents, let cents = unit.cents else { return true }
            let tied = abs(PitchMath.foldedDistance(Double(previous), Double(cents))) < 100
                && unit.startMs - units[unit.index - 1].endMs < 120
            return !tied
        }
    }

    private func artistActive(_ j: Int) -> Bool {
        melody.pitch[j] > 0 || melody.level[j] >= artistActiveLevel
    }

    private func artistSamples(from start: Double, to end: Double) -> [KaraokeExpression.Sample] {
        let hop = Double(melody.hopMs)
        let lo = max(0, Int((start / hop).rounded(.up)))
        let hi = min(melody.frameCount - 1, Int((end / hop).rounded(.down)))
        guard lo <= hi else { return [] }
        var out: [KaraokeExpression.Sample] = []
        for j in lo...hi where melody.pitch[j] > 0 {
            out.append(.init(t: Double(j) * hop, c: Double(melody.pitch[j])))
        }
        return out
    }

    private func artistOnsets(in unit: Unit) -> [Double] {
        artistOnsets.filter { $0 >= Double(unit.startMs) && $0 < Double(unit.endMs) }
    }

    private func singerSamples(from start: Double, to end: Double, lag: Double) -> [KaraokeExpression.Sample] {
        frames[frameRange(from: start + lag, to: end + lag)].compactMap { frame in
            frame.voiced ? .init(t: frame.timeMs - lag, c: frame.cents) : nil
        }
    }

    /// A rapped song's lines: stretches of the artist's voice split at
    /// quarter-second rests, long ones cut to at most 3 s.
    static func lines(in melody: KaraokeMelody, activeLevel: Int) -> [Unit] {
        let hop = melody.hopMs
        var runs: [(start: Int, end: Int)] = []
        var runStart: Int?
        var lastActive = -1
        for j in 0..<melody.frameCount {
            guard melody.pitch[j] > 0 || melody.level[j] >= activeLevel else { continue }
            if let start = runStart, (j - lastActive) * hop >= 250 {
                runs.append((start * hop, (lastActive + 1) * hop))
                runStart = j
            } else if runStart == nil {
                runStart = j
            }
            lastActive = j
        }
        if let start = runStart { runs.append((start * hop, (lastActive + 1) * hop)) }
        var units: [Unit] = []
        for run in runs where run.end - run.start >= 300 {
            let pieces = max(1, Int((Double(run.end - run.start) / 3000).rounded(.up)))
            let length = (run.end - run.start) / pieces
            for p in 0..<pieces {
                let start = run.start + p * length
                let end = p == pieces - 1 ? run.end : start + length
                units.append(Unit(index: units.count, startMs: start, endMs: end, cents: nil))
            }
        }
        return units
    }

    // MARK: Helpers

    private func lowerBound(_ t: Double) -> Int {
        var low = 0
        var high = frames.count
        while low < high {
            let mid = (low + high) / 2
            if frames[mid].timeMs < t { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private func frameRange(from start: Double, to end: Double) -> Range<Int> {
        let lo = lowerBound(start)
        return lo..<max(lo, lowerBound(end))
    }

    /// Long notes count more, but a two-second note only about three times
    /// a short one.
    private static func weight(_ unit: Unit) -> Double {
        Double(min(max(unit.durationMs, 80), 2000)).squareRoot()
    }

    private static func weightedMean(_ items: [(Double, Double)]) -> Double? {
        let weights = items.reduce(0) { $0 + $1.1 }
        guard weights > 0 else { return nil }
        return items.reduce(0) { $0 + $1.0 * $1.1 } / weights
    }

    private static func typical(_ vibratos: [KaraokeExpression.Vibrato]) -> (rate: Double, extent: Double)? {
        guard vibratos.count >= 2,
              let rate = KaraokeExpression.median(vibratos.map(\.rate)),
              let extent = KaraokeExpression.median(vibratos.map(\.extent)) else { return nil }
        return (rate, extent)
    }
}
