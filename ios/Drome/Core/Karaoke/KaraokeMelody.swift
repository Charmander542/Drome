import Foundation

/// The artist's sung melody for one song, traced by the companion from the
/// vocals it separated (`/singalong/{id}/melody.json`): the voice's pitch and
/// loudness every `hopMs`, plus the notes cut from that trace. Times are on
/// the karaoke audio's timeline, which is the original track's.
struct KaraokeMelody: Equatable, Sendable {
    struct Note: Equatable, Sendable, Identifiable {
        /// Position in `notes`.
        var index: Int
        var startMs: Int
        var endMs: Int
        /// MIDI cents (A4 = 6900): the note's median pitch.
        var cents: Int

        var id: Int { index }
        var durationMs: Int { endMs - startMs }
    }

    struct Key: Equatable, Sendable {
        /// 0 = C … 11 = B.
        var tonic: Int
        var minor: Bool
        var confidence: Double

        static let names = ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]

        var label: String { Self.names[((tonic % 12) + 12) % 12] + (minor ? " minor" : " major") }
    }

    enum DecodeError: Error, Equatable {
        case unsupportedVersion(Int)
        case malformed(String)
    }

    var hopMs: Int
    var durationMs: Int
    /// Which pitch tracker the companion used.
    var tracker: String
    /// MIDI cents per hop; 0 where nobody is singing.
    var pitch: [Int]
    /// Vocal loudness per hop, dBFS + 100 (0 = silent).
    var level: [Int]
    var notes: [Note]
    var key: Key?

    init(hopMs: Int, durationMs: Int, tracker: String = "", pitch: [Int], level: [Int],
         notes: [Note], key: Key? = nil) {
        self.hopMs = hopMs
        self.durationMs = durationMs
        self.tracker = tracker
        self.pitch = pitch
        self.level = level
        self.notes = notes
        self.key = key
    }

    // MARK: Decoding

    private struct Wire: Decodable {
        struct WireKey: Decodable {
            var tonic: Int
            var mode: String
            var confidence: Double?
        }

        var version: Int
        var hopMs: Int
        var durationMs: Int
        var tracker: String?
        var pitch: [Int]
        var level: [Int]?
        var notes: [[Int]]
        var key: WireKey?
    }

    /// Reads the companion's JSON, tidying what a slightly off file could
    /// carry (arrays a frame short, overlapping or out-of-range notes)
    /// rather than refusing the song.
    static func decode(_ data: Data) throws -> KaraokeMelody {
        let wire: Wire
        do {
            wire = try JSONDecoder().decode(Wire.self, from: data)
        } catch {
            throw DecodeError.malformed(String(describing: error))
        }
        guard wire.version == 1 else { throw DecodeError.unsupportedVersion(wire.version) }
        guard (5...200).contains(wire.hopMs) else { throw DecodeError.malformed("hopMs \(wire.hopMs)") }
        guard wire.durationMs > 0, wire.durationMs <= 3 * 60 * 60 * 1000 else {
            throw DecodeError.malformed("durationMs \(wire.durationMs)")
        }
        let frames = (wire.durationMs + wire.hopMs - 1) / wire.hopMs
        func fit(_ values: [Int], range: ClosedRange<Int>) -> [Int] {
            var out = values.prefix(frames).map { range.contains($0) ? $0 : 0 }
            if out.count < frames { out += Array(repeating: 0, count: frames - out.count) }
            return out
        }
        // C1 … C8: anything outside is a tracker glitch, not a sung note.
        let sungRange = 2400...10800
        let pitch = fit(wire.pitch, range: sungRange)
        let level = fit(wire.level ?? [], range: 0...100)

        var notes: [Note] = []
        for raw in wire.notes {
            guard raw.count >= 3 else { continue }
            var start = max(0, raw[0])
            let end = min(wire.durationMs, raw[1])
            guard sungRange.contains(raw[2]) else { continue }
            if let last = notes.last, start < last.endMs { start = last.endMs }
            guard end - start >= 40 else { continue }
            notes.append(Note(index: notes.count, startMs: start, endMs: end, cents: raw[2]))
        }
        let key = wire.key.flatMap { key -> Key? in
            guard (0...11).contains(key.tonic) else { return nil }
            return Key(tonic: key.tonic, minor: key.mode.lowercased() == "minor",
                       confidence: min(max(key.confidence ?? 0, 0), 1))
        }
        return KaraokeMelody(hopMs: wire.hopMs, durationMs: wire.durationMs,
                             tracker: wire.tracker ?? "", pitch: pitch, level: level,
                             notes: notes, key: key)
    }

    // MARK: Lookup

    var frameCount: Int { pitch.count }

    func frame(atMs ms: Double) -> Int? {
        let index = Int((ms / Double(hopMs)).rounded(.down))
        return pitch.indices.contains(index) ? index : nil
    }

    /// MIDI cents the artist sings at `ms`, or 0.
    func pitch(atMs ms: Double) -> Int {
        frame(atMs: ms).map { pitch[$0] } ?? 0
    }

    /// The note playing at `ms`.
    func noteIndex(atMs ms: Double) -> Int? {
        let target = Int(ms.rounded(.down))
        var low = 0
        var high = notes.count - 1
        while low <= high {
            let mid = (low + high) / 2
            let note = notes[mid]
            if target < note.startMs {
                high = mid - 1
            } else if target >= note.endMs {
                low = mid + 1
            } else {
                return mid
            }
        }
        return nil
    }

    /// Index of the first note that ends after `ms`.
    func firstNote(endingAfter ms: Double) -> Int {
        var low = 0
        var high = notes.count
        while low < high {
            let mid = (low + high) / 2
            if Double(notes[mid].endMs) <= ms { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// Notes overlapping `start…end` (ms).
    func notes(from start: Double, to end: Double) -> ArraySlice<Note> {
        let first = firstNote(endingAfter: start)
        var last = first
        while last < notes.count, Double(notes[last].startMs) < end { last += 1 }
        return notes[first..<last]
    }

    /// Total time the artist holds notes.
    var sungMs: Int { notes.reduce(0) { $0 + $1.durationMs } }

    /// When the first note starts (the intro before it lets the game hear the room).
    var firstNoteMs: Int? { notes.first?.startMs }

    /// Lowest and highest note, MIDI cents.
    var noteRange: ClosedRange<Int>? {
        guard let low = notes.map(\.cents).min(), let high = notes.map(\.cents).max() else { return nil }
        return low...high
    }

    /// Mostly rapped or spoken: the voice is there (loud frames) far more
    /// often than it holds a pitch. Such songs score on timing, not notes.
    var isMostlySpoken: Bool {
        let voiced = pitch.filter { $0 > 0 }.count
        let loud = level.filter { $0 >= 45 }.count
        guard loud > 0 else { return false }
        return Double(voiced) < Double(loud) * 0.35 || notes.count < 8
    }

    /// The melody sung `semitones` higher (negative: lower), for a key change.
    func transposed(by semitones: Int) -> KaraokeMelody {
        guard semitones != 0 else { return self }
        let shift = semitones * 100
        var copy = self
        copy.pitch = pitch.map { $0 > 0 ? $0 + shift : 0 }
        copy.notes = notes.map { note in
            var note = note
            note.cents += shift
            return note
        }
        if let key {
            copy.key = Key(tonic: ((key.tonic + semitones) % 12 + 12) % 12, minor: key.minor,
                           confidence: key.confidence)
        }
        return copy
    }
}

// MARK: - Pitch math

enum PitchMath {
    /// MIDI cents (A4 = 6900) for a frequency.
    static func cents(hz: Double) -> Double {
        guard hz > 0 else { return 0 }
        return 6900 + 1200 * log2(hz / 440)
    }

    static func hz(cents: Double) -> Double {
        440 * pow(2, (cents - 6900) / 1200)
    }

    /// Signed distance from `b` to `a` with octaves ignored, in -600..<600:
    /// singing a song an octave down is still singing it in tune.
    static func foldedDistance(_ a: Double, _ b: Double) -> Double {
        let d = (a - b).truncatingRemainder(dividingBy: 1200)
        if d >= 600 { return d - 1200 }
        if d < -600 { return d + 1200 }
        return d
    }

    /// `a` moved by whole octaves to sit closest to `b` (for drawing a
    /// singer's line next to the artist's notes).
    static func nearestOctave(_ a: Double, to b: Double) -> Double {
        b + foldedDistance(a, b)
    }

    /// The whole-octave offset from `b` to `a` (-1 = an octave below).
    static func octaveOffset(_ a: Double, from b: Double) -> Int {
        Int(((a - b) / 1200).rounded())
    }

    /// Note name for MIDI cents, e.g. "A4".
    static func noteName(cents: Double) -> String {
        let midi = Int((cents / 100).rounded())
        let names = ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]
        return names[((midi % 12) + 12) % 12] + String(midi / 12 - 1)
    }
}
