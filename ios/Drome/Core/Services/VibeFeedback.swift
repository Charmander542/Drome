import Foundation

/// What this listener skipped inside one vibe, so a song that didn't fit Hype
/// stops coming back to Hype — and only Hype. The global taste profile
/// (`ListenerMemory`) already learns "less of this artist" from skips; this is
/// narrower: a slow song skipped in Hype is still welcome in Chill.
///
/// Skips fade with a 45-day half-life, so a bad-mood afternoon doesn't
/// shape a vibe forever.
struct VibeFeedback: Codable, Sendable, Equatable {
    struct Mark: Codable, Sendable, Equatable {
        var weight: Double
        var at: TimeInterval
    }

    /// Song id → decayed skips.
    var songs: [String: Mark] = [:]
    /// Artist key (`VibeEngine.artistKey`) → decayed skips.
    var artists: [String: Mark] = [:]

    static let empty = VibeFeedback()
    static let halfLife: TimeInterval = 45 * 24 * 3600
    static let maxSongs = 400
    static let maxArtists = 200

    var isEmpty: Bool { songs.isEmpty && artists.isEmpty }

    /// How often this song should come up in this vibe: one recent skip all but
    /// retires it here, and it creeps back as the skip fades.
    func songFactor(_ id: String, now: TimeInterval = Date().timeIntervalSince1970) -> Double {
        let skips = decayed(songs[id], now: now)
        guard skips > 0.05 else { return 1 }
        return max(0.08, pow(0.3, skips))
    }

    /// Several of an artist's songs skipped here leans the whole artist down
    /// in this vibe, but never out — one bad pick shouldn't bury them.
    func artistFactor(_ key: String, now: TimeInterval = Date().timeIntervalSince1970) -> Double {
        let skips = decayed(artists[key], now: now)
        guard skips > 0.05 else { return 1 }
        return max(0.45, pow(0.8, skips))
    }

    /// Songs skipped here recently enough to still count.
    func skippedSongIDs(now: TimeInterval = Date().timeIntervalSince1970) -> Set<String> {
        Set(songs.compactMap { decayed($0.value, now: now) >= 0.5 ? $0.key : nil })
    }

    mutating func noteSkip(songID: String, artistKey: String?, at now: TimeInterval) {
        songs[songID] = Mark(weight: decayed(songs[songID], now: now) + 1, at: now)
        if let artistKey, !artistKey.isEmpty {
            artists[artistKey] = Mark(weight: decayed(artists[artistKey], now: now) + 1, at: now)
        }
        prune(now: now)
    }

    mutating func prune(now: TimeInterval) {
        songs = songs.filter { decayed($0.value, now: now) >= 0.05 }
        artists = artists.filter { decayed($0.value, now: now) >= 0.05 }
        if songs.count > Self.maxSongs {
            songs = Dictionary(uniqueKeysWithValues: songs.sorted { $0.value.at > $1.value.at }
                .prefix(Self.maxSongs).map { ($0.key, $0.value) })
        }
        if artists.count > Self.maxArtists {
            artists = Dictionary(uniqueKeysWithValues: artists.sorted { $0.value.at > $1.value.at }
                .prefix(Self.maxArtists).map { ($0.key, $0.value) })
        }
    }

    private func decayed(_ mark: Mark?, now: TimeInterval) -> Double {
        guard let mark else { return 0 }
        let age = max(0, now - mark.at)
        return mark.weight * exp(-log(2) * age / Self.halfLife)
    }
}

/// Per-user, per-vibe skip memory in UserDefaults (small: a few hundred ids).
@MainActor
enum VibeFeedbackStore {
    private static func key(_ userKey: String) -> String { "drome.vibeFeedback.\(userKey)" }
    private static func sinceKey(_ userKey: String) -> String { "drome.vibeFeedback.since.\(userKey)" }

    static func feedback(for vibe: MoodVibe, userKey: String) -> VibeFeedback {
        all(userKey: userKey)[vibe.rawValue] ?? .empty
    }

    /// An early skip while a vibe (or a Made for you mix built from one) played.
    static func noteSkip(_ song: Song, vibe: MoodVibe, userKey: String, at: Date = Date()) {
        guard vibe != .lucky, !song.isPreview else { return }
        _ = trackingSince(userKey: userKey)
        var everything = all(userKey: userKey)
        var feedback = everything[vibe.rawValue] ?? .empty
        feedback.noteSkip(
            songID: song.id,
            artistKey: VibeEngine.artistKey(song),
            at: at.timeIntervalSince1970)
        everything[vibe.rawValue] = feedback
        save(everything, userKey: userKey)
    }

    /// Since when skips in vibes have been written down. History logs every
    /// song that starts, skipped or not, so a vibe play only says "kept" when
    /// it's newer than this. Starts counting the first time it's asked.
    static func trackingSince(userKey: String) -> TimeInterval {
        let stored = UserDefaults.standard.double(forKey: sinceKey(userKey))
        if stored > 0 { return stored }
        let now = Date().timeIntervalSince1970
        UserDefaults.standard.set(now, forKey: sinceKey(userKey))
        return now
    }

    /// Skips aren't being written down (Learn from skips is off, or they were
    /// just forgotten): plays until now can't count as kept.
    static func restartTracking(userKey: String) {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: sinceKey(userKey))
    }

    /// Settings ▸ forget skips clears these too.
    static func clear(userKey: String) {
        UserDefaults.standard.removeObject(forKey: key(userKey))
        restartTracking(userKey: userKey)
    }

    /// Queue labels whose plays count as this vibe's: the tuner station and
    /// any Made for you time-of-day card built from it.
    static func mixLabels(for vibe: MoodVibe) -> [String] {
        guard vibe != .lucky else { return [] }
        let dayparts = MadeForYouStore.Daypart.allCases
            .filter { $0.vibe == vibe }
            .map(\.title)
        return [vibe.title] + vibe.formerTitles + dayparts
    }

    /// The vibe a playing mix was built from, by its queue label: the tuner's
    /// stations ("Lift", or "Hype" from before the rename) and Made for you's
    /// time-of-day cards ("Morning Mix").
    static func vibe(forMixLabel label: String?) -> MoodVibe? {
        guard let label, !label.isEmpty else { return nil }
        if let vibe = MoodVibe.allCases.first(where: { $0.title == label || $0.formerTitles.contains(label) }) {
            return vibe == .lucky ? nil : vibe
        }
        return MadeForYouStore.Daypart.allCases.first(where: { $0.title == label })?.vibe
    }

    private static func all(userKey: String) -> [String: VibeFeedback] {
        guard let data = UserDefaults.standard.data(forKey: key(userKey)),
              let decoded = try? JSONDecoder().decode([String: VibeFeedback].self, from: data)
        else { return [:] }
        return decoded
    }

    private static func save(_ value: [String: VibeFeedback], userKey: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        UserDefaults.standard.set(data, forKey: key(userKey))
    }
}

/// Who each Vibe Tuner station has opened a mix with, newest last, per user:
/// after each Play the station moves on to someone it hasn't opened with
/// lately, and carries on from there after a relaunch.
@MainActor
enum VibeLeadRotation {
    private static func key(_ userKey: String) -> String { "drome.vibeLeads.opened.\(userKey)" }
    /// More than a station takes turns with, so it gets all the way round.
    static let remembered = 24

    static func opened(_ vibe: MoodVibe, userKey: String) -> [String] {
        all(userKey: userKey)[vibe.rawValue] ?? []
    }

    static func noteOpened(_ artistKey: String, vibe: MoodVibe, userKey: String) {
        var everything = all(userKey: userKey)
        everything[vibe.rawValue] = noting(artistKey, in: everything[vibe.rawValue] ?? [])
        UserDefaults.standard.set(everything, forKey: key(userKey))
    }

    /// `opened` with `artistKey` moved to the end (newest), trimmed to `remembered`.
    static func noting(_ artistKey: String, in opened: [String]) -> [String] {
        Array((opened.filter { $0 != artistKey } + [artistKey]).suffix(remembered))
    }

    private static func all(userKey: String) -> [String: [String]] {
        UserDefaults.standard.dictionary(forKey: key(userKey)) as? [String: [String]] ?? [:]
    }
}
