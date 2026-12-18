import Foundation

/// Minimal client for the public LRCLIB API (https://lrclib.net), used as the
/// fallback source for synced lyrics when Navidrome has none.
struct LRCLIBClient {
    /// Refuse synced hits whose duration differs from the library file by more
    /// than this — radio edits vs album cuts (e.g. BDKMV 214s vs 311s).
    static let maxDurationDeltaSec: Double = 3.0

    struct Result: Decodable, Equatable {
        var id: Int?
        var trackName: String?
        var artistName: String?
        var albumName: String?
        var duration: Double?
        var instrumental: Bool?
        /// Site badge "Word Synced" — word timings live in `lyricsfile`, not
        /// Enhanced LRC inside `syncedLyrics` (that field stays line-only).
        var hasWordSync: Bool?
        var plainLyrics: String?
        var syncedLyrics: String?
        var lyricsfile: String?
    }

    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    /// Exact match by artist/title/duration (`/api/get`); falls back to a scored
    /// `/api/search` ranked by duration closeness. Never “first result wins”.
    func lyrics(artist: String, title: String, album: String?, duration: Int?) async throws -> Result? {
        var candidates: [Result] = []

        // Prefer /api/get with duration (±~2s LRCLIB tolerance on their side).
        if let exact = try? await get(artist: artist, title: title, album: album, duration: duration),
           hasUsableLyrics(exact),
           identityMatches(requestedTitle: title, requestedArtist: artist, result: exact) {
            candidates.append(exact)
        }

        if let searched = try? await searchAll(artist: artist, title: title) {
            candidates.append(contentsOf: searched.filter {
                identityMatches(requestedTitle: title, requestedArtist: artist, result: $0)
                    && hasUsableLyrics($0)
            })
        }

        guard var best = Self.pickBest(from: candidates, album: album, duration: duration) else {
            return nil
        }
        // Surface Word Synced lyricsfile as Enhanced LRC so LRCParser lights
        // words; syncedLyrics alone is line karaoke even when hasWordSync.
        if let enhanced = Self.effectiveSyncedLyrics(best) {
            best.syncedLyrics = enhanced
        }
        return best
    }

    private func hasUsableLyrics(_ result: Result) -> Bool {
        if result.syncedLyrics?.isEmpty == false { return true }
        if result.plainLyrics?.isEmpty == false { return true }
        if result.lyricsfile?.isEmpty == false { return true }
        return false
    }

    private func get(artist: String, title: String, album: String?, duration: Int?) async throws -> Result? {
        var components = URLComponents(string: "https://lrclib.net/api/get")!
        var items = [
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "track_name", value: title),
        ]
        if let album, !album.isEmpty {
            items.append(URLQueryItem(name: "album_name", value: album))
        }
        if let duration {
            items.append(URLQueryItem(name: "duration", value: String(duration)))
        }
        components.queryItems = items
        let (data, response) = try await session.data(from: components.url!)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        return try JSONDecoder().decode(Result.self, from: data)
    }

    private func searchAll(artist: String, title: String) async throws -> [Result] {
        var components = URLComponents(string: "https://lrclib.net/api/search")!
        components.queryItems = [
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "track_name", value: title),
        ]
        let (data, response) = try await session.data(from: components.url!)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return [] }
        return try JSONDecoder().decode([Result].self, from: data)
    }

    /// Prefer synced + closest duration + album match. Hard-reject synced hits
    /// whose duration differs from the track by more than `maxDurationDeltaSec`.
    static func pickBest(from results: [Result], album: String?, duration: Int?) -> Result? {
        guard !results.isEmpty else { return nil }

        // De-dupe by id / content fingerprint.
        var seen = Set<String>()
        let unique = results.filter { result in
            let key = result.id.map(String.init)
                ?? "\(result.trackName ?? "")|\(result.artistName ?? "")|\(result.duration ?? 0)|\(result.syncedLyrics?.count ?? 0)|\(result.lyricsfile?.count ?? 0)"
            return seen.insert(key).inserted
        }

        // Clean-edit uploads ("selfish as -,", "f**k") lose to ones with the
        // real words; one stray dash isn't censoring.
        func masks(_ result: Result) -> Int {
            Self.maskCount(Self.effectiveSyncedLyrics(result) ?? result.plainLyrics ?? "")
        }
        let minMasks = unique
            .filter { Self.effectiveSyncedLyrics($0)?.isEmpty == false }
            .map(masks)
            .min() ?? 0
        func censored(_ result: Result, comparedTo base: Int) -> Bool {
            masks(result) - base >= 2
        }

        func score(_ result: Result) -> Double {
            var s = 0.0
            if censored(result, comparedTo: minMasks) {
                s -= 150 + 20 * Double(masks(result) - minMasks)
            }
            let synced = Self.effectiveSyncedLyrics(result)
            let word = synced.map(Self.hasWordSync) ?? false
            if let synced, !synced.isEmpty {
                // Enhanced LRC / lyricsfile word stamps beat line-only karaoke.
                s += word ? 140 : 100
            } else if result.plainLyrics?.isEmpty == false {
                s += 10
            }

            if let duration, let remote = result.duration, remote > 0 {
                let delta = abs(remote - Double(duration))
                // Tight ±2s preferred; >3s is a different cut.
                if delta <= 1.0 { s += 80 }
                else if delta <= 2.0 { s += 55 }
                else if delta <= maxDurationDeltaSec { s += 20 }
                else { s -= 200 }
                s -= delta * 4
                // Duration-OK word-sync beats duration-OK line-only (Adele 7137504 vs 15850).
                if delta <= maxDurationDeltaSec, word { s += 50 }
            }

            if let album, !album.isEmpty,
               titlesMatch(album, result.albumName ?? "") {
                s += 12
            }

            if result.instrumental == true { s -= 20 }
            return s
        }

        let ranked = unique.sorted { score($0) > score($1) }
        guard var best = ranked.first else { return nil }

        // Prefer duration-matched word-sync over duration-matched line-only GET.
        if let duration,
           let synced = Self.effectiveSyncedLyrics(best),
           !Self.hasWordSync(synced),
           let wordOk = ranked.first(where: {
               guard let s = Self.effectiveSyncedLyrics($0), Self.hasWordSync(s) else { return false }
               // Real words beat word timing.
               if censored($0, comparedTo: masks(best)) { return false }
               return abs(($0.duration ?? 0) - Double(duration)) <= maxDurationDeltaSec
           }) {
            best = wordOk
        }

        // Prefer a closer synced hit whenever the winner’s duration is soft —
        // never borrow word stamps from a different-duration edit when a
        // duration-matched cut (even line-only) exists.
        if let duration,
           let remote = best.duration,
           abs(remote - Double(duration)) > maxDurationDeltaSec,
           let closer = ranked.first(where: {
               Self.effectiveSyncedLyrics($0)?.isEmpty == false
                   && abs(($0.duration ?? 0) - Double(duration)) <= maxDurationDeltaSec
           }) {
            return closer
        }
        // Refuse synced lyrics for a clearly different cut — constant wrong
        // timing is worse than “no synced lyrics”.
        if let duration,
           let remote = best.duration,
           Self.effectiveSyncedLyrics(best)?.isEmpty == false,
           abs(remote - Double(duration)) > maxDurationDeltaSec {
            if let plain = ranked.first(where: {
                $0.plainLyrics?.isEmpty == false
                    && Self.effectiveSyncedLyrics($0) == nil
            }) {
                return plain
            }
            return nil
        }
        return best
    }

    /// Masked words in clean-edit uploads: a lone dash where a swear was
    /// ("selfish as -, that's") or a starred word ("f**k"). Mirrors
    /// server/lyrics_censor.go.
    static func maskCount(_ lyrics: String) -> Int {
        var count = 0
        for rawLine in lyrics.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            if line.range(of: #"^\[[a-z#-]+:.*\]$"#, options: .regularExpression) != nil { continue }
            let text = line.replacingOccurrences(
                of: #"\[[0-9:.]+\]|<[0-9:.]+>"#, with: " ", options: .regularExpression
            )
            for token in text.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
                let tok = String(token)
                let bare = tok.trimmingCharacters(in: CharacterSet(charactersIn: ",.!?;:)"))
                if !bare.isEmpty, bare.allSatisfy({ $0 == "-" }) {
                    count += 1
                } else if tok.range(
                    of: #"^(?:[A-Za-z]*\*+[A-Za-z]+|[A-Za-z]+\*{2,}|\*{3,})"#,
                    options: .regularExpression
                ) != nil {
                    count += 1
                }
            }
        }
        return count
    }

    /// Sidecar / offline LRC stamped with `[drome-lrclib-duration:…]`.
    static func parseProvenanceDurationSec(_ raw: String) -> Double? {
        guard let match = raw.range(
            of: #"\[drome-lrclib-duration:([0-9]+(?:\.[0-9]+)?)\]"#,
            options: [.regularExpression, .caseInsensitive]
        ) else { return nil }
        let tag = String(raw[match])
        let num = tag
            .replacingOccurrences(of: "[", with: "")
            .replacingOccurrences(of: "]", with: "")
            .split(separator: ":").last
            .map(String.init)
        return num.flatMap(Double.init)
    }

    static func parseProvenanceId(_ raw: String) -> Int? {
        guard let match = raw.range(
            of: #"\[drome-lrclib-id:(\d+)\]"#,
            options: [.regularExpression, .caseInsensitive]
        ) else { return nil }
        let tag = String(raw[match])
        let num = tag
            .replacingOccurrences(of: "[", with: "")
            .replacingOccurrences(of: "]", with: "")
            .split(separator: ":").last
            .map(String.init)
        return num.flatMap(Int.init)
    }

    /// True when stamped source duration is within tolerance of the track.
    /// Legacy unstamped synced lyrics are invalidated so a duration-aware
    /// refetch can restamp them (the old 45s last-stamp heuristic kept wrong cuts).
    static func provenanceDurationMatchesTrack(_ raw: String, trackDurationSec: Int?) -> Bool {
        guard let track = trackDurationSec, track > 0 else { return true }
        if let src = parseProvenanceDurationSec(raw) {
            return abs(src - Double(track)) <= maxDurationDeltaSec
        }
        return false
    }

    private func identityMatches(requestedTitle: String, requestedArtist: String, result: Result) -> Bool {
        Self.titlesMatch(requestedTitle, result.trackName ?? "")
            && (requestedArtist.isEmpty || Self.titlesMatch(requestedArtist, result.artistName ?? ""))
    }

    /// Identity compare: ignore case / diacritics / punctuation. Require near-
    /// equal length so short titles don’t match longer remixes via `contains`.
    static func titlesMatch(_ a: String, _ b: String) -> Bool {
        let na = normalize(a)
        let nb = normalize(b)
        guard !na.isEmpty, !nb.isEmpty else { return false }
        if na == nb { return true }
        let shorter = na.count <= nb.count ? na : nb
        let longer = na.count <= nb.count ? nb : na
        // Allow small suffix/prefix noise ("remastered") but not "love" ⊂ "lovelyday".
        guard shorter.count >= 5 else {
            return longer == shorter || longer.hasPrefix(shorter) || longer.hasSuffix(shorter)
        }
        guard longer.contains(shorter) else { return false }
        return Double(shorter.count) / Double(longer.count) >= 0.72
    }

    private static func normalize(_ raw: String) -> String {
        raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }

    /// Enhanced LRC uses `<mm:ss.xx>` (or ms) stamps before each word.
    static func hasWordSync(_ lrc: String) -> Bool {
        lrc.range(of: #"<\d{1,2}:\d{1,2}(?:[.:]\d{1,3})?>"#, options: .regularExpression) != nil
    }

    /// Prefer Word Synced `lyricsfile` YAML converted to Enhanced LRC; else
    /// line-level `syncedLyrics`.
    static func effectiveSyncedLyrics(_ result: Result) -> String? {
        if result.hasWordSync == true || !(result.lyricsfile?.isEmpty ?? true) {
            if let enhanced = lyricsFileToEnhancedLRC(result.lyricsfile ?? ""), !enhanced.isEmpty {
                return enhanced
            }
        }
        if let synced = result.syncedLyrics, !synced.isEmpty {
            return synced
        }
        return nil
    }

    /// Convert LRCLIB lyricsfile YAML into Enhanced LRC for `LRCParser`.
    static func lyricsFileToEnhancedLRC(_ raw: String) -> String? {
        let lines = parseLyricsFile(raw)
        guard !lines.isEmpty else { return nil }
        var out = ""
        var wordCount = 0
        for line in lines {
            if line.words.isEmpty {
                out += "[\(formatLRCStamp(line.startMs))] \(line.text.trimmingCharacters(in: .whitespaces))\n"
                continue
            }
            out += "[\(formatLRCStamp(line.startMs))]"
            for word in line.words where !word.text.isEmpty {
                wordCount += 1
                out += " <\(formatLRCStamp(word.startMs))>\(word.text)"
            }
            out += "\n"
        }
        return wordCount == 0 ? nil : out
    }

    private struct LyricsFileWord {
        var text: String
        var startMs: Int
    }

    private struct LyricsFileLine {
        var text: String
        var startMs: Int
        var words: [LyricsFileWord]
    }

    private static func parseLyricsFile(_ raw: String) -> [LyricsFileLine] {
        var out: [LyricsFileLine] = []
        var inWords = false

        for rawLine in raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let indent = leadingSpaces(rawLine)

            if trimmed.hasPrefix("- text:") {
                let val = yamlScalar(String(trimmed.dropFirst("- text:".count)))
                if indent == 0 {
                    out.append(LyricsFileLine(text: val, startMs: 0, words: []))
                    inWords = false
                } else if inWords, !out.isEmpty {
                    out[out.count - 1].words.append(LyricsFileWord(text: val, startMs: 0))
                }
            } else if trimmed.hasPrefix("start_ms:") {
                guard let ms = yamlInt(String(trimmed.dropFirst("start_ms:".count))), !out.isEmpty else {
                    continue
                }
                if inWords, indent >= 4, !out[out.count - 1].words.isEmpty {
                    out[out.count - 1].words[out[out.count - 1].words.count - 1].startMs = ms
                } else {
                    out[out.count - 1].startMs = ms
                }
            } else if trimmed == "words:" || trimmed.hasPrefix("words:") {
                if !out.isEmpty { inWords = true }
            }
        }
        return out
    }

    private static func leadingSpaces(_ s: String) -> Int {
        var n = 0
        for ch in s {
            if ch == " " { n += 1; continue }
            if ch == "\t" { n += 2; continue }
            break
        }
        return n
    }

    private static func yamlScalar(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if s.isEmpty || s == "null" || s == "~" { return "" }
        if s.count >= 2, s.first == "'", s.last == "'" {
            let inner = String(s.dropFirst().dropLast())
            return inner.replacingOccurrences(of: "''", with: "'")
        }
        if s.count >= 2, s.first == "\"", s.last == "\"" {
            var inner = String(s.dropFirst().dropLast())
            inner = inner.replacingOccurrences(of: "\\\"", with: "\"")
            inner = inner.replacingOccurrences(of: "\\\\", with: "\\")
            return inner
        }
        return s
    }

    private static func yamlInt(_ raw: String) -> Int? {
        var s = raw.trimmingCharacters(in: .whitespaces)
        if let idx = s.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "#" }) {
            s = String(s[..<idx])
        }
        return Int(s)
    }

    /// Full millisecond precision — matches the companion sidecar writer.
    private static func formatLRCStamp(_ ms: Int) -> String {
        let clamped = max(0, ms)
        let m = clamped / 60_000
        let s = (clamped % 60_000) / 1_000
        let frac = clamped % 1_000
        return String(format: "%02d:%02d.%03d", m, s, frac)
    }
}
