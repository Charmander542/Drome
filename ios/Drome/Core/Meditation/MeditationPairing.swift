import Foundation

/// Turns the tracks of one meditation album into sessions.
///
/// Most tracks are a session on their own. A *layered* session is two tracks
/// that share a title, one marked as the voice and one as the background:
///
///     Deep Sleep (Vocals).mp3      Deep Sleep (Background).mp3
///     Body Scan - Voice            Body Scan - Music
///     Wind Down [Guided]           Wind Down [Ambience]
///
/// They play together, and the listener sets how loud the voice is.
enum MeditationPairing {
    enum Role: Equatable {
        case voice
        case background
    }

    struct Track: Equatable {
        var id: String
        var title: String
        /// File path on the server; its file name is checked when the title
        /// carries no marker.
        var path: String?
        var duration: TimeInterval
        var disc: Int
        var number: Int
    }

    struct Grouped: Equatable {
        /// Title without the voice / background marker.
        var title: String
        var voice: Track?
        var background: Track?
        /// A single, unlayered track.
        var single: Track?

        var isLayered: Bool { voice != nil && background != nil }
        var tracks: [Track] { [voice, background, single].compactMap { $0 } }
        var duration: TimeInterval { tracks.map(\.duration).max() ?? 0 }
        var firstID: String { (single ?? voice ?? background)?.id ?? "" }
    }

    static let voiceWords: Set<String> = [
        "vocal", "vocals", "voice", "voices", "voiceover", "voice over", "voice-over",
        "guided", "guide", "narration", "narrated", "narrator", "spoken", "speech",
    ]

    static let backgroundWords: Set<String> = [
        "background", "backing", "music", "music only", "ambient", "ambience", "ambiance",
        "soundscape", "sounds", "bed", "instrumental", "no voice", "without voice",
        "no vocals", "unguided",
    ]

    /// Album tracks → sessions in album order.
    static func group(_ tracks: [Track]) -> [Grouped] {
        let ordered = tracks.sorted { a, b in
            if a.disc != b.disc { return a.disc < b.disc }
            if a.number != b.number { return a.number < b.number }
            return a.title.localizedStandardCompare(b.title) == .orderedAscending
        }

        // Bucket marked tracks by their stripped title.
        struct Bucket {
            var title: String
            var voices: [Track] = []
            var backgrounds: [Track] = []
        }
        var buckets: [String: Bucket] = [:]
        var roleByID: [String: (Role, String)] = [:]
        for track in ordered {
            guard let (role, base) = classify(track) else { continue }
            let key = normalized(base)
            guard !key.isEmpty else { continue }
            roleByID[track.id] = (role, key)
            var bucket = buckets[key] ?? Bucket(title: base)
            if role == .voice { bucket.voices.append(track) } else { bucket.backgrounds.append(track) }
            buckets[key] = bucket
        }

        var result: [Grouped] = []
        var emitted = Set<String>()
        for track in ordered {
            if let (_, key) = roleByID[track.id], let bucket = buckets[key],
               let voice = bucket.voices.first, let background = bucket.backgrounds.first {
                // Pair the first voice with the first background; any extra
                // marked tracks under the same title play on their own.
                if track.id == voice.id || track.id == background.id {
                    guard emitted.insert(key).inserted else { continue }
                    result.append(Grouped(title: bucket.title, voice: voice, background: background))
                    continue
                }
            }
            let title = roleByID[track.id] != nil ? (classify(track)?.base ?? track.title) : track.title
            result.append(Grouped(title: cleanTitle(title), single: track))
        }
        return result
    }

    /// The role marker on a track, and its title without it.
    static func classify(_ track: Track) -> (role: Role, base: String)? {
        if let hit = classify(title: track.title) { return hit }
        if let path = track.path {
            let file = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            if let hit = classify(title: file) {
                // Keep the nicer tag title when the file name gave the role.
                let tagBase = cleanTitle(track.title)
                return (hit.role, tagBase.isEmpty || normalized(tagBase) == normalized(file) ? hit.base : tagBase)
            }
        }
        return nil
    }

    static func classify(title raw: String) -> (role: Role, base: String)? {
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // "(Vocals)" / "[Background]" / "{Voice}" at the end.
        if let open = title.lastIndex(where: { "([{".contains($0) }),
           let last = title.last, ")]}".contains(last), open < title.index(before: title.endIndex) {
            let inner = String(title[title.index(after: open)..<title.index(before: title.endIndex)])
            if let role = role(for: inner) {
                return (role, cleanTitle(String(title[..<open])))
            }
        }
        // "Title - Vocals" / "Title – Background" / "Title_voice" / "Title: Music".
        for separator in [" - ", " – ", " — ", ": ", "_", " | "] {
            if let range = title.range(of: separator, options: .backwards) {
                let tail = String(title[range.upperBound...])
                if let role = role(for: tail) {
                    return (role, cleanTitle(String(title[..<range.lowerBound])))
                }
            }
        }
        return nil
    }

    static func role(for word: String) -> Role? {
        let lower = word
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "track", with: "")
            .replacingOccurrences(of: "layer", with: "")
            .replacingOccurrences(of: "stem", with: "")
            .trimmingCharacters(in: .whitespaces)
        if voiceWords.contains(lower) { return .voice }
        if backgroundWords.contains(lower) { return .background }
        return nil
    }

    static func cleanTitle(_ title: String) -> String {
        var t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = t.last, "-–—:_|".contains(last) {
            t.removeLast()
            t = t.trimmingCharacters(in: .whitespaces)
        }
        return t
    }

    /// Lowercased letters and digits only, so "Deep Sleep" == "deep-sleep".
    static func normalized(_ title: String) -> String {
        String(title.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// Words that mark a pack or session as a sleep one (night art, moon).
    static func looksLikeSleep(_ texts: [String?]) -> Bool {
        // Substrings that can't hide inside unrelated words…
        let fragments = ["sleep", "bedtime", "insomnia", "wind down", "winddown", "lullaby", "dream"]
        // …and short words that must stand alone ("rest" ≠ "forest").
        let words: Set<String> = ["night", "nighttime", "nap", "rest", "bed"]
        return texts.compactMap { $0?.lowercased() }.contains { text in
            if fragments.contains(where: { text.contains($0) }) { return true }
            let tokens = text.split(whereSeparator: { !$0.isLetter }).map(String.init)
            return tokens.contains { words.contains($0) }
        }
    }
}
