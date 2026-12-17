import Accelerate
import Foundation

/// One 10 ms step of a voice: its pitch, how clearly pitched it was, and
/// how loud.
struct PitchFrame: Equatable, Sendable {
    /// Centre of the analysis window, ms on the song's timeline.
    var timeMs: Double
    /// MIDI cents (A4 = 6900); 0 when there's no sung pitch.
    var cents: Double
    /// 0…1, from YIN's aperiodicity at the chosen period (1 = a pure tone).
    var clarity: Double
    /// RMS level, dBFS.
    var db: Double

    var voiced: Bool { cents > 0 }
}

/// Live singing pitch with YIN (de Cheveigné & Kawahara, 2002) at 16 kHz,
/// one frame every 10 ms. Feed it microphone samples at whatever rate the
/// route runs; it low-passes and resamples them first.
///
/// Not thread-safe: the audio analysis queue owns one tracker.
final class PitchTracker {
    static let analysisRate = 16_000.0
    static let hop = 160
    /// Integration window: 40 ms holds two periods of a low male note.
    static let window = 640

    let minHz: Double
    let maxHz: Double
    /// YIN's absolute threshold on the normalised difference.
    var threshold: Double = 0.15
    /// Quieter frames count as silence (dBFS). The game raises it above the
    /// room and any music bleed it hears before the first note.
    var gateDb: Double = -52
    /// Frames less clearly pitched than this count as unpitched.
    var minClarity: Double = 0.62

    /// Each voiced window (16 kHz samples) and its frame, for timbre analysis.
    var onVoicedWindow: ((UnsafeBufferPointer<Float>, PitchFrame) -> Void)?

    private let minLag: Int
    private let maxLag: Int
    /// 16 kHz samples not yet fully analysed; `base` is the absolute index of
    /// `samples[0]` since the last reset.
    private var samples: [Float] = []
    private var base = 0
    private var nextStart = 0
    /// (absolute 16 kHz index, song ms at that sample), newest last.
    private var anchors: [(index: Int, ms: Double)] = []
    private var resampler: Resampler?
    private var inputRate: Double = 0
    private var difference: [Float]
    private var squares: [Float]

    init(minHz: Double = 65, maxHz: Double = 1300) {
        self.minHz = minHz
        self.maxHz = maxHz
        minLag = max(2, Int(Self.analysisRate / maxHz))
        maxLag = Int(Self.analysisRate / minHz) + 1
        difference = Array(repeating: 0, count: maxLag + 2)
        squares = Array(repeating: 0, count: Self.window + maxLag + 2)
    }

    func reset() {
        samples.removeAll(keepingCapacity: true)
        base = 0
        nextStart = 0
        anchors.removeAll()
        resampler = nil
        inputRate = 0
    }

    /// Appends audio whose first sample was heard at `songMs`, returning the
    /// frames it completes. A seek or pause just passes the new position.
    func process(_ input: UnsafeBufferPointer<Float>, inputRate rate: Double, songMs: Double) -> [PitchFrame] {
        guard rate > 0, !input.isEmpty else { return [] }
        if rate != inputRate || resampler == nil {
            inputRate = rate
            resampler = Resampler(from: rate, to: Self.analysisRate)
        }
        let end = base + samples.count
        // The anti-alias filter delays what comes out by half its length.
        anchors.append((end, songMs - (resampler?.delayMs ?? 0)))
        if anchors.count > 64 { anchors.removeFirst(anchors.count - 64) }
        resampler?.process(input, into: &samples)
        return analyzeReady()
    }

    /// Already 16 kHz audio (tests and offline analysis).
    func process16k(_ input: [Float], songMs: Double) -> [PitchFrame] {
        anchors.append((base + samples.count, songMs))
        if anchors.count > 64 { anchors.removeFirst(anchors.count - 64) }
        samples.append(contentsOf: input)
        return analyzeReady()
    }

    /// Every frame of a whole 16 kHz recording starting at 0 ms.
    static func analyze(_ audio: [Float], minHz: Double = 65, maxHz: Double = 1300,
                        gateDb: Double = -52, onVoicedWindow: ((UnsafeBufferPointer<Float>, PitchFrame) -> Void)? = nil) -> [PitchFrame] {
        let tracker = PitchTracker(minHz: minHz, maxHz: maxHz)
        tracker.gateDb = gateDb
        tracker.onVoicedWindow = onVoicedWindow
        return tracker.process16k(audio, songMs: 0)
    }

    // MARK: Analysis

    private func analyzeReady() -> [PitchFrame] {
        let need = Self.window + maxLag
        var frames: [PitchFrame] = []
        while nextStart + need <= base + samples.count {
            let offset = nextStart - base
            let frame = samples.withUnsafeBufferPointer { buffer -> PitchFrame in
                let slice = UnsafeBufferPointer(rebasing: buffer[offset..<(offset + need)])
                return analyzeWindow(slice, centre: nextStart + Self.window / 2)
            }
            frames.append(frame)
            nextStart += Self.hop
        }
        // Drop what no future window needs.
        let keepFrom = nextStart - base
        if keepFrom > 4096 {
            samples.removeFirst(keepFrom)
            base += keepFrom
        }
        return frames
    }

    private func songMs(atIndex index: Int) -> Double {
        guard let anchor = anchors.last(where: { $0.index <= index }) ?? anchors.first else {
            return Double(index) / Self.analysisRate * 1000
        }
        return anchor.ms + Double(index - anchor.index) / Self.analysisRate * 1000
    }

    private func analyzeWindow(_ x: UnsafeBufferPointer<Float>, centre: Int) -> PitchFrame {
        let w = Self.window
        let time = songMs(atIndex: centre)
        guard let px = x.baseAddress else {
            return PitchFrame(timeMs: time, cents: 0, clarity: 0, db: -120)
        }
        // Prefix sums of squares give each lag's energy term in O(1).
        let total = w + maxLag
        squares[0] = 0
        var running: Float = 0
        for i in 0..<total {
            running += px[i] * px[i]
            squares[i + 1] = running
        }
        let r0 = squares[w]
        let rms = sqrt(Double(r0) / Double(w))
        let db = rms > 0 ? 20 * log10(rms) : -120
        guard db > -90 else { return PitchFrame(timeMs: time, cents: 0, clarity: 0, db: db) }

        // d(τ) = r0 + rτ − 2·Σ x_j x_{j+τ}, then YIN's cumulative mean normalisation.
        difference[0] = 1
        var cumulative: Float = 0
        for tau in 1...maxLag {
            var cross: Float = 0
            vDSP_dotpr(px, 1, px + tau, 1, &cross, vDSP_Length(w))
            let rTau = squares[tau + w] - squares[tau]
            let d = max(0, r0 + rTau - 2 * cross)
            cumulative += d
            difference[tau] = cumulative > 0 ? d * Float(tau) / cumulative : 1
        }

        // First dip under the threshold (then its floor): the shortest period
        // that explains the signal, which avoids picking a sub-octave.
        var best = -1
        var tau = minLag
        while tau <= maxLag {
            if Double(difference[tau]) < threshold {
                while tau + 1 <= maxLag, difference[tau + 1] < difference[tau] { tau += 1 }
                best = tau
                break
            }
            tau += 1
        }
        if best < 0 {
            var lowest = Float.greatestFiniteMagnitude
            for t in minLag...maxLag where difference[t] < lowest {
                lowest = difference[t]
                best = t
            }
        }
        guard best > 0 else { return PitchFrame(timeMs: time, cents: 0, clarity: 0, db: db) }

        // Parabolic interpolation for a sub-sample period.
        var period = Double(best)
        if best > 1, best < maxLag {
            let a = Double(difference[best - 1])
            let b = Double(difference[best])
            let c = Double(difference[best + 1])
            let denominator = a - 2 * b + c
            if denominator > 1e-9 {
                period += max(-1, min(1, 0.5 * (a - c) / denominator))
            }
        }
        let clarity = max(0, min(1, 1 - Double(difference[best])))
        let hz = Self.analysisRate / period
        let voiced = clarity >= minClarity && db >= gateDb && hz >= minHz && hz <= maxHz
        let frame = PitchFrame(timeMs: time, cents: voiced ? PitchMath.cents(hz: hz) : 0,
                               clarity: clarity, db: db)
        if voiced, let onVoicedWindow {
            onVoicedWindow(UnsafeBufferPointer(rebasing: x[0..<w]), frame)
        }
        return frame
    }
}

/// Low-pass then linear-interpolation resampling to 16 kHz. Sibilants and
/// cymbals above 8 kHz would otherwise fold back into the voice range.
final class Resampler {
    let from: Double
    let to: Double
    /// How late the filter's output runs, ms.
    let delayMs: Double
    private let taps: [Float]
    private var history: [Float]
    private var filtered: [Float] = []
    /// Position of the next output sample in `filtered`.
    private var position: Double = 0
    private var scratch: [Float] = []

    init(from: Double, to: Double) {
        self.from = from
        self.to = to
        if from <= to * 1.01 {
            taps = [1]
        } else {
            // Windowed sinc, cutoff 7 kHz; about 129 taps at 48 kHz puts the
            // Blackman transition at 6–8 kHz, so little above 8 kHz survives.
            let count = max(33, Int((from / 48_000 * 128).rounded()) | 1)
            let cutoff = min(0.45 * to, 7_000) / from
            let mid = Double(count - 1) / 2
            var coefficients = (0..<count).map { i -> Double in
                let n = Double(i) - mid
                let sinc = n == 0 ? 2 * cutoff : sin(2 * .pi * cutoff * n) / (.pi * n)
                let blackman = 0.42 - 0.5 * cos(2 * .pi * Double(i) / Double(count - 1))
                    + 0.08 * cos(4 * .pi * Double(i) / Double(count - 1))
                return sinc * blackman
            }
            let sum = coefficients.reduce(0, +)
            coefficients = coefficients.map { $0 / sum }
            taps = coefficients.map(Float.init)
        }
        history = Array(repeating: 0, count: max(0, taps.count - 1))
        delayMs = Double(taps.count - 1) / 2 / from * 1000
    }

    func process(_ input: UnsafeBufferPointer<Float>, into output: inout [Float]) {
        // FIR over history + input.
        scratch.removeAll(keepingCapacity: true)
        scratch.append(contentsOf: history)
        scratch.append(contentsOf: input)
        let produced = scratch.count - taps.count + 1
        if produced > 0 {
            let start = filtered.count
            filtered.append(contentsOf: repeatElement(0, count: produced))
            scratch.withUnsafeBufferPointer { src in
                taps.withUnsafeBufferPointer { filter in
                    filtered.withUnsafeMutableBufferPointer { dst in
                        vDSP_conv(src.baseAddress!, 1, filter.baseAddress!, 1,
                                  dst.baseAddress! + start, 1,
                                  vDSP_Length(produced), vDSP_Length(taps.count))
                    }
                }
            }
        }
        if taps.count > 1 {
            history = Array(scratch.suffix(taps.count - 1))
        }
        // Linear interpolation at the new rate.
        let step = from / to
        if step == 1 {
            output.append(contentsOf: filtered)
            filtered.removeAll(keepingCapacity: true)
            return
        }
        while position + 1 < Double(filtered.count) {
            let i = Int(position)
            let frac = Float(position - Double(i))
            output.append(filtered[i] + (filtered[i + 1] - filtered[i]) * frac)
            position += step
        }
        let drop = min(Int(position), filtered.count)
        if drop > 0 {
            filtered.removeFirst(drop)
            position -= Double(drop)
        }
    }
}
