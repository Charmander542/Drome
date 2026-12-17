import Accelerate
import Foundation

/// What a voice sounds like, averaged over everything it sang: tone colour
/// (mel cepstrum), brightness, the 2–4 kHz "ring", breathiness, vibrato
/// and register. The same code measures the singer's microphone and the
/// artist's separated vocal, so the two compare like for like.
struct VoiceProfile: Codable, Equatable, Sendable {
    /// Mean mel-cepstral coefficients 1…12 (tone colour, loudness removed).
    var mfcc: [Double]
    /// Mean spectral centroid, Hz.
    var brightness: Double
    /// Share of 80 Hz–7.6 kHz energy between 2 and 4 kHz.
    var ring: Double
    /// Mean YIN aperiodicity of voiced frames (0 clear … 1 airy).
    var breathiness: Double
    /// Median sung pitch, MIDI cents.
    var medianCents: Double
    /// Vibrato, when the voice used any.
    var vibratoRate: Double?
    var vibratoExtent: Double?
    /// Voiced frames measured.
    var frames: Int

    static let minimumFrames = 120

    struct Comparison: Equatable, Sendable {
        /// 0…100.
        var score: Double
        /// Short notes on the biggest differences, most telling first.
        var notes: [String]
    }

    /// How much `self` (the singer) sounds like `artist`.
    func compared(to artist: VoiceProfile, artistName: String) -> Comparison {
        let name = artistName.isEmpty ? "the artist" : artistName
        var parts: [(weight: Double, similarity: Double)] = []
        var notes: [(size: Double, text: String)] = []

        let count = min(mfcc.count, artist.mfcc.count)
        if count > 0 {
            var sum = 0.0
            for i in 0..<count {
                // Higher coefficients carry less; weigh them down a little.
                let w = 1.0 / (1.0 + Double(i) * 0.15)
                sum += w * pow(mfcc[i] - artist.mfcc[i], 2)
            }
            let distance = sum.squareRoot()
            parts.append((0.4, exp(-distance / 9)))
        }
        if brightness > 0, artist.brightness > 0 {
            let octaves = log2(brightness / artist.brightness)
            parts.append((0.15, exp(-abs(octaves) / 0.45)))
            if abs(octaves) > 0.25 {
                notes.append((abs(octaves) / 0.25, octaves > 0 ? "Brighter than \(name)" : "Darker than \(name)"))
            }
        }
        let ringGap = ring - artist.ring
        parts.append((0.1, exp(-abs(ringGap) / 0.12)))
        if abs(ringGap) > 0.08 {
            notes.append((abs(ringGap) / 0.08, ringGap > 0 ? "More ring than \(name)" : "Less ring than \(name)"))
        }
        let airGap = breathiness - artist.breathiness
        parts.append((0.15, exp(-abs(airGap) / 0.12)))
        if abs(airGap) > 0.07 {
            notes.append((abs(airGap) / 0.07, airGap > 0 ? "Breathier than \(name)" : "Clearer than \(name)"))
        }
        switch (vibratoExtent, artist.vibratoExtent) {
        case let (mine?, theirs?):
            let rateGap = abs((vibratoRate ?? 0) - (artist.vibratoRate ?? 0))
            let extentGap = abs(mine - theirs)
            parts.append((0.1, exp(-rateGap / 1.5) * exp(-extentGap / 45)))
            if extentGap > 30 {
                notes.append((extentGap / 30, mine > theirs ? "Wider vibrato than \(name)" : "Narrower vibrato than \(name)"))
            }
        case (nil, _?):
            parts.append((0.1, 0.3))
            notes.append((1.2, "\(name) uses vibrato you didn't"))
        case (_?, nil):
            parts.append((0.1, 0.6))
        case (nil, nil):
            parts.append((0.1, 1))
        }
        if medianCents > 0, artist.medianCents > 0 {
            let semitones = (medianCents - artist.medianCents) / 100
            // Within a few semitones is the same register; an octave apart is a different voice.
            let excess = max(0, abs(semitones) - 3)
            parts.append((0.1, exp(-excess / 6)))
            if abs(semitones) >= 7 {
                notes.append((abs(semitones) / 7, semitones < 0 ? "Lower voice than \(name)" : "Higher voice than \(name)"))
            }
        }
        let weight = parts.reduce(0) { $0 + $1.weight }
        let similarity = weight > 0 ? parts.reduce(0) { $0 + $1.weight * $1.similarity } / weight : 0
        let ordered = notes.sorted { $0.size > $1.size }.map(\.text)
        return Comparison(score: (similarity * 1000).rounded() / 10, notes: Array(ordered.prefix(3)))
    }
}

/// Builds a `VoiceProfile` from voiced 16 kHz windows (from `PitchTracker`).
/// Measures every other voiced window to keep the live analysis light.
final class VoiceProfileBuilder {
    static let fftSize = 1024
    private static let melBands = 26
    private static let coefficients = 12

    private let log2n = vDSP_Length(10)
    private let setup: FFTSetup
    private var window: [Float]
    private var real: [Float]
    private var imag: [Float]
    private var power: [Float]
    private let filters: [[(bin: Int, weight: Float)]]
    private let dct: [[Double]]

    private var mfccSum: [Double]
    private var brightnessSum = 0.0
    private var ringSum = 0.0
    private var airSum = 0.0
    private var measured = 0
    private var seen = 0
    private var cents: [Double] = []

    init() {
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        window = Array(repeating: 0, count: PitchTracker.window)
        vDSP_hann_window(&window, vDSP_Length(PitchTracker.window), Int32(vDSP_HANN_NORM))
        real = Array(repeating: 0, count: Self.fftSize / 2)
        imag = Array(repeating: 0, count: Self.fftSize / 2)
        power = Array(repeating: 0, count: Self.fftSize / 2)
        filters = Self.melFilters()
        dct = (1...Self.coefficients).map { k in
            (0..<Self.melBands).map { n in
                cos(Double.pi * Double(k) * (Double(n) + 0.5) / Double(Self.melBands))
                    * (2.0 / Double(Self.melBands)).squareRoot()
            }
        }
        mfccSum = Array(repeating: 0, count: Self.coefficients)
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
    }

    /// A voiced window and its frame.
    func add(_ samples: UnsafeBufferPointer<Float>, frame: PitchFrame) {
        guard frame.voiced else { return }
        cents.append(frame.cents)
        airSum += 1 - frame.clarity
        seen += 1
        guard seen % 2 == 1, samples.count >= PitchTracker.window else { return }

        // Hann-windowed, zero-padded real FFT.
        var buffer = [Float](repeating: 0, count: Self.fftSize)
        vDSP_vmul(samples.baseAddress!, 1, window, 1, &buffer, 1, vDSP_Length(PitchTracker.window))
        buffer.withUnsafeBufferPointer { input in
            real.withUnsafeMutableBufferPointer { re in
                imag.withUnsafeMutableBufferPointer { im in
                    var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                    input.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: Self.fftSize / 2) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(Self.fftSize / 2))
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(Self.fftSize / 2))
                }
            }
        }
        power[0] = 0 // DC / Nyquist pack

        let binHz = PitchTracker.analysisRate / Double(Self.fftSize)
        var total = 0.0
        var weighted = 0.0
        var ringEnergy = 0.0
        for bin in 1..<(Self.fftSize / 2) {
            let hz = Double(bin) * binHz
            guard hz >= 80, hz <= 7_600 else { continue }
            let p = Double(power[bin])
            total += p
            weighted += p * hz
            if hz >= 2_000, hz <= 4_000 { ringEnergy += p }
        }
        guard total > 1e-12 else { return }
        brightnessSum += weighted / total
        ringSum += ringEnergy / total

        var logMel = [Double](repeating: 0, count: Self.melBands)
        for (band, taps) in filters.enumerated() {
            var energy = 0.0
            for tap in taps { energy += Double(power[tap.bin] * tap.weight) }
            logMel[band] = log(max(energy, 1e-10))
        }
        for k in 0..<Self.coefficients {
            var c = 0.0
            for n in 0..<Self.melBands { c += dct[k][n] * logMel[n] }
            mfccSum[k] += c
        }
        measured += 1
    }

    /// Adds a pitch contour's vibrato (from `KaraokeExpression`).
    private var vibrato: (rate: Double, extent: Double)?

    func setVibrato(rate: Double?, extent: Double?) {
        if let rate, let extent { vibrato = (rate, extent) } else { vibrato = nil }
    }

    var frameCount: Int { seen }

    func profile() -> VoiceProfile? {
        guard seen >= VoiceProfile.minimumFrames, measured > 0 else { return nil }
        let sorted = cents.sorted()
        let n = Double(measured)
        return VoiceProfile(
            mfcc: mfccSum.map { ($0 / n * 100).rounded() / 100 },
            brightness: (brightnessSum / n).rounded(),
            ring: ((ringSum / n) * 1000).rounded() / 1000,
            breathiness: ((airSum / Double(seen)) * 1000).rounded() / 1000,
            medianCents: sorted[sorted.count / 2].rounded(),
            vibratoRate: vibrato.map { ($0.rate * 10).rounded() / 10 },
            vibratoExtent: vibrato.map { $0.extent.rounded() },
            frames: seen)
    }

    private static func melFilters() -> [[(bin: Int, weight: Float)]] {
        func mel(_ hz: Double) -> Double { 2595 * log10(1 + hz / 700) }
        func hz(_ mel: Double) -> Double { 700 * (pow(10, mel / 2595) - 1) }
        let low = mel(80)
        let high = mel(7_600)
        let points = (0...(melBands + 1)).map { hz(low + (high - low) * Double($0) / Double(melBands + 1)) }
        let binHz = PitchTracker.analysisRate / Double(fftSize)
        return (1...melBands).map { band in
            let left = points[band - 1]
            let centre = points[band]
            let right = points[band + 1]
            var taps: [(bin: Int, weight: Float)] = []
            for bin in 1..<(fftSize / 2) {
                let f = Double(bin) * binHz
                var weight = 0.0
                if f > left && f <= centre {
                    weight = (f - left) / (centre - left)
                } else if f > centre && f < right {
                    weight = (right - f) / (right - centre)
                }
                if weight > 0 { taps.append((bin, Float(weight))) }
            }
            return taps
        }
    }
}
