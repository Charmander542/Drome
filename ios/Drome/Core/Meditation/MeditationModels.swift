import Foundation

/// A meditation album on the server: a course, a pack, or a single session.
struct MeditationPack: Codable, Identifiable, Hashable {
    let id: String
    var title: String
    var teacher: String?
    var coverArt: String?
    var duration: Int?
    var trackCount: Int?
    var genre: String?
    var created: String?

    init(album: Album) {
        id = album.id
        title = album.name
        teacher = album.artist
        coverArt = album.coverArt
        duration = album.duration
        trackCount = album.songCount
        genre = album.genre
        created = album.created
    }

    var isSleep: Bool { MeditationPairing.looksLikeSleep([title, genre]) }

    var displayTeacher: String? {
        let trimmed = teacher?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty, trimmed.lowercased() != "various artists",
              trimmed.lowercased() != "[unknown artist]" else { return nil }
        return trimmed
    }
}

/// One thing you press play on. Usually one file; a layered session is a
/// voice file and a background file played together.
struct MeditationSession: Codable, Identifiable, Hashable {
    let id: String
    var title: String
    var packID: String
    var packTitle: String
    var teacher: String?
    var coverArt: String?
    var genre: String?
    /// The guided track, or the only track of a plain session.
    var voice: Song?
    var background: Song?
    var duration: TimeInterval
    /// Position in the pack, from 0.
    var index: Int
    /// The same session recorded in several lengths ("Session 3 · 10 min",
    /// "· 15 min", …), shortest first, this one included. The pack lists one
    /// row; the player's length pill switches between them. Nil when there's
    /// only one length.
    var lengths: [MeditationSession]?
    /// Shared by every length of one session.
    var groupKey: String?

    /// Every length of this session (just itself when there's one).
    var allLengths: [MeditationSession] { lengths ?? [self] }
    var hasLengths: Bool { (lengths?.count ?? 0) > 1 }

    /// Same row in a list: the same file, or another length of it.
    func isSameItem(as other: MeditationSession) -> Bool {
        if id == other.id { return true }
        guard let groupKey else { return false }
        return groupKey == other.groupKey
    }

    var isLayered: Bool { voice != nil && background != nil }
    var isSleep: Bool { MeditationPairing.looksLikeSleep([title, packTitle, genre]) }
    var songs: [Song] { [voice, background].compactMap { $0 } }

    var displayTeacher: String? {
        let trimmed = teacher?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty, trimmed.lowercased() != "various artists",
              trimmed.lowercased() != "[unknown artist]" else { return nil }
        return trimmed
    }

    /// "12 min", or "10 · 15 · 20 min" / "1 hr · 8 hr" for several lengths.
    var lengthText: String {
        guard hasLengths, let lengths else { return MeditationFormat.minutes(duration) }
        let labels = lengths.map { MeditationFormat.minutes($0.duration) }
        if labels.allSatisfy({ $0.hasSuffix(" min") && !$0.contains("hr") }) {
            return labels.map { $0.replacingOccurrences(of: " min", with: "") }
                .joined(separator: " · ") + " min"
        }
        return labels.joined(separator: " · ")
    }

    /// "Session 3 · 10 min" → ("Session 3", "10 min"); also "Pack · 1 hr 2".
    static func splitLength(_ title: String) -> (base: String, length: String)? {
        let pattern = #"^(.+?)\s+·\s+(\d+(?:\.\d+)?\s*(?:hr|min)(?:\s+\d+\s*min)?)(?:\s+\d+)?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
              let base = Range(match.range(at: 1), in: title),
              let length = Range(match.range(at: 2), in: title) else { return nil }
        return (String(title[base]), String(title[length]))
    }

    /// Fold "<name> · <length>" sessions that share a name into one item.
    static func mergingLengths(_ sessions: [MeditationSession], packID: String) -> [MeditationSession] {
        var order: [String] = []
        var groups: [String: [MeditationSession]] = [:]
        var singles: [String: MeditationSession] = [:]
        for session in sessions {
            if !session.isLayered, let split = splitLength(session.title) {
                let key = "len:" + split.base.lowercased()
                if groups[key] == nil { order.append(key) }
                var renamed = session
                renamed.title = split.base
                groups[key, default: []].append(renamed)
            } else {
                order.append("id:" + session.id)
                singles["id:" + session.id] = session
            }
        }
        var out: [MeditationSession] = []
        for key in order {
            if let single = singles[key] {
                out.append(single)
                continue
            }
            guard var members = groups[key] else { continue }
            let labels = members.compactMap { splitLength(fullTitle(of: $0, in: sessions))?.length }
            if members.count == 1 || Set(labels).count < members.count {
                // One length only, or the same length twice ("Pack · 10 min",
                // "Pack · 10 min 2"): separate rows with their full titles.
                for member in members { out.append(sessions.first { $0.id == member.id } ?? member) }
                continue
            }
            members.sort { $0.duration < $1.duration }
            let groupKey = packID + "|" + key
            for i in members.indices { members[i].groupKey = groupKey }
            var lead = members[0]
            lead.lengths = members
            out.append(lead)
        }
        for i in out.indices {
            out[i].index = i
            if var lengths = out[i].lengths {
                for j in lengths.indices {
                    lengths[j].index = i
                    lengths[j].lengths = nil
                }
                // Each length can reach the others from the player.
                let all = lengths
                for j in lengths.indices { lengths[j].lengths = all }
                out[i].lengths = lengths
            }
        }
        return out
    }

    private static func fullTitle(of member: MeditationSession, in sessions: [MeditationSession]) -> String {
        sessions.first { $0.id == member.id }?.title ?? member.title
    }

    static func sessions(for pack: MeditationPack, songs: [Song]) -> [MeditationSession] {
        let byID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let tracks = songs.map {
            MeditationPairing.Track(
                id: $0.id,
                title: $0.title,
                path: $0.path,
                duration: TimeInterval(max(0, $0.duration ?? 0)),
                disc: $0.discNumber ?? 0,
                number: $0.track ?? 0)
        }
        let grouped = MeditationPairing.group(tracks, pack: pack.title).enumerated().map { index, group in
            let voice = (group.single ?? group.voice).flatMap { byID[$0.id] }
            let background = group.isLayered ? group.background.flatMap { byID[$0.id] } : nil
            let id = [voice?.id, background?.id].compactMap { $0 }.joined(separator: "+")
            let lead = voice ?? background
            return MeditationSession(
                id: id,
                title: group.title.isEmpty ? pack.title : group.title,
                packID: pack.id,
                packTitle: pack.title,
                teacher: lead?.artist ?? pack.teacher,
                coverArt: lead?.coverArt ?? pack.coverArt,
                genre: lead?.genre ?? pack.genre,
                voice: voice ?? background,
                background: background,
                duration: group.duration,
                index: index)
        }
        return mergingLengths(grouped, packID: pack.id)
    }
}

/// Where you are in a session, and whether you finished it.
struct MeditationProgress: Codable, Hashable {
    var position: TimeInterval
    var duration: TimeInterval
    var updatedAt: Date
    var finished: Bool
}

/// Lifetime practice numbers, shown at the top of the Meditate section.
struct MeditationStats: Codable, Hashable {
    var totalSeconds: TimeInterval = 0
    var sessionsFinished = 0
    /// Calendar days (yyyy-MM-dd, local time) with at least a minute listened.
    var days: [String] = []
    /// Seconds listened on `currentDay`, so a day counts after one minute.
    var currentDay: String?
    var currentDaySeconds: TimeInterval = 0

    var totalMinutes: Int { Int(totalSeconds / 60) }

    /// Consecutive days up to today (or yesterday, so the streak survives
    /// until you've had a chance to sit today).
    func streak(today: Date = Date(), calendar: Calendar = .current) -> Int {
        let set = Set(days)
        var day = calendar.startOfDay(for: today)
        if !set.contains(Self.key(day, calendar: calendar)) {
            guard let yesterday = calendar.date(byAdding: .day, value: -1, to: day) else { return 0 }
            day = yesterday
        }
        var count = 0
        while set.contains(Self.key(day, calendar: calendar)) {
            count += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return count
    }

    static func key(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

enum MeditationFormat {
    static func minutes(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(max(1, minutes)) min" }
        let hours = minutes / 60
        let rem = minutes % 60
        return rem == 0 ? "\(hours) hr" : "\(hours) hr \(rem) min"
    }

    /// "4:05" / "1:02:09"
    static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
}

/// Session progress, per-session voice level and practice stats, per server.
@MainActor
final class MeditationStore {
    private let defaults = UserDefaults.standard
    private let progressKey: String
    private let statsKey: String
    private let mixKey: String
    private let packsKey: String
    private let sessionsKey: String

    private(set) var progress: [String: MeditationProgress]
    private(set) var stats: MeditationStats
    private var mixes: [String: Double]

    init(serverKey: String) {
        progressKey = "meditation.progress.\(serverKey)"
        statsKey = "meditation.stats.\(serverKey)"
        mixKey = "meditation.voiceLevel.\(serverKey)"
        packsKey = "meditation.packs.\(serverKey)"
        // v3: export-stamp titles ("-untitled-15min-…") are tidied when built.
        // v4: marker-only sounds ("Orange Noise 1/2 (Ambience)") fold into lengths.
        sessionsKey = "meditation.sessions.v4.\(serverKey)"
        let decoder = JSONDecoder()
        progress = defaults.data(forKey: progressKey)
            .flatMap { try? decoder.decode([String: MeditationProgress].self, from: $0) } ?? [:]
        stats = defaults.data(forKey: statsKey)
            .flatMap { try? decoder.decode(MeditationStats.self, from: $0) } ?? MeditationStats()
        mixes = defaults.dictionary(forKey: mixKey) as? [String: Double] ?? [:]
    }

    // MARK: Cached listing

    var cachedPacks: [MeditationPack] {
        defaults.data(forKey: packsKey).flatMap { try? JSONDecoder().decode([MeditationPack].self, from: $0) } ?? []
    }

    func cachePacks(_ packs: [MeditationPack]) {
        if let data = try? JSONEncoder().encode(packs) { defaults.set(data, forKey: packsKey) }
    }

    /// Sessions per pack live in a file — they can run to thousands.
    private var sessionsFile: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("\(sessionsKey).json")
    }

    var cachedSessions: [String: [MeditationSession]] {
        (try? Data(contentsOf: sessionsFile))
            .flatMap { try? JSONDecoder().decode([String: [MeditationSession]].self, from: $0) } ?? [:]
    }

    func cacheSessions(_ sessions: [String: [MeditationSession]]) {
        if let data = try? JSONEncoder().encode(sessions) {
            try? data.write(to: sessionsFile, options: .atomic)
        }
    }

    // MARK: Progress

    func progress(for sessionID: String) -> MeditationProgress? { progress[sessionID] }

    func setProgress(_ value: MeditationProgress, for sessionID: String) {
        progress[sessionID] = value
        save(progress, key: progressKey)
    }

    func clearProgress(for sessionID: String) {
        progress[sessionID] = nil
        save(progress, key: progressKey)
    }

    // MARK: Voice level

    /// 0 = background only, 1 = full voice. New sessions start at full voice.
    func voiceLevel(for sessionID: String) -> Double {
        mixes[sessionID] ?? defaults.object(forKey: mixKey + ".last") as? Double ?? 1
    }

    func setVoiceLevel(_ level: Double, for sessionID: String) {
        mixes[sessionID] = level
        defaults.set(mixes, forKey: mixKey)
        defaults.set(level, forKey: mixKey + ".last")
    }

    // MARK: Stats

    func addListening(seconds: TimeInterval, on date: Date = Date()) {
        guard seconds > 0, seconds < 600 else { return }
        stats.totalSeconds += seconds
        let key = MeditationStats.key(date)
        if stats.currentDay != key {
            stats.currentDay = key
            stats.currentDaySeconds = 0
        }
        stats.currentDaySeconds += seconds
        if !stats.days.contains(key), stats.currentDaySeconds >= 60 {
            stats.days.append(key)
            if stats.days.count > 800 { stats.days.removeFirst(stats.days.count - 800) }
        }
        save(stats, key: statsKey)
    }

    func noteFinished() {
        stats.sessionsFinished += 1
        save(stats, key: statsKey)
    }

    private func save<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }
}
