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

    /// Album tracks → sessions in album order. `pack` names sessions whose
    /// title is only an export stamp ("untitled-15min-…").
    static func group(_ tracks: [Track], pack: String = "") -> [Grouped] {
        let ordered = unnumberLoneLayers(tidyExportTitles(tracks.sorted { a, b in
            if a.disc != b.disc { return a.disc < b.disc }
            if a.number != b.number { return a.number < b.number }
            // Untagged exports: the trailing id is the recording order.
            if let x = exportID(a.title), let y = exportID(b.title), x != y { return x < y }
            return a.title.localizedStandardCompare(b.title) == .orderedAscending
        }, pack: pack))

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

    // MARK: Export stamps

    /// Meditation exports are named "<Pack>-untitled-15min-SC-830-VOICE-1234"
    /// and Navidrome shows that file name when the title tag is empty. Splits
    /// such a title into the name before "untitled" and the role marker after
    /// it; nil when the title has no "untitled" stamp.
    static func exportStamp(_ title: String) -> (base: String, role: Role?)? {
        let pattern = #"(?i)(?:^|[\s\-_·:|.,]+)untitled(?![a-z])"#
        guard let range = title.range(of: pattern, options: .regularExpression) else { return nil }
        let base = cleanTitle(String(title[..<range.lowerBound])
            .trimmingCharacters(in: CharacterSet(charactersIn: " -_·:|.,")))
        let rest = title[range.upperBound...]
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        var role: Role?
        for token in rest { role = Self.role(for: token) ?? role }
        return (base, role)
    }

    /// The trailing number of a stamped title ("…-VOICE-1234567" → 1234567).
    static func exportID(_ title: String) -> Int? {
        guard exportStamp(title) != nil,
              let last = title.split(whereSeparator: { !$0.isNumber && !$0.isLetter }).last,
              last.allSatisfy(\.isNumber) else { return nil }
        return Int(last)
    }

    /// Rewrites stamped titles the way the server's tagger would:
    /// "Pack (Voice)" / "Pack (Ambience)" for layers, "Session 2 · 10 min"
    /// when every session comes in several lengths, otherwise "Pack · 1 hr"
    /// (or just "Pack" for a lone file). Order is kept.
    static func tidyExportTitles(_ tracks: [Track], pack: String) -> [Track] {
        var out = tracks
        var stamps: [Int: (base: String, role: Role?)] = [:]
        var rolesByBase: [String: Set<Role>] = [:]
        for (i, track) in tracks.enumerated() {
            guard let stamp = exportStamp(track.title) else { continue }
            let base = stamp.base.isEmpty ? pack.trimmingCharacters(in: .whitespaces) : stamp.base
            guard !base.isEmpty else { continue }
            stamps[i] = (base, stamp.role)
            if let role = stamp.role { rolesByBase[normalized(base), default: []].insert(role) }
        }
        // A marker only makes a layer when the name has a voice and a
        // background. "…-AMBIENCE-…" files with no voice are plain sounds,
        // usually one sound in several lengths.
        for (i, stamp) in stamps where stamp.role != nil && rolesByBase[normalized(stamp.base)]?.count != 2 {
            stamps[i] = (stamp.base, nil)
        }
        var plainByBase: [String: [Int]] = [:]
        var baseOrder: [String] = []
        var roleTotals: [String: Int] = [:]
        for i in stamps.keys.sorted() {
            guard let stamp = stamps[i] else { continue }
            if let role = stamp.role {
                roleTotals["\(normalized(stamp.base))|\(role)", default: 0] += 1
            } else {
                let key = normalized(stamp.base)
                if plainByBase[key] == nil { baseOrder.append(key) }
                plainByBase[key, default: []].append(i)
            }
        }
        // Layers: several of one role under one name are numbered so the
        // first voice pairs with the first background, and so on.
        var roleSeen: [String: Int] = [:]
        for i in stamps.keys.sorted() {
            guard let stamp = stamps[i], let role = stamp.role else { continue }
            let key = "\(normalized(stamp.base))|\(role)"
            roleSeen[key, default: 0] += 1
            let base = (roleTotals[key] ?? 0) > 1 ? "\(stamp.base) \(roleSeen[key]!)" : stamp.base
            out[i].title = "\(base) (\(role == .voice ? "Voice" : "Background"))"
        }
        for key in baseOrder {
            guard let members = plainByBase[key], let base = stamps[members[0]]?.base else { continue }
            if members.count == 1 {
                out[members[0]].title = base
                continue
            }
            let buckets = Set(members.map { lengthBucket(tracks[$0].duration) })
            if buckets.count >= 2, members.count > buckets.count {
                // Every session in several lengths: consecutive files form a
                // session; a repeated length or a full set starts the next.
                var session = 0
                var current: Set<Int> = []
                for i in members {
                    let b = lengthBucket(tracks[i].duration)
                    if current.isEmpty || current.contains(b) || current.count >= buckets.count {
                        session += 1
                        current = []
                    }
                    current.insert(b)
                    out[i].title = "Session \(session) · \(lengthLabel(tracks[i].duration))"
                }
            } else {
                var totals: [String: Int] = [:]
                for i in members { totals[lengthLabel(tracks[i].duration), default: 0] += 1 }
                var seen: [String: Int] = [:]
                for i in members {
                    let label = lengthLabel(tracks[i].duration)
                    seen[label, default: 0] += 1
                    let suffix = (totals[label] ?? 0) > 1 ? " \(seen[label]!)" : ""
                    out[i].title = "\(base) · \(label)\(suffix)"
                }
            }
        }
        return out
    }

    /// Titles the server's tagger numbered as layers ("Orange Noise 1
    /// (Ambience)", "Orange Noise 2 (Ambience)") in a pack that has only one
    /// kind of marker, so nothing to layer them with. They're one sound in
    /// several lengths: "Orange Noise · 1 hr" / "· 8 hr", which fold into one
    /// row with a length pill. Left alone unless numbered 1…N with a
    /// different length each.
    static func unnumberLoneLayers(_ tracks: [Track]) -> [Track] {
        var kinds = Set<String>()
        var numbered: [String: [(index: Int, name: String, number: Int)]] = [:]
        var order: [String] = []
        for (i, track) in tracks.enumerated() {
            let base: String
            if let (role, stripped) = classify(track) {
                kinds.insert(role == .voice ? "voice" : "background")
                base = stripped
            } else if let stripped = mixedBase(track.title) {
                kinds.insert("mixed")
                base = stripped
            } else {
                continue
            }
            guard let (name, number) = trailingNumber(base) else { continue }
            let key = normalized(name)
            if numbered[key] == nil { order.append(key) }
            numbered[key, default: []].append((i, name, number))
        }
        guard kinds.count == 1 else { return tracks }
        var out = tracks
        for key in order {
            guard let members = numbered[key], members.count >= 2,
                  Set(members.map(\.number)) == Set(1...members.count) else { continue }
            let labels = members.map { lengthLabel(tracks[$0.index].duration) }
            guard Set(labels).count == members.count else { continue }
            for (member, label) in zip(members, labels) {
                out[member.index].title = "\(member.name) · \(label)"
            }
        }
        return out
    }

    /// "Orange Noise 2" → ("Orange Noise", 2).
    static func trailingNumber(_ title: String) -> (name: String, number: Int)? {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        guard let space = trimmed.lastIndex(of: " ") else { return nil }
        let digits = trimmed[trimmed.index(after: space)...]
        guard (1...3).contains(digits.count), digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber),
              let number = Int(digits) else { return nil }
        let name = cleanTitle(String(trimmed[..<space]))
        return name.isEmpty ? nil : (name, number)
    }

    /// "Pack 2 (Mixed)" → "Pack 2": the tagger's marker for a file that
    /// already has the voice and the music in it.
    static func mixedBase(_ title: String) -> String? {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        for marker in ["(mixed)", "(mix)"] where trimmed.lowercased().hasSuffix(marker) {
            let base = cleanTitle(String(trimmed.dropLast(marker.count)))
            return base.isEmpty ? nil : base
        }
        return nil
    }

    /// "10 min" (5-minute steps from 10), "1.5 hr" past 55 minutes.
    static func lengthLabel(_ seconds: TimeInterval) -> String {
        let minutes = seconds / 60
        if minutes >= 55 {
            let hours = max(1, (minutes / 30).rounded() / 2)
            return hours == hours.rounded() ? "\(Int(hours)) hr" : "\(hours) hr"
        }
        if minutes >= 10 { return "\(Int(minutes / 5) * 5) min" }
        return "\(max(1, Int(minutes.rounded()))) min"
    }

    static func lengthBucket(_ seconds: TimeInterval) -> Int {
        let minutes = seconds / 60
        if minutes >= 55 { return Int((minutes / 30).rounded()) * 1000 }
        if minutes >= 10 { return Int(minutes / 5) * 5 }
        return Int(minutes.rounded())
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
