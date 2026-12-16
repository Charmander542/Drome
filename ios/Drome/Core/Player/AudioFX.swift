import Foundation
import AVFoundation
import MediaToolbox
import Synchronization

/// Persisted 10-band EQ + ReplayGain + crossfade preferences (Aura-class audio).
/// Flat faders = EQ off; any non-flat curve = EQ on (no separate toggle).
@MainActor
enum AudioFXPreferences {
    private static let replayGainKey = "drome.replayGainEnabled"
    private static let replayGainFallbackKey = "drome.replayGainFallback"
    private static let crossfadeKey = "drome.crossfadeSeconds"
    private static let prefetchKey = "drome.prefetchCount"
    private static let eqEnabledKey = "drome.eqEnabled"
    private static let eqBandsKey = "drome.eqBands"
    private static let eqPresetKey = "drome.eqPreset"
    private static let eqSavedKey = "drome.eqSavedSlots"
    private static let autoDownloadStarredKey = "drome.autoDownloadStarred"

    static let audioFXDidChange = Notification.Name("drome.audioFXDidChange")
    static let savedSlotCount = 3

    /// Standard 10-band graphic EQ centers (Hz).
    static let bandFrequencies: [Float] = [
        32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000
    ]

    private static let legacyFiveBandFrequencies: [Float] = [60, 230, 910, 3600, 14000]

    struct SavedEQSlot: Codable, Equatable, Identifiable {
        var id: Int
        var name: String
        var bands: [Float]
    }

    static var replayGainEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: replayGainKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: replayGainKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: replayGainKey)
            notify()
        }
    }

    /// dB applied when a track has no ReplayGain tags.
    static var replayGainFallbackDB: Float {
        get {
            let v = UserDefaults.standard.float(forKey: replayGainFallbackKey)
            return v == 0 && UserDefaults.standard.object(forKey: replayGainFallbackKey) == nil
                ? -6 : v
        }
        set {
            UserDefaults.standard.set(newValue, forKey: replayGainFallbackKey)
            notify()
        }
    }

    /// 0 = gapless only; 3…12 = crossfade seconds. Same-album stays gapless.
    static var crossfadeSeconds: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: crossfadeKey)
            return max(0, min(12, v))
        }
        set {
            UserDefaults.standard.set(max(0, min(12, newValue)), forKey: crossfadeKey)
            notify()
        }
    }

    private static let mixTransitionKey = "drome.mixTransitionMode"

    enum MixTransitionMode: String, CaseIterable, Identifiable {
        case off
        case soft
        case beatAligned

        var id: String { rawValue }

        var title: String {
            switch self {
            case .off: return "Off"
            case .soft: return "Soft"
            case .beatAligned: return "Beat-aligned"
            }
        }

        var detail: String {
            switch self {
            case .off: return "Gapless only (same album always gapless)"
            case .soft: return "True dual-player overlap with a soft equal-power bloom"
            case .beatAligned: return "Dual-player overlap; length snapped to an energy-estimated beat grid"
            }
        }
    }

    /// Soft / beat-aligned mix transitions. `off` forces crossfadeSeconds to 0 at read sites.
    static var mixTransitionMode: MixTransitionMode {
        get {
            let raw = UserDefaults.standard.string(forKey: mixTransitionKey) ?? ""
            if let mode = MixTransitionMode(rawValue: raw) { return mode }
            // Migrate: previous installs used crossfadeSeconds alone.
            return crossfadeSeconds > 0 ? .soft : .off
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: mixTransitionKey)
            if newValue == .off {
                UserDefaults.standard.set(0, forKey: crossfadeKey)
            } else if crossfadeSeconds == 0 {
                UserDefaults.standard.set(6, forKey: crossfadeKey)
            }
            notify()
        }
    }

    /// Effective crossfade length after mix-mode + optional beat snapping.
    static func resolvedCrossfadeSeconds(for song: Song?) -> Int {
        let mode = mixTransitionMode
        guard mode != .off else { return 0 }
        var seconds = crossfadeSeconds
        if seconds <= 0 { seconds = 6 }
        if mode == .beatAligned {
            seconds = MixTransition.beatAlignedSeconds(base: seconds, song: song)
        }
        return max(3, min(12, seconds))
    }

    /// Fade window for the outgoing track — may differ slightly from
    /// `resolvedCrossfadeSeconds` so beat-aligned mode starts on a beat.
    static func resolvedFadeOutSeconds(for song: Song?, trackDuration: TimeInterval) -> Double {
        let mode = mixTransitionMode
        guard mode != .off else { return 0 }
        let base = Double(resolvedCrossfadeSeconds(for: song))
        guard mode == .beatAligned else { return base }
        return MixTransition.beatAlignedFadeOutSeconds(
            base: base,
            song: song,
            trackDuration: trackDuration)
    }
}

/// Volume curves + beat grid helpers for soft / beat-aligned mix transitions.
enum MixTransition {
    /// The song's tempo: its BPM tag (drome-audio-tag writes one) when it's
    /// plausible, else a guess from its energy. Navidrome reports 0 for a
    /// file without the tag.
    static func estimatedBPM(for song: Song?) -> Double {
        if let bpm = song?.bpm, (40...240).contains(bpm) { return Double(bpm) }
        let energy = song.map { Energy.score($0) } ?? 0.5
        // Calm ~72 BPM … high-energy ~138 BPM.
        return 72 + energy * 66
    }

    static func beatPeriod(for song: Song?) -> TimeInterval {
        60.0 / estimatedBPM(for: song)
    }

    /// Snap preferred length to 4 / 8 / 16 beats for a musical window.
    static func beatAlignedSeconds(base: Int, song: Song?) -> Int {
        let beat = beatPeriod(for: song)
        let approx = Double(max(3, base)) / beat
        let targetBeats: Double
        if approx < 6 {
            targetBeats = 4
        } else if approx < 12 {
            targetBeats = 8
        } else {
            targetBeats = 16
        }
        let snapped = (targetBeats * beat).rounded()
        return max(3, min(12, Int(snapped)))
    }

    /// Align fade-out start to a beat from track start so the cut lands cleaner.
    static func beatAlignedFadeOutSeconds(
        base: Double,
        song: Song?,
        trackDuration: TimeInterval
    ) -> Double {
        guard trackDuration > base + 2 else { return base }
        let beat = beatPeriod(for: song)
        let idealStart = trackDuration - base
        let alignedStart = (idealStart / beat).rounded() * beat
        let clampedStart = min(max(0, alignedStart), trackDuration - 2.5)
        return max(2.5, min(12, trackDuration - clampedStart))
    }

    /// Equal-power out: loudness falls smoothly (cos quarter-turn).
    /// `progress` 0 = full level at fade start, 1 = end of fade.
    static func equalPowerOut(progress: Float) -> Float {
        let t = min(1, max(0, progress))
        return cos(t * .pi / 2)
    }

    /// Equal-power in: blooms into the new track (sin quarter-turn).
    static func equalPowerIn(progress: Float) -> Float {
        let t = min(1, max(0, progress))
        return sin(t * .pi / 2)
    }

    /// Soft mode uses a slightly gentler ease than pure equal-power.
    static func softOut(progress: Float) -> Float {
        let t = min(1, max(0, progress))
        // Smoothstep-ish ease-in so the first third stays fuller.
        let s = t * t * (3 - 2 * t)
        return cos(s * .pi / 2)
    }

    static func softIn(progress: Float) -> Float {
        let t = min(1, max(0, progress))
        let s = t * t * (3 - 2 * t)
        return sin(s * .pi / 2)
    }
}

// Re-open AudioFXPreferences for remaining members (playback prefs continue below).
extension AudioFXPreferences {

    /// How many upcoming tracks to pre-cache (Arpeggi-style).
    static var prefetchCount: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: prefetchKey)
            return v > 0 ? min(8, v) : 3
        }
        set {
            UserDefaults.standard.set(max(1, min(8, newValue)), forKey: prefetchKey)
            notify()
        }
    }

    /// On when any fader is off Flat. Setting false resets to Flat.
    static var equalizerEnabled: Bool {
        get { !bandsAreFlat(equalizerBands) }
        set {
            if !newValue {
                equalizerPreset = "Flat"
                equalizerBands = Array(repeating: 0, count: bandFrequencies.count)
            }
            UserDefaults.standard.set(newValue && !bandsAreFlat(equalizerBands), forKey: eqEnabledKey)
        }
    }

    static func bandsAreFlat(_ bands: [Float]) -> Bool {
        bands.allSatisfy { abs($0) < 0.05 }
    }

    /// Gain per band in dB (−12…+12).
    static var equalizerBands: [Float] {
        get {
            if let data = UserDefaults.standard.data(forKey: eqBandsKey),
               let decoded = try? JSONDecoder().decode([Float].self, from: data) {
                if decoded.count == bandFrequencies.count {
                    return decoded
                }
                if decoded.count == legacyFiveBandFrequencies.count {
                    return migrateFiveBandCurve(decoded)
                }
            }
            return Array(repeating: 0, count: bandFrequencies.count)
        }
        set {
            var clipped = Array(newValue.prefix(bandFrequencies.count).map { max(-12, min(12, $0)) })
            while clipped.count < bandFrequencies.count { clipped.append(0) }
            if let data = try? JSONEncoder().encode(clipped) {
                UserDefaults.standard.set(data, forKey: eqBandsKey)
            }
            UserDefaults.standard.set(!bandsAreFlat(clipped), forKey: eqEnabledKey)
            EqualizerProcessor.shared.updateGains(clipped)
            notify()
        }
    }

    /// Linear interpolate a legacy 5-band curve onto the 10-band centers.
    private static func migrateFiveBandCurve(_ five: [Float]) -> [Float] {
        guard five.count == legacyFiveBandFrequencies.count else {
            return Array(repeating: 0, count: bandFrequencies.count)
        }
        return bandFrequencies.map { targetHz in
            if let exact = zip(legacyFiveBandFrequencies, five).first(where: { abs($0.0 - targetHz) < 0.5 }) {
                return exact.1
            }
            // Find surrounding legacy bands in log-frequency space.
            let logT = log(max(targetHz, 1))
            var lower = (legacyFiveBandFrequencies[0], five[0])
            var upper = (legacyFiveBandFrequencies[fourCountSafe], five[fourCountSafe])
            for i in 0..<legacyFiveBandFrequencies.count {
                let hz = legacyFiveBandFrequencies[i]
                if hz <= targetHz { lower = (hz, five[i]) }
                if hz >= targetHz {
                    upper = (hz, five[i])
                    break
                }
            }
            if lower.0 == upper.0 { return lower.1 }
            let logL = log(max(lower.0, 1))
            let logU = log(max(upper.0, 1))
            let t = (logT - logL) / max(logU - logL, 0.0001)
            return lower.1 + Float(t) * (upper.1 - lower.1)
        }
    }

    private static var fourCountSafe: Int { max(0, legacyFiveBandFrequencies.count - 1) }

    static var equalizerPreset: String {
        get { UserDefaults.standard.string(forKey: eqPresetKey) ?? "Flat" }
        set { UserDefaults.standard.set(newValue, forKey: eqPresetKey) }
    }

    /// Up to three user-saved EQ curves (nil = empty slot).
    static var savedEqualizers: [SavedEQSlot?] {
        get {
            var slots: [SavedEQSlot?] = Array(repeating: nil, count: savedSlotCount)
            guard let data = UserDefaults.standard.data(forKey: eqSavedKey),
                  let decoded = try? JSONDecoder().decode([SavedEQSlot].self, from: data)
            else { return slots }
            for slot in decoded where slot.id >= 0 && slot.id < savedSlotCount {
                var migrated = slot
                if migrated.bands.count == legacyFiveBandFrequencies.count {
                    migrated.bands = migrateFiveBandCurve(migrated.bands)
                }
                guard migrated.bands.count == bandFrequencies.count else { continue }
                slots[slot.id] = migrated
            }
            return slots
        }
        set {
            let clipped = newValue.enumerated().compactMap { index, slot -> SavedEQSlot? in
                guard var slot else { return nil }
                slot.id = index
                slot.bands = Array(slot.bands.prefix(bandFrequencies.count)).map { max(-12, min(12, $0)) }
                while slot.bands.count < bandFrequencies.count { slot.bands.append(0) }
                let trimmed = slot.name.trimmingCharacters(in: .whitespacesAndNewlines)
                slot.name = trimmed.isEmpty ? "EQ \(index + 1)" : trimmed
                return slot
            }
            if let data = try? JSONEncoder().encode(clipped) {
                UserDefaults.standard.set(data, forKey: eqSavedKey)
            }
            notify()
        }
    }

    static var autoDownloadStarred: Bool {
        get { UserDefaults.standard.bool(forKey: autoDownloadStarredKey) }
        set { UserDefaults.standard.set(newValue, forKey: autoDownloadStarredKey) }
    }

    /// 10-band presets (32…16k). Values in dB.
    static let presets: [(String, [Float])] = [
        ("Flat",        [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
        ("Bass Boost",  [8, 7, 5, 3, 1, 0, 0, 0, 0, 0]),
        ("Treble Boost",[0, 0, 0, 0, 0, 1, 2, 4, 6, 7]),
        ("Vocal",       [-2, -1, 0, 2, 4, 4, 3, 2, 0, -1]),
        ("Electronic",  [6, 5, 3, 0, -2, 0, 2, 4, 5, 4]),
        ("Rock",        [5, 4, 3, 1, -1, 0, 2, 3, 4, 3]),
        ("Jazz",        [3, 2, 1, 0, 0, 1, 2, 2, 3, 2]),
        ("Classical",   [4, 3, 2, 1, 0, 0, 1, 2, 3, 4]),
        ("Loudness",    [6, 5, 3, 1, -2, -1, 1, 2, 4, 5]),
        ("Podcast",     [-4, -2, 0, 2, 4, 5, 4, 2, 0, -1]),
        ("Night",       [2, 2, 1, 0, 0, -1, -1, -2, -3, -4]),
        ("Acoustic",    [3, 3, 2, 1, 1, 1, 2, 2, 3, 2]),
        ("Dance",       [7, 6, 4, 1, 0, 0, 2, 3, 5, 4]),
        ("Hip-Hop",     [8, 7, 4, 1, -1, 0, 1, 2, 3, 2]),
        ("Custom",      [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
    ]

    static func applyPreset(_ name: String) {
        guard let bands = presets.first(where: { $0.0 == name })?.1 else { return }
        equalizerPreset = name
        equalizerBands = bands
    }

    static func savedPresetKey(slot: Int) -> String { "saved:\(slot)" }

    static func savedSlotIndex(fromPreset name: String) -> Int? {
        guard name.hasPrefix("saved:") else { return nil }
        return Int(name.dropFirst("saved:".count))
    }

    /// Write the current fader curve into a slot (overwrites if occupied).
    static func saveCurrentEqualizer(to slot: Int, name: String? = nil) {
        guard slot >= 0, slot < savedSlotCount else { return }
        var slots = savedEqualizers
        let fallback = slots[slot]?.name ?? "EQ \(slot + 1)"
        let resolved = (name ?? fallback).trimmingCharacters(in: .whitespacesAndNewlines)
        slots[slot] = SavedEQSlot(
            id: slot,
            name: resolved.isEmpty ? "EQ \(slot + 1)" : resolved,
            bands: equalizerBands
        )
        savedEqualizers = slots
        equalizerPreset = savedPresetKey(slot: slot)
    }

    static func applySavedEqualizer(slot: Int) {
        guard slot >= 0, slot < savedSlotCount,
              let saved = savedEqualizers[slot] else { return }
        equalizerBands = saved.bands
        equalizerPreset = savedPresetKey(slot: slot)
    }

    static func renameSavedEqualizer(slot: Int, name: String) {
        guard slot >= 0, slot < savedSlotCount,
              var saved = savedEqualizers[slot] else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        saved.name = trimmed.isEmpty ? "EQ \(slot + 1)" : trimmed
        var slots = savedEqualizers
        slots[slot] = saved
        savedEqualizers = slots
    }

    static func clearSavedEqualizer(slot: Int) {
        guard slot >= 0, slot < savedSlotCount else { return }
        var slots = savedEqualizers
        slots[slot] = nil
        savedEqualizers = slots
        if savedSlotIndex(fromPreset: equalizerPreset) == slot {
            equalizerPreset = "Custom"
        }
    }

    private static func notify() {
        NotificationCenter.default.post(name: audioFXDidChange, object: nil)
    }
}


extension AudioFXPreferences {
    /// Nonisolated upsample for EqualizerProcessor cold start (mirrors private migrate).
    nonisolated static func migrateFiveBandCurveForProcessor(_ five: [Float]) -> [Float] {
        let legacy: [Float] = [60, 230, 910, 3600, 14000]
        let targets: [Float] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
        guard five.count == legacy.count else {
            return Array(repeating: 0, count: targets.count)
        }
        return targets.map { targetHz in
            if let exact = zip(legacy, five).first(where: { abs($0.0 - targetHz) < 0.5 }) {
                return exact.1
            }
            let logT = log(max(targetHz, 1))
            var lower = (legacy[0], five[0])
            var upper = (legacy[legacy.count - 1], five[five.count - 1])
            for i in 0..<legacy.count {
                if legacy[i] <= targetHz { lower = (legacy[i], five[i]) }
                if legacy[i] >= targetHz {
                    upper = (legacy[i], five[i])
                    break
                }
            }
            if lower.0 == upper.0 { return lower.1 }
            let logL = log(max(lower.0, 1))
            let logU = log(max(upper.0, 1))
            let t = (logT - logL) / max(logU - logL, 0.0001)
            return lower.1 + Float(t) * (upper.1 - lower.1)
        }
    }
}

/// Computes a linear volume multiplier from ReplayGain tags.
enum ReplayGain {
    /// The gain to play `song` at. `albumRun` holds the songs from its album
    /// around it in the queue when it plays as part of that album in order,
    /// and nil when it plays among other music. An album run is levelled as
    /// a whole: with the files' album gain when they carry one, otherwise one
    /// gain worked out from the run's track gains. Songs on their own get
    /// track gain. Navidrome's 0 dB placeholders count as no tag at all.
    static func gainDB(for song: Song, albumRun: [Song]? = nil, fallback: Float = -6) -> Float {
        let tags = song.replayGain
        if let albumRun {
            if let album = tags?.measuredAlbumGain { return album }
            if let album = albumGain(of: albumRun) { return album }
        }
        if let track = tags?.measuredTrackGain { return track }
        if let album = tags?.measuredAlbumGain { return album }
        return fallback
    }

    /// One gain for songs from one album, from their track gains. An album's
    /// loudness is the duration-weighted energy mean of its songs' loudness
    /// (what an album scan measures, less its gating), so the loud songs set
    /// the level and a quiet interlude stays quieter than they are. Each song
    /// counts once, so the whole run works out the same gain, song to song.
    static func albumGain(of songs: [Song]) -> Float? {
        var seen = Set<String>()
        var energy = 0.0
        var seconds = 0.0
        for song in songs where seen.insert(song.id).inserted {
            guard let gain = song.replayGain?.measuredTrackGain else { continue }
            let weight = Double(max(song.duration ?? 0, 1))
            energy += weight * pow(10, Double(-gain) / 10)
            seconds += weight
        }
        guard seconds > 0 else { return nil }
        return Float(-10 * log10(energy / seconds))
    }

    static func linearGain(db: Float) -> Float {
        pow(10, db / 20)
    }

    /// Soft-clip so boosts don't explode AVQueuePlayer.volume (0…1).
    static func clampedVolume(gainDB: Float) -> Float {
        let linear = linearGain(db: gainDB)
        return min(1.0, max(0.15, linear))
    }
}

/// Applies ReplayGain to AVQueuePlayer.volume (EQ is a real PCM tap, not volume).
@MainActor
final class AudioFXController {
    static let shared = AudioFXController()

    /// - Parameter albumRun: the songs from its album around it in the queue
    ///   when it plays as part of that album in order (see `ReplayGain.gainDB`).
    func volume(for song: Song?, albumRun: [Song]? = nil) -> Float {
        guard let song else { return 1 }
        guard AudioFXPreferences.replayGainEnabled else { return 1 }
        let gain = ReplayGain.gainDB(for: song, albumRun: albumRun,
                                     fallback: AudioFXPreferences.replayGainFallbackDB)
        return ReplayGain.clampedVolume(gainDB: gain)
    }
}

// MARK: - Real 10-band EQ (PCM tap on AVPlayerItem)

/// Attaches an `AVAudioMix` processing tap that runs ten peaking EQ bands.
/// Flat curves keep a bypassed tap (wet≈0) so mid-track EQ can engage without
/// attaching onto an already-playing item. Coefficients live in double-buffered
/// `UnsafeMutablePointer` banks; the render callback is allocation-free and
/// uses `Synchronization.Atomic` for the published generation/slot.
final class EqualizerProcessor {
    static let shared = EqualizerProcessor()

    let bandFrequencies: [Float] = [
        32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000
    ]

    private let bandCount: Int
    /// Double-buffered gain targets (fixed storage — writers never reallocate).
    private let gainSlot0: UnsafeMutablePointer<Float>
    private let gainSlot1: UnsafeMutablePointer<Float>
    private let publishedSlot = Atomic<Int>(0)
    private let generation = Atomic<UInt64>(0)
    /// Output meter (written on the audio thread). Lets the engine notice
    /// "playhead moving, speaker silent" instead of trusting AVPlayer's rate.
    private let silentRunMs = Atomic<UInt64>(0)
    private let renderedMs = Atomic<UInt64>(0)
    private let sourceErrors = Atomic<UInt64>(0)
    /// Same as `silentRunMs`, measured after the EQ, plus how often the EQ
    /// filters had to be reset because they blew up (NaN/inf).
    private let eqSilentRunMs = Atomic<UInt64>(0)
    private let filterResets = Atomic<UInt64>(0)

    var eqMeter: (silentRunMs: UInt64, resets: UInt64) {
        (eqSilentRunMs.load(ordering: .relaxed), filterResets.load(ordering: .relaxed))
    }

    func noteEQOutput(frames: Int, sampleRate: Float, peak: Float) {
        let ms = UInt64(max(0, Double(frames) * 1000 / Double(max(sampleRate, 1))))
        if peak < 0.0001 {
            _ = eqSilentRunMs.wrappingAdd(ms, ordering: .relaxed)
        } else {
            eqSilentRunMs.store(0, ordering: .relaxed)
        }
    }

    func noteEQBypassed() {
        eqSilentRunMs.store(0, ordering: .relaxed)
    }

    func noteFilterReset() {
        _ = filterResets.wrappingAdd(1, ordering: .relaxed)
    }

    /// Milliseconds of consecutive digital silence the tap has rendered,
    /// total milliseconds rendered, and failed source pulls.
    var meter: (silentRunMs: UInt64, renderedMs: UInt64, sourceErrors: UInt64) {
        (silentRunMs.load(ordering: .relaxed),
         renderedMs.load(ordering: .relaxed),
         sourceErrors.load(ordering: .relaxed))
    }

    func noteRendered(frames: Int, sampleRate: Float, peak: Float) {
        let ms = UInt64(max(0, Double(frames) * 1000 / Double(max(sampleRate, 1))))
        _ = renderedMs.wrappingAdd(ms, ordering: .relaxed)
        if peak < 0.0001 {
            _ = silentRunMs.wrappingAdd(ms, ordering: .relaxed)
        } else {
            silentRunMs.store(0, ordering: .relaxed)
        }
    }

    func noteSourceError() {
        _ = sourceErrors.wrappingAdd(1, ordering: .relaxed)
    }

    private init() {
        bandCount = bandFrequencies.count
        gainSlot0 = .allocate(capacity: bandCount)
        gainSlot1 = .allocate(capacity: bandCount)
        gainSlot0.initialize(repeating: 0, count: bandCount)
        gainSlot1.initialize(repeating: 0, count: bandCount)
        if let data = UserDefaults.standard.data(forKey: "drome.eqBands"),
           let decoded = try? JSONDecoder().decode([Float].self, from: data) {
            let seeded: [Float]
            if decoded.count == bandCount {
                seeded = decoded
            } else if decoded.count == 5 {
                seeded = AudioFXPreferences.migrateFiveBandCurveForProcessor(decoded)
            } else {
                seeded = Array(repeating: 0, count: bandCount)
            }
            for i in 0..<min(bandCount, seeded.count) {
                gainSlot0[i] = seeded[i]
                gainSlot1[i] = seeded[i]
            }
        }
    }

    deinit {
        gainSlot0.deinitialize(count: bandCount)
        gainSlot1.deinitialize(count: bandCount)
        gainSlot0.deallocate()
        gainSlot1.deallocate()
    }

    func updateGains(_ bands: [Float]) {
        let current = publishedSlot.load(ordering: .acquiring)
        let write = 1 - current
        let dest = write == 0 ? gainSlot0 : gainSlot1
        for i in 0..<bandCount {
            dest[i] = i < bands.count ? bands[i] : 0
        }
        publishedSlot.store(write, ordering: .releasing)
        _ = generation.wrappingAdd(1, ordering: .relaxed)
    }

    var isActive: Bool {
        let slot = publishedSlot.load(ordering: .acquiring)
        let src = slot == 0 ? gainSlot0 : gainSlot1
        for i in 0..<bandCount where abs(src[i]) >= 0.05 { return true }
        return false
    }

    /// Copy published gains into a caller-owned buffer (audio thread — no alloc).
    @discardableResult
    func copyPublishedGains(into dest: UnsafeMutablePointer<Float>, count: Int) -> UInt64 {
        let slot = publishedSlot.load(ordering: .acquiring)
        let src = slot == 0 ? gainSlot0 : gainSlot1
        let n = min(count, bandCount)
        for i in 0..<n { dest[i] = src[i] }
        return generation.load(ordering: .relaxed)
    }

    /// Attach the EQ mix before the item is inserted / played.
    ///
    /// Must be awaited: setting `audioMix` on an already-playing item is a
    /// common "UI says playing, speaker is silent" failure mode. Flat curves
    /// keep a dry tap (wet≈0) so mid-track EQ only updates gains.
    ///
    /// - Parameter timeout: When set, race track load against this deadline.
    ///   Returns `false` on timeout so the caller can insert dry. Cancelled
    ///   loads must not set `audioMix` later (that reintroduces silent play).
    /// - Returns: `true` when attach finished (mix applied or dry), `false` on timeout.
    @discardableResult
    func attach(to item: AVPlayerItem, timeout: TimeInterval? = nil) async -> Bool {
        if item.audioMix != nil { return true }
        let outcome: (finished: Bool, mix: AVAudioMix?)
        if let timeout {
            outcome = await raceMix(for: item.asset, timeout: timeout)
        } else {
            outcome = (true, await makeMix(for: item.asset))
        }
        guard outcome.finished else { return false }
        guard !Task.isCancelled else { return false }
        guard let mix = outcome.mix else { return true }
        await MainActor.run {
            guard !Task.isCancelled, item.audioMix == nil else { return }
            item.audioMix = mix
        }
        return true
    }

    enum LateAttach: String {
        case attached, timedOut = "timed out", noMix = "no audio track", tooLate = "already playing"
    }

    /// Finish an attach that timed out because the song's first bytes were
    /// slow: keep loading its tracks (up to `deadline`), then add the mix only
    /// if `notStarted` confirms no audio has played from the item yet — a mix
    /// added to a playing item is the silent-speaker failure described above.
    func attachLate(
        to item: AVPlayerItem,
        deadline: TimeInterval,
        notStarted: @escaping @MainActor () -> Bool
    ) async -> LateAttach {
        if item.audioMix != nil { return .attached }
        let outcome = await raceMix(for: item.asset, timeout: deadline)
        guard outcome.finished, !Task.isCancelled else { return .timedOut }
        guard let mix = outcome.mix else { return .noMix }
        return await MainActor.run {
            guard !Task.isCancelled, item.audioMix == nil, notStarted() else { return .tooLate }
            item.audioMix = mix
            return .attached
        }
    }

    /// Race `makeMix` against a deadline. On timeout, cancel the mix task so a
    /// late `loadTracks` completion cannot attach to a playing item.
    /// (A task group can't do this: it waits for `loadTracks` even after
    /// cancelAll, which hung rebuilds on a dead network.)
    private func raceMix(
        for asset: AVAsset,
        timeout: TimeInterval
    ) async -> (finished: Bool, mix: AVAudioMix?) {
        let result = await PlaybackResilience.withDeadline(seconds: max(timeout, 0.2)) {
            await self.makeMix(for: asset)
        }
        guard let mix = result else { return (false, nil) }
        return (true, mix)
    }

    private func makeMix(for asset: AVAsset) async -> AVAudioMix? {
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        guard let track = tracks.first else { return nil }
        return buildMix(track: track)
    }

    private func buildMix(track: AVAssetTrack) -> AVAudioMix? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passUnretained(self).toOpaque(),
            init: { tap, clientInfo, tapStorageOut in
                let processor = Unmanaged<EqualizerProcessor>.fromOpaque(clientInfo!).takeUnretainedValue()
                let storage = TapStorage(processor: processor)
                tapStorageOut.pointee = Unmanaged.passRetained(storage).toOpaque()
                _ = tap
            },
            finalize: { tap in
                let storage = MTAudioProcessingTapGetStorage(tap)
                Unmanaged<TapStorage>.fromOpaque(storage).release()
            },
            prepare: { tap, maxFrames, processingFormat in
                let storagePtr = MTAudioProcessingTapGetStorage(tap)
                let storage = Unmanaged<TapStorage>.fromOpaque(storagePtr).takeUnretainedValue()
                storage.prepare(maxFrames: Int(maxFrames), format: processingFormat.pointee)
            },
            unprepare: { tap in
                let storagePtr = MTAudioProcessingTapGetStorage(tap)
                let storage = Unmanaged<TapStorage>.fromOpaque(storagePtr).takeUnretainedValue()
                storage.unprepare()
            },
            process: { tap, numberFrames, flags, bufferListInOut, numberFramesOut, flagsOut in
                var localFlags: MTAudioProcessingTapFlags = 0
                let status = MTAudioProcessingTapGetSourceAudio(
                    tap,
                    numberFrames,
                    bufferListInOut,
                    &localFlags,
                    nil,
                    numberFramesOut)
                flagsOut.pointee = localFlags
                let storagePtr = MTAudioProcessingTapGetStorage(tap)
                let storage = Unmanaged<TapStorage>.fromOpaque(storagePtr).takeUnretainedValue()
                guard status == noErr else {
                    storage.noteSourceError()
                    return
                }

                storage.process(bufferList: bufferListInOut, frameCount: Int(numberFramesOut.pointee))
                _ = flags
            }
        )

        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault,
            &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects,
            &tap)
        guard status == noErr, let tap else { return nil }

        let params = AVMutableAudioMixInputParameters(track: track)
        params.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        return mix
    }
}

// MARK: - Tap DSP

private struct BiquadCoeffs {
    var b0: Float = 1
    var b1: Float = 0
    var b2: Float = 0
    var a1: Float = 0
    var a2: Float = 0

    static func peaking(freq: Float, gainDB: Float, sampleRate: Float, q: Float = 1.1) -> BiquadCoeffs {
        var c = BiquadCoeffs()
        if abs(gainDB) < 0.05 { return c }
        // A band at or above Nyquist (16 kHz on 32 kHz audio, say) makes an
        // unstable filter that blows up to NaN over and over — clicks and
        // dropouts. Such a band has nothing to shape there: leave it flat.
        let nyquistSafe = 0.45 * max(sampleRate, 1)
        guard freq > 0, freq < nyquistSafe else { return c }
        let A = pow(10 as Float, gainDB / 40)
        let w0 = 2 * Float.pi * (freq / max(sampleRate, 1))
        let alpha = sin(w0) / (2 * q)
        let cosw = cos(w0)
        let b0n = 1 + alpha * A
        let b1n = -2 * cosw
        let b2n = 1 - alpha * A
        let a0n = 1 + alpha / A
        let a1n = -2 * cosw
        let a2n = 1 - alpha / A
        c.b0 = b0n / a0n
        c.b1 = b1n / a0n
        c.b2 = b2n / a0n
        c.a1 = a1n / a0n
        c.a2 = a2n / a0n
        return c
    }
}

private struct BiquadState {
    var z1: Float = 0
    var z2: Float = 0

    mutating func process(_ x: Float, coeffs: BiquadCoeffs) -> Float {
        let y = coeffs.b0 * x + z1
        z1 = coeffs.b1 * x - coeffs.a1 * y + z2
        z2 = coeffs.b2 * x - coeffs.a2 * y
        return y
    }
}

private final class TapStorage {
    private weak var processor: EqualizerProcessor?
    private var sampleRate: Float = 44_100
    private var channelCount: Int = 2
    private var nonInterleaved = true
    /// The filters work on Float32 samples. Anything else passes through
    /// untouched instead of being misread as floats.
    private var isFloat32 = true
    private var bitsPerChannel = 32
    private var bandCount: Int = 10

    /// Flat coefficient banks: [channel * bandCount + band]
    private var coeffBank0: UnsafeMutablePointer<BiquadCoeffs>?
    private var coeffBank1: UnsafeMutablePointer<BiquadCoeffs>?
    private var activeCoeffSlot: Int = 0
    private var lastAppliedGeneration: UInt64 = .max

    private var states: UnsafeMutablePointer<BiquadState>?
    private var stateCount: Int = 0

    private var smoothedGains: UnsafeMutablePointer<Float>?
    private var targetGains: UnsafeMutablePointer<Float>?
    private var lastAppliedGains: UnsafeMutablePointer<Float>?
    private var wet: Float = 0

    private let wetSeconds: Float = 0.12
    private let gainSeconds: Float = 0.08

    init(processor: EqualizerProcessor) {
        self.processor = processor
    }

    deinit {
        freeBuffers()
    }

    func prepare(maxFrames: Int, format: AudioStreamBasicDescription) {
        _ = maxFrames
        freeBuffers()
        sampleRate = format.mSampleRate > 0 ? Float(format.mSampleRate) : 44_100
        channelCount = max(1, Int(format.mChannelsPerFrame))
        nonInterleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        bitsPerChannel = Int(format.mBitsPerChannel)
        isFloat32 = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && format.mBitsPerChannel == 32
        wet = 0
        bandCount = processor?.bandFrequencies.count ?? 10
        let coeffCount = channelCount * bandCount
        stateCount = coeffCount

        coeffBank0 = .allocate(capacity: coeffCount)
        coeffBank1 = .allocate(capacity: coeffCount)
        coeffBank0!.initialize(repeating: BiquadCoeffs(), count: coeffCount)
        coeffBank1!.initialize(repeating: BiquadCoeffs(), count: coeffCount)

        states = .allocate(capacity: stateCount)
        states!.initialize(repeating: BiquadState(), count: stateCount)

        smoothedGains = .allocate(capacity: bandCount)
        targetGains = .allocate(capacity: bandCount)
        lastAppliedGains = .allocate(capacity: bandCount)
        smoothedGains!.initialize(repeating: 0, count: bandCount)
        targetGains!.initialize(repeating: 0, count: bandCount)
        lastAppliedGains!.initialize(repeating: 0, count: bandCount)

        activeCoeffSlot = 0
        lastAppliedGeneration = .max
        rebuildCoeffBank(slot: 0)
    }

    func unprepare() {
        wet = 0
    }

    func noteSourceError() {
        processor?.noteSourceError()
    }

    private func peak(of bufferList: UnsafeMutablePointer<AudioBufferList>) -> Float {
        var peak: Float = 0
        if !isFloat32 {
            // Integer PCM: only tell silence (all zero) from sound.
            for buffer in UnsafeMutableAudioBufferListPointer(bufferList) {
                guard let raw = buffer.mData else { continue }
                if bitsPerChannel == 16 {
                    let data = raw.assumingMemoryBound(to: Int16.self)
                    let n = Int(buffer.mDataByteSize) / MemoryLayout<Int16>.size
                    var i = 0
                    while i < n {
                        peak = max(peak, Float(abs(Int32(data[i]))) / Float(Int16.max))
                        i += 4
                    }
                } else {
                    let data = raw.assumingMemoryBound(to: UInt8.self)
                    let n = Int(buffer.mDataByteSize)
                    var i = 0
                    while i < n {
                        if data[i] != 0 { return 1 }
                        i += 4
                    }
                }
            }
            return peak
        }
        for buffer in UnsafeMutableAudioBufferListPointer(bufferList) {
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let n = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            // Every 4th sample is plenty to tell silence from music.
            var i = 0
            while i < n {
                peak = max(peak, abs(data[i]))
                i += 4
            }
        }
        return peak
    }

    func process(bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        if frameCount > 0, let processor {
            processor.noteRendered(frames: frameCount, sampleRate: sampleRate, peak: peak(of: bufferList))
        }
        guard frameCount > 0,
              isFloat32,
              let processor,
              let smoothedGains,
              let targetGains,
              let lastAppliedGains,
              let states,
              let coeffBank0,
              let coeffBank1
        else { return }

        let generation = processor.copyPublishedGains(into: targetGains, count: bandCount)
        var targetActive = false
        for i in 0..<bandCount where abs(targetGains[i]) >= 0.05 {
            targetActive = true
            break
        }
        let targetWet: Float = targetActive ? 1 : 0

        let sr = max(sampleRate, 1)
        let wetAlpha = 1 - exp(-Float(frameCount) / (wetSeconds * sr))
        let gainAlpha = 1 - exp(-Float(frameCount) / (gainSeconds * sr))
        wet += (targetWet - wet) * wetAlpha

        var gainsMoved = false
        for i in 0..<bandCount {
            let next = smoothedGains[i] + (targetGains[i] - smoothedGains[i]) * gainAlpha
            if abs(next - smoothedGains[i]) > 0.0001 { gainsMoved = true }
            smoothedGains[i] = next
        }

        if wet < 0.001, !targetActive {
            var settled = true
            for i in 0..<bandCount where abs(smoothedGains[i]) >= 0.05 {
                settled = false
                break
            }
            if settled {
                wet = 0
                processor.noteEQBypassed()
                return
            }
        }

        var delta: Float = 0
        for i in 0..<bandCount {
            delta = max(delta, abs(smoothedGains[i] - lastAppliedGains[i]))
        }
        if (gainsMoved && delta > 0.02) || generation != lastAppliedGeneration {
            let writeSlot = 1 - activeCoeffSlot
            rebuildCoeffBank(slot: writeSlot)
            activeCoeffSlot = writeSlot
            for i in 0..<bandCount { lastAppliedGains[i] = smoothedGains[i] }
            lastAppliedGeneration = generation
        }

        let mix = min(1, max(0, wet))
        let coeffs = activeCoeffSlot == 0 ? coeffBank0 : coeffBank1
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        if nonInterleaved {
            for (channel, buffer) in abl.enumerated() {
                guard channel < channelCount,
                      let data = buffer.mData?.assumingMemoryBound(to: Float.self)
                else { continue }
                let n = min(frameCount, Int(buffer.mDataByteSize) / MemoryLayout<Float>.size)
                for i in 0..<n {
                    data[i] = blend(dry: data[i], channel: channel, wet: mix, coeffs: coeffs)
                }
            }
        } else if let buffer = abl.first,
                  let data = buffer.mData?.assumingMemoryBound(to: Float.self) {
            let frames = min(
                frameCount,
                Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * max(channelCount, 1)))
            for i in 0..<frames {
                for ch in 0..<channelCount {
                    let idx = i * channelCount + ch
                    data[idx] = blend(dry: data[idx], channel: ch, wet: mix, coeffs: coeffs)
                }
            }
        }
        processor.noteEQOutput(frames: frameCount, sampleRate: sampleRate, peak: peak(of: bufferList))
    }

    private func blend(
        dry: Float, channel: Int, wet: Float, coeffs: UnsafeMutablePointer<BiquadCoeffs>
    ) -> Float {
        guard let states else { return dry }
        var sample = dry
        let base = channel * bandCount
        for b in 0..<bandCount {
            sample = states[base + b].process(sample, coeffs: coeffs[base + b])
        }
        // A filter that blows up (NaN/inf) stays that way and the clamp
        // below turns it into a flat line: silence until the next track.
        // Reset this channel's filters and pass the sample through.
        guard sample.isFinite else {
            for b in 0..<bandCount { states[base + b] = BiquadState() }
            processor?.noteFilterReset()
            return dry.isFinite ? max(-1, min(1, dry)) : 0
        }
        let mixed = dry + wet * (sample - dry)
        return max(-1, min(1, mixed))
    }

    private func rebuildCoeffBank(slot: Int) {
        guard let processor,
              let smoothedGains,
              let bank = (slot == 0 ? coeffBank0 : coeffBank1)
        else { return }
        let freqs = processor.bandFrequencies
        for channel in 0..<channelCount {
            let base = channel * bandCount
            for b in 0..<bandCount {
                let freq = b < freqs.count ? freqs[b] : 1000
                bank[base + b] = BiquadCoeffs.peaking(
                    freq: freq, gainDB: smoothedGains[b], sampleRate: sampleRate)
            }
        }
    }

    private func freeBuffers() {
        if let p = coeffBank0 {
            p.deinitialize(count: channelCount * bandCount)
            p.deallocate()
            coeffBank0 = nil
        }
        if let p = coeffBank1 {
            p.deinitialize(count: channelCount * bandCount)
            p.deallocate()
            coeffBank1 = nil
        }
        if let p = states {
            p.deinitialize(count: stateCount)
            p.deallocate()
            states = nil
        }
        if let p = smoothedGains {
            p.deinitialize(count: bandCount)
            p.deallocate()
            smoothedGains = nil
        }
        if let p = targetGains {
            p.deinitialize(count: bandCount)
            p.deallocate()
            targetGains = nil
        }
        if let p = lastAppliedGains {
            p.deinitialize(count: bandCount)
            p.deallocate()
            lastAppliedGains = nil
        }
    }
}
