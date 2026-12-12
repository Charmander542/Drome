import Foundation

/// Matching for "Identify Song": find the song Shazam heard in the library
/// or on Spotify, and read songs out of Shazam share links. Pure Foundation
/// so `ios/scripts/run-song-identify-tests.sh` compiles it with
/// AlbumCompletion.swift.
enum SongIdentifyMatching {
    /// A library song or Spotify track to compare against.
    struct Candidate: Equatable {
        var id: String
        var title: String
        var artist: String
        var isrc: [String] = []

        init(id: String, title: String, artist: String, isrc: [String] = []) {
            self.id = id
            self.title = title
            self.artist = artist
            self.isrc = isrc
        }
    }

    // MARK: - Search queries

    /// Title without "(feat. …)", "[Remastered]", " - Radio Edit" and the
    /// like, which library tags rarely spell the same way.
    static func searchTitle(_ title: String) -> String {
        var t = title
        for pattern in [#"\s*[\(\[][^\)\]]*[\)\]]"#, #"\s+[-–—]\s+.*$"#, #"\s+(feat\.?|ft\.?|featuring)\s.*$"#] {
            t = t.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? title.trimmingCharacters(in: .whitespacesAndNewlines) : t
    }

    /// The first credited artist ("A & B", "A feat. B", "A, B" → "A").
    static func leadArtist(_ artist: String) -> String {
        artistParts(artist).first ?? artist.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Library searches, most specific first.
    static func libraryQueries(title: String, artist: String) -> [String] {
        let t = searchTitle(title)
        let a = leadArtist(artist)
        return unique([a.isEmpty ? t : "\(t) \(a)", t])
    }

    /// Spotify track searches: exact recording id first, then fielded words.
    static func spotifyQueries(title: String, artist: String, isrc: String?) -> [String] {
        var out: [String] = []
        if let isrc = isrc?.trimmingCharacters(in: .whitespacesAndNewlines), !isrc.isEmpty {
            out.append("isrc:\(isrc)")
        }
        let t = searchTitle(title)
        let a = leadArtist(artist)
        out.append(a.isEmpty ? "track:\"\(t)\"" : "track:\"\(t)\" artist:\"\(a)\"")
        out.append([t, a].filter { !$0.isEmpty }.joined(separator: " "))
        return unique(out)
    }

    // MARK: - Matching

    /// The candidate that is this song: same ISRC, or the same title by an
    /// overlapping artist ("Blinding Lights" by "The Weeknd" ==
    /// "Blinding Lights (Remastered)" by "The Weeknd; Daft Punk").
    static func bestMatch(_ candidates: [Candidate], title: String, artist: String, isrc: String?) -> Candidate? {
        let wantISRC = isrc?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        if !wantISRC.isEmpty,
           let hit = candidates.first(where: { $0.isrc.contains { $0.uppercased() == wantISRC } }) {
            return hit
        }
        let wantTitle = AlbumCompletion.normalizeTitle(title)
        let wantShort = AlbumCompletion.normalizeTitle(searchTitle(title))
        guard !wantTitle.isEmpty else { return nil }
        let byArtist = candidates.filter { artistsOverlap($0.artist, artist) }
        if let exact = byArtist.first(where: { AlbumCompletion.normalizeTitle($0.title) == wantTitle }) {
            return exact
        }
        if let loose = byArtist.first(where: {
            let have = AlbumCompletion.normalizeTitle(searchTitle($0.title))
            return !have.isEmpty && have == wantShort
        }) {
            return loose
        }
        return nil
    }

    /// Any credited artist on one side is credited on the other.
    static func artistsOverlap(_ a: String, _ b: String) -> Bool {
        let left = Set(artistParts(a).map(AlbumCompletion.normalizeArtist).filter { !$0.isEmpty })
        let right = Set(artistParts(b).map(AlbumCompletion.normalizeArtist).filter { !$0.isEmpty })
        if left.isEmpty || right.isEmpty { return left.isEmpty && right.isEmpty }
        if !left.isDisjoint(with: right) { return true }
        let fullA = AlbumCompletion.normalizeArtist(a)
        let fullB = AlbumCompletion.normalizeArtist(b)
        return fullA == fullB || (!fullA.isEmpty && !fullB.isEmpty && (fullA.contains(fullB) || fullB.contains(fullA)))
    }

    /// "A & B feat. C" / "A, B" / "A; B" / "A x B" → ["A", "B", "C"].
    static func artistParts(_ artist: String) -> [String] {
        let separators = #"\s*(?:,|;|/|&|\+|\s+x\s+|\s+and\s+|\s+with\s+|\s+feat\.?\s+|\s+ft\.?\s+|\s+featuring\s+|\s+vs\.?\s+)\s*"#
        return artist
            .replacingOccurrences(of: separators, with: "\u{1}", options: [.regularExpression, .caseInsensitive])
            .split(separator: "\u{1}")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    // MARK: - Shazam share links

    /// The first shazam.com link in shared text.
    static func shazamLink(in text: String) -> URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        let matches = detector.matches(in: text, range: NSRange(text.startIndex..., in: text))
        return matches.compactMap(\.url).first { isShazam($0) }
    }

    static func isShazam(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return host == "shazam.com" || host.hasSuffix(".shazam.com") || host == "shz.am"
    }

    /// "…/track/20066955/…" → "20066955". (Newer "/song/{id}/" links carry
    /// an Apple Music id, which Shazam's lookup doesn't take.)
    static func shazamTrackID(from url: URL) -> String? {
        let parts = url.path.split(separator: "/").map(String.init)
        guard let index = parts.firstIndex(where: { $0.lowercased() == "track" }),
              parts.indices.contains(index + 1) else { return nil }
        let id = parts[index + 1]
        return id.allSatisfy(\.isNumber) && !id.isEmpty ? id : nil
    }

    /// Shazam's share text: "I used Shazam to discover Blinding Lights by
    /// The Weeknd. https://…" → ("Blinding Lights", "The Weeknd").
    static func sharedSong(in text: String) -> (title: String, artist: String)? {
        let pattern = #"discover\s+(.+?)\s+by\s+(.+?)\.?\s*(?:https?://|$)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let t = Range(match.range(at: 1), in: text),
              let a = Range(match.range(at: 2), in: text) else { return nil }
        let title = String(text[t]).trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = String(text[a]).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: ".")))
        guard !title.isEmpty, !artist.isEmpty else { return nil }
        return (title, artist)
    }

    /// A Shazam song page title: "Blinding Lights - The Weeknd: Song Lyrics,
    /// Music Videos & Concerts" or "Blinding Lights by The Weeknd - Shazam".
    static func songFromPageTitle(_ raw: String) -> (title: String, artist: String)? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [#":\s*Song Lyrics.*$"#, #"\s*[-|–]\s*Shazam\s*$"#, #"\s*\|\s*Shazam.*$"#] {
            s = s.replacingOccurrences(of: suffix, with: "", options: [.regularExpression, .caseInsensitive])
        }
        for separator in [" by ", " - ", " – "] {
            if let range = s.range(of: separator, options: .backwards) {
                let title = String(s[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                let artist = String(s[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !title.isEmpty, !artist.isEmpty { return (title, artist) }
            }
        }
        return nil
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }
}
