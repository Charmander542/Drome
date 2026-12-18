import Foundation

/// How strict Clean mode is.
enum CleanModeLevel: String, CaseIterable, Identifiable {
    /// Lyrics and songs as they are.
    case off
    /// Swear words in lyrics show as "****"; every song still plays.
    case hideWords
    /// Swear words hidden, and songs known to be explicit are skipped.
    case skipExplicit

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "Off"
        case .hideWords: return "Hide swear words"
        case .skipExplicit: return "Skip explicit songs"
        }
    }
}

/// Clean mode: blanks swear words in lyrics and, at the strictest level,
/// skips explicit songs in queues, mixes and shuffle.
///
/// A song counts as explicit when Navidrome says so (`explicitStatus`), when
/// the companion lists its lyrics file as having swears, or when lyrics this
/// app loaded for it had swears. Songs with no lyrics anywhere are unknown and
/// keep playing.
enum CleanMode {
    static let didChange = Notification.Name("drome.cleanModeDidChange")
    private static let levelKey = "drome.cleanMode"
    private static let refreshInterval: TimeInterval = 60 * 60

    static var level: CleanModeLevel {
        get {
            UserDefaults.standard.string(forKey: levelKey).flatMap(CleanModeLevel.init) ?? .off
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: levelKey)
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }

    static var masksLyrics: Bool { level != .off }
    static var skipsExplicit: Bool { level == .skipExplicit }

    // MARK: - Which songs are explicit

    private static let lock = NSLock()
    private static var explicitPaths: Set<String> = []
    private static var learnedIDs: Set<String> = []
    private static var learnedClean: Set<String> = []
    private static var loadedDisk = false
    private static var lastRefresh: Date?

    /// True when Clean mode is on its strictest level and the song is explicit.
    static func skips(_ song: Song) -> Bool {
        skipsExplicit && !song.isPreview && isExplicit(song)
    }

    static func isExplicit(_ song: Song) -> Bool {
        switch song.explicitStatus?.lowercased() {
        case "explicit", "e": return true
        case "clean", "c": return false
        default: break
        }
        ensureDiskLoaded()
        lock.lock(); defer { lock.unlock() }
        if learnedIDs.contains(song.id) { return true }
        if learnedClean.contains(song.id) { return false }
        guard let path = song.path, !path.isEmpty else { return false }
        return explicitPaths.contains(pathKey(path))
    }

    /// Library-relative path without its extension — the companion's key.
    static func pathKey(_ path: String) -> String {
        var trimmed = path
        while trimmed.hasPrefix("/") { trimmed.removeFirst() }
        if let dot = trimmed.lastIndex(of: "."),
           !trimmed[dot...].contains("/"),
           trimmed.distance(from: dot, to: trimmed.endIndex) <= 6 {
            trimmed = String(trimmed[..<dot])
        }
        return trimmed
    }

    /// Remembers what loaded lyrics say about a song, so a song with swears in
    /// LRCLIB lyrics (no sidecar on the server) is still caught.
    static func noteLyrics(_ document: LyricsDocument, songId: String) {
        let text = document.lines.map(\.text).joined(separator: "\n")
        guard text.count > 40 else { return }
        let explicit = containsSwear(text)
        lock.lock()
        if explicit {
            learnedIDs.insert(songId)
            learnedClean.remove(songId)
        } else if !learnedIDs.contains(songId) {
            learnedClean.insert(songId)
        }
        lock.unlock()
    }

    /// Fetches the companion's explicit list at most once an hour while
    /// Clean mode is on. `force` ignores the hourly limit.
    static func refreshIfNeeded(_ client: DromeWishlistClient?, force: Bool = false) {
        guard level != .off, let client else { return }
        lock.lock()
        if !force, let last = lastRefresh, Date().timeIntervalSince(last) < refreshInterval {
            lock.unlock()
            return
        }
        lastRefresh = Date()
        lock.unlock()
        Task.detached(priority: .utility) {
            guard let paths = try? await client.explicitSongPaths() else {
                clearLastRefresh()
                return
            }
            store(paths: paths)
        }
    }

    private static func clearLastRefresh() {
        lock.lock(); lastRefresh = nil; lock.unlock()
    }

    static func store(paths: [String]) {
        let set = Set(paths.map(pathKey))
        lock.lock()
        explicitPaths = set
        loadedDisk = true
        lock.unlock()
        if let data = try? JSONEncoder().encode(Array(set).sorted()) {
            try? data.write(to: diskURL, options: .atomic)
        }
    }

    private static var diskURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("clean-mode-explicit.json")
    }

    private static func ensureDiskLoaded() {
        lock.lock()
        if loadedDisk { lock.unlock(); return }
        loadedDisk = true
        lock.unlock()
        guard let data = try? Data(contentsOf: diskURL),
              let paths = try? JSONDecoder().decode([String].self, from: data) else { return }
        lock.lock()
        explicitPaths.formUnion(paths)
        lock.unlock()
    }

    // MARK: - Hiding words

    /// Words a radio edit bleeps. "damn" and "hell" stay. Keep in step with
    /// `swearAlternation` in server/lyrics_explicit.go.
    static let swearPattern =
        "(?:mother)?f+u+c+k\\w*|f+u+k+(?:in|ing|er|ers)?|bull?shit\\w*|shit\\w*|bitch\\w*|"
        + "nigg(?:a|as|az|er|ers)|puss(?:y|ies)|dick(?:s|head|heads)?|cocks?|cunts?|"
        + "ass(?:hole|holes|es)?|(?:dumb|jack|bad|smart)ass(?:es)?|whores?|hoes?|sluts?|"
        + "god ?damn\\w*|faggots?|tits|titties"

    private static let swearRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "\\b(?:\(swearPattern))\\b", options: [.caseInsensitive])

    static func containsSwear(_ text: String) -> Bool {
        guard let swearRegex else { return false }
        return swearRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Replaces every letter of each swear word with "*" ("fucking" → "*******"),
    /// keeping spaces, apostrophes and punctuation so word timing lines up.
    static func mask(_ text: String) -> String {
        guard let swearRegex else { return text }
        let ns = text as NSString
        let matches = swearRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        let out = NSMutableString(string: text)
        for match in matches.reversed() {
            let word = ns.substring(with: match.range)
            let stars = String(word.map { $0.isLetter ? "*" : $0 })
            out.replaceCharacters(in: match.range, with: stars)
        }
        return out as String
    }

    /// The document with swear words hidden in every line and word.
    static func masked(_ document: LyricsDocument) -> LyricsDocument {
        var copy = document
        copy.lines = document.lines.map { line in
            var line = line
            line.text = mask(line.text)
            line.words = line.words.map { word in
                var word = word
                word.text = mask(word.text)
                return word
            }
            return line
        }
        return copy
    }
}
