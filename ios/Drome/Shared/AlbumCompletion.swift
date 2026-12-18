import Foundation

/// "Add Missing Songs to Wishlist": pick the Spotify edition of a library album and work
/// out which of its songs the library copy is missing. Pure Foundation so
/// `ios/scripts/run-album-completion-tests.sh` compiles this file directly.
enum AlbumCompletion {
    /// A song on the Navidrome album.
    struct LocalTrack: Equatable {
        var title: String
        var disc: Int?
        var track: Int?
        var durationSeconds: Int?

        init(title: String, disc: Int? = nil, track: Int? = nil, durationSeconds: Int? = nil) {
            self.title = title
            self.disc = disc
            self.track = track
            self.durationSeconds = durationSeconds
        }
    }

    /// A song on the Spotify album.
    struct RemoteTrack: Equatable, Identifiable {
        var id: String
        var url: String
        var title: String
        var disc: Int?
        var track: Int?
        var durationMs: Int?

        init(id: String, url: String = "", title: String,
             disc: Int? = nil, track: Int? = nil, durationMs: Int? = nil) {
            self.id = id
            self.url = url
            self.title = title
            self.disc = disc
            self.track = track
            self.durationMs = durationMs
        }

        var link: String {
            let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "https://open.spotify.com/track/\(id)" : trimmed
        }
    }

    /// A Spotify album search result.
    struct AlbumCandidate: Equatable, Identifiable {
        var id: String
        var title: String
        var artist: String
        var trackCount: Int?

        init(id: String, title: String, artist: String, trackCount: Int? = nil) {
            self.id = id
            self.title = title
            self.artist = artist
            self.trackCount = trackCount
        }
    }

    /// A row already on the wishlist.
    struct WishedTrack: Equatable {
        var spotifyId: String
        var title: String
        var album: String

        init(spotifyId: String, title: String, album: String) {
            self.spotifyId = spotifyId
            self.title = title
            self.album = album
        }
    }

    enum AlbumPick: Equatable {
        case match(AlbumCandidate)
        /// Too close to call — let the listener choose (best first).
        case choose([AlbumCandidate])
        case none
    }

    /// Ask before wishlisting more than this many songs at once.
    static let confirmAbove = 15

    // MARK: - Normalization

    /// Bracketed / dash suffixes that name the same recording, not a different one.
    /// "Live", "Acoustic", "Remix", "Reprise", "Demo" stay: those are other tracks.
    private static let sameRecordingNoise = try! NSRegularExpression(
        pattern: #"remaster|\bmono\b|\bstereo\b|\bexplicit\b|\bclean\b|\bbonus track\b|"#
            + #"\b(album|single|lp|original|radio) (version|edit|mix)\b|^\s*(feat|ft|featuring|with)\b"#,
        options: [.caseInsensitive])

    /// Album-title extras that mark an edition of the same album.
    private static let editionNoise = try! NSRegularExpression(
        pattern: #"remaster|\bdeluxe\b|\bexpanded\b|\banniversary\b|\bedition\b|\bexplicit\b|\bclean\b|"#
            + #"\bbonus\b|\bspecial\b|\bcollector'?s?\b|\bsuper\b|\breissue\b|\bversion\b"#,
        options: [.caseInsensitive])

    private static let bracketGroup = try! NSRegularExpression(
        pattern: #"[\(\[]([^\(\)\[\]]*)[\)\]]"#)

    private static let trailingFeat = try! NSRegularExpression(
        pattern: #"\s(feat\.?|ft\.?|featuring)\s.*$"#, options: [.caseInsensitive])

    /// Song title key: case, accents, punctuation, "feat." credits and
    /// remaster / version tags in brackets or after " - " don't matter.
    static func normalizeTitle(_ raw: String) -> String {
        tokens(stripNoise(raw, noise: sameRecordingNoise)).joined(separator: " ")
    }

    /// Album title key. `dropEdition` also removes "(Deluxe Edition)",
    /// "[2011 Remaster]" and the like, so editions compare equal.
    static func normalizeAlbumTitle(_ raw: String, dropEdition: Bool) -> String {
        let noise = dropEdition ? editionNoise : sameRecordingNoise
        return tokens(stripNoise(raw, noise: noise)).joined(separator: " ")
    }

    static func normalizeArtist(_ raw: String) -> String {
        var s = raw
        if s.lowercased().hasPrefix("the ") { s = String(s.dropFirst(4)) }
        return tokens(s).joined(separator: " ")
    }

    private static func stripNoise(_ raw: String, noise: NSRegularExpression) -> String {
        var s = raw
        // Bracketed groups, innermost first; keep ones that aren't noise.
        var kept: [String] = []
        while let match = bracketGroup.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let whole = Range(match.range, in: s),
              let inner = Range(match.range(at: 1), in: s) {
            let content = String(s[inner])
            if matches(noise, content) {
                s.replaceSubrange(whole, with: " ")
            } else {
                // Park the text so the loop moves on; restored below.
                kept.append(content)
                s.replaceSubrange(whole, with: " \u{1}\(kept.count - 1)\u{1} ")
            }
        }
        for (index, content) in kept.enumerated() {
            s = s.replacingOccurrences(of: "\u{1}\(index)\u{1}", with: content)
        }
        // " - 2011 Remaster", " – Radio Edit": drop the noisy dash suffix and anything after.
        for dash in [" - ", " – ", " — "] {
            var parts = s.components(separatedBy: dash)
            guard parts.count > 1 else { continue }
            if let cut = parts.indices.dropFirst().first(where: { matches(noise, parts[$0]) }) {
                parts = Array(parts[..<cut])
            }
            s = parts.joined(separator: " ")
        }
        s = trailingFeat.stringByReplacingMatches(
            in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        return s
    }

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func tokens(_ raw: String) -> [String] {
        let folded = raw
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .lowercased()
            .replacingOccurrences(of: "&", with: " and ")
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "’", with: "")
            .replacingOccurrences(of: "‘", with: "")
        let words = folded.unicodeScalars
            .map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(words)
            .split(separator: " ")
            .map { $0 == "pt" ? "part" : String($0) }
    }

    // MARK: - Album pick

    /// Picks the Spotify edition of a library album from search results.
    /// Exact title beats an edition ("Album" over "Album (Deluxe)"); when
    /// two editions tie on title, the listener chooses.
    static func pickAlbum(_ candidates: [AlbumCandidate], title: String, artist: String?,
                          localTrackCount: Int) -> AlbumPick {
        let wantExact = normalizeAlbumTitle(title, dropEdition: false)
        let wantBase = normalizeAlbumTitle(title, dropEdition: true)
        guard !wantBase.isEmpty || !wantExact.isEmpty else { return .none }

        struct Scored { var candidate: AlbumCandidate; var tier: Int; var score: Int }
        var scored: [Scored] = []
        var seen = Set<String>()
        for c in candidates {
            let exact = normalizeAlbumTitle(c.title, dropEdition: false)
            let base = normalizeAlbumTitle(c.title, dropEdition: true)
            let tier: Int
            if !wantExact.isEmpty, exact == wantExact {
                tier = 3
            } else if !wantBase.isEmpty, base == wantBase {
                tier = 2
            } else {
                continue
            }
            guard artistMatches(c.artist, want: artist) else { continue }
            // Same edition listed twice (explicit / clean, markets): keep the first.
            let key = "\(exact)|\(normalizeArtist(c.artist))|\(c.trackCount ?? -1)"
            guard seen.insert(key).inserted else { continue }
            var countScore = 0
            if let n = c.trackCount, localTrackCount > 0 {
                if n == localTrackCount { countScore = 2 } else if n > localTrackCount { countScore = 1 } else { countScore = -1 }
            }
            scored.append(Scored(candidate: c, tier: tier, score: tier * 10 + countScore))
        }
        guard !scored.isEmpty else { return .none }
        // Stable: Spotify's relevance order breaks ties.
        let ranked = scored.enumerated()
            .sorted { $0.element.score != $1.element.score ? $0.element.score > $1.element.score : $0.offset < $1.offset }
            .map(\.element)
        let top = ranked[0]
        let rivals = ranked.dropFirst().filter { $0.tier == top.tier }
        if rivals.isEmpty { return .match(top.candidate) }
        return .choose(Array(([top] + rivals).prefix(4).map(\.candidate)))
    }

    private static func artistMatches(_ candidate: String, want: String?) -> Bool {
        let wanted = normalizeArtist(want ?? "")
        if wanted.isEmpty || wanted == "various artists" || wanted == "various" { return true }
        let full = normalizeArtist(candidate)
        if full.isEmpty { return false }
        if full == wanted || full.contains(wanted) || wanted.contains(full) { return true }
        // "Artist A, Artist B" from Spotify vs "Artist A & Artist B" in tags.
        let names = candidate.components(separatedBy: ",").map(normalizeArtist).filter { !$0.isEmpty }
        return names.contains { wanted.contains($0) || $0.contains(wanted) }
    }

    // MARK: - Missing tracks

    /// Spotify album tracks with no counterpart in the library copy, in album order.
    /// Matching, each library song used once:
    /// 1. same normalized title (same disc+track paired first among repeats);
    /// 2. when both lists are the same length, the same position in album
    ///    order (durations within 10 s when both known) — catches retitled tags;
    /// 3. one title starting the other ("Breathe" / "Breathe (In the Air)")
    ///    backed by the same disc+track or a duration within 3 s.
    static func missingTracks(local: [LocalTrack], remote: [RemoteTrack]) -> [RemoteTrack] {
        guard !remote.isEmpty else { return [] }
        guard !local.isEmpty else { return remote }
        let localKeys = local.map { normalizeTitle($0.title) }
        let remoteKeys = remote.map { normalizeTitle($0.title) }
        var localUsed = Array(repeating: false, count: local.count)
        var remoteMatched = Array(repeating: false, count: remote.count)

        func samePosition(_ l: LocalTrack, _ r: RemoteTrack) -> Bool {
            guard let lt = l.track, let rt = r.track, lt > 0, rt > 0 else { return false }
            return lt == rt && disc(l.disc) == disc(r.disc)
        }
        func durationGap(_ l: LocalTrack, _ r: RemoteTrack) -> Int? {
            guard let ls = l.durationSeconds, let rms = r.durationMs, ls > 0, rms > 0 else { return nil }
            return abs(ls - Int((Double(rms) / 1000).rounded()))
        }

        // 1. Exact titles — same disc+track first, so a title repeated on two
        //    discs pairs with the right copy before any title-only match.
        for requireSlot in [true, false] {
            for (ri, r) in remote.enumerated() where !remoteMatched[ri] && !remoteKeys[ri].isEmpty {
                let pick = local.indices.first { li in
                    !localUsed[li] && localKeys[li] == remoteKeys[ri]
                        && (!requireSlot || samePosition(local[li], r))
                }
                guard let pick else { continue }
                localUsed[pick] = true
                remoteMatched[ri] = true
            }
        }

        // 2. Same slot when the counts line up.
        if local.count == remote.count {
            let localOrder = albumOrder(local.map { ($0.disc, $0.track) })
            let remoteOrder = albumOrder(remote.map { ($0.disc, $0.track) })
            for slot in 0..<remote.count {
                let ri = remoteOrder[slot], li = localOrder[slot]
                guard !remoteMatched[ri], !localUsed[li] else { continue }
                if let gap = durationGap(local[li], remote[ri]), gap > 10 { continue }
                localUsed[li] = true
                remoteMatched[ri] = true
            }
        }

        // 3. Prefix titles with position or duration evidence.
        for (ri, r) in remote.enumerated() where !remoteMatched[ri] && !remoteKeys[ri].isEmpty {
            let pick = local.indices.first { li in
                guard !localUsed[li], !localKeys[li].isEmpty else { return false }
                guard wordPrefix(localKeys[li], remoteKeys[ri]) || wordPrefix(remoteKeys[ri], localKeys[li]) else {
                    return false
                }
                if samePosition(local[li], r) { return true }
                if let gap = durationGap(local[li], r) { return gap <= 3 }
                return false
            }
            if let pick {
                localUsed[pick] = true
                remoteMatched[ri] = true
            }
        }

        return remote.indices.filter { !remoteMatched[$0] }.map { remote[$0] }
    }

    /// Drops songs already on the wishlist (same Spotify id, or same title on this album).
    static func withoutWished(_ missing: [RemoteTrack], wished: [WishedTrack], albumTitle: String) -> [RemoteTrack] {
        guard !wished.isEmpty else { return missing }
        let ids = Set(wished.map(\.spotifyId).filter { !$0.isEmpty })
        let album = normalizeAlbumTitle(albumTitle, dropEdition: true)
        let titlesOnAlbum = Set(wished
            .filter { !album.isEmpty && normalizeAlbumTitle($0.album, dropEdition: true) == album }
            .map { normalizeTitle($0.title) })
        return missing.filter { track in
            !ids.contains(track.id) && !titlesOnAlbum.contains(normalizeTitle(track.title))
        }
    }

    static func resultMessage(added: Int, alreadyWished: Int) -> String {
        if added == 0 {
            return alreadyWished > 0
                ? "The songs you're missing are already on your wishlist."
                : "You already have every song on this album."
        }
        let songs = added == 1 ? "1 song" : "\(added) songs"
        return "Added \(songs) to your wishlist."
    }

    private static func disc(_ value: Int?) -> Int {
        guard let value, value > 0 else { return 1 }
        return value
    }

    /// Indices sorted by disc, then track number, then original order.
    private static func albumOrder(_ positions: [(disc: Int?, track: Int?)]) -> [Int] {
        positions.indices.sorted { a, b in
            let da = disc(positions[a].disc), db = disc(positions[b].disc)
            if da != db { return da < db }
            let ta = positions[a].track ?? Int.max, tb = positions[b].track ?? Int.max
            if ta != tb { return ta < tb }
            return a < b
        }
    }

    /// `short` is the first whole words of `long` (and actually shorter).
    private static func wordPrefix(_ short: String, _ long: String) -> Bool {
        short.count < long.count && long.hasPrefix(short + " ")
    }
}
