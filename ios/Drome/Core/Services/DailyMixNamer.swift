import Foundation

/// Names a Daily Mix after what's in it ("Mostly Kendrick Lamar and late-2010s rap").
/// Pure and deterministic: the same songs always produce the same name.
enum DailyMixNamer {
    struct Track {
        var artist: String?
        /// Already normalized by the caller (GenreNormalizer); may be raw junk.
        var genre: String?
        var year: Int?
    }

    struct Name: Equatable {
        /// Full name for lists, CarPlay and Now Playing.
        var title: String
        /// Short headline drawn on the cover art (the artists are listed beneath it).
        var coverTitle: String
    }

    static let maxTitleLength = 42

    /// Returns nil when the tags are too thin to say anything honest;
    /// callers fall back to "Daily Mix N".
    static func name(
        tracks: [Track],
        genreHint: String?,
        leadArtists: [String],
        currentYear: Int
    ) -> Name? {
        let artist = dominantArtists(tracks)
        let descriptor = [era(tracks, currentYear: currentYear), genre(tracks, hint: genreHint)]
            .compactMap { $0 }
            .joined(separator: " ")
        let hasDescriptor = !descriptor.isEmpty
        let lead = artist.first?.name ?? leadArtists.first.flatMap(clean)

        var candidates: [String] = []
        if let top = artist.first, top.share >= 0.4 {
            if hasDescriptor { candidates.append("Mostly \(top.name) and \(descriptor)") }
            candidates.append("Mostly \(top.name)")
        }
        if hasDescriptor {
            if let lead { candidates.append("\(capitalizedFirst(descriptor)) with \(lead)") }
            candidates.append(capitalizedFirst(descriptor))
        }
        if let lead {
            candidates.append("\(lead) and similar")
        }

        guard let title = candidates.first(where: { $0.count <= maxTitleLength }) else {
            return nil
        }
        let cover = hasDescriptor ? titleCased(descriptor) : (lead ?? title)
        return Name(title: title, coverTitle: cover)
    }

    // MARK: - Artists

    private static func dominantArtists(_ tracks: [Track]) -> [(name: String, share: Double)] {
        var counts: [String: Int] = [:]
        var display: [String: String] = [:]
        var order: [String] = []
        var total = 0
        for track in tracks {
            guard let name = track.artist.flatMap(clean) else { continue }
            let key = name.lowercased()
            if counts[key] == nil { order.append(key); display[key] = name }
            counts[key, default: 0] += 1
            total += 1
        }
        // A handful of songs can't support "Mostly X".
        guard total >= 6 else { return [] }
        return order
            .enumerated()
            .sorted { lhs, rhs in
                let l = counts[lhs.element]!, r = counts[rhs.element]!
                return l != r ? l > r : lhs.offset < rhs.offset
            }
            .map { (display[$0.element]!, Double(counts[$0.element]!) / Double(total)) }
    }

    // MARK: - Era

    /// "late-2010s", "1990s", or nil when the years are missing or spread out.
    static func era(_ tracks: [Track], currentYear: Int) -> String? {
        let years = tracks
            .compactMap(\.year)
            .filter { $0 >= 1950 && $0 <= currentYear }
            .sorted()
        guard years.count >= 5, Double(years.count) >= Double(tracks.count) * 0.5 else {
            return nil
        }
        // Ignore the outer 15% each side so one oldie doesn't erase the era.
        let trim = Int(Double(years.count) * 0.15)
        let core = Array(years[trim..<(years.count - trim)])
        guard let lo = core.first, let hi = core.last else { return nil }
        let decade = lo / 10 * 10
        guard hi / 10 * 10 == decade else { return nil }
        let a = lo % 10, b = hi % 10
        if b - a <= 4 {
            if b <= 3 { return "early-\(decade)s" }
            if a >= 6 { return "late-\(decade)s" }
            if a >= 3 && b <= 7 { return "mid-\(decade)s" }
        }
        return "\(decade)s"
    }

    // MARK: - Genre

    private static let junkGenres: Set<String> = [
        "mix", "other", "others", "unknown", "misc", "miscellaneous", "genre",
        "none", "various", "music", "default", "soundtrack",
    ]

    /// Tokens kept as written instead of lowercased mid-sentence.
    private static let properTokens: [String: String] = [
        "k-pop": "K-Pop", "j-pop": "J-Pop", "j-rock": "J-Rock", "c-pop": "C-Pop",
        "uk": "UK", "us": "US", "latin": "Latin", "christmas": "Christmas",
        "afrobeats": "Afrobeats", "brazilian": "Brazilian",
    ]

    static func genre(_ tracks: [Track], hint: String?) -> String? {
        var counts: [String: Int] = [:]
        var display: [String: String] = [:]
        var tagged = 0
        for track in tracks {
            guard let g = track.genre.flatMap(usableGenre) else { continue }
            let key = g.lowercased()
            if display[key] == nil { display[key] = g }
            counts[key, default: 0] += 1
            tagged += 1
        }
        if tagged >= 3,
           let best = counts.max(by: { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }),
           Double(best.value) >= Double(tagged) * 0.4 {
            return sentenceCase(display[best.key]!)
        }
        return hint.flatMap(usableGenre).map(sentenceCase)
    }

    private static func usableGenre(_ raw: String) -> String? {
        guard let g = clean(raw), g.count <= 24 else { return nil }
        if junkGenres.contains(g.lowercased()) { return nil }
        if g.allSatisfy({ $0.isNumber || $0.isPunctuation || $0.isWhitespace }) { return nil }
        return g
    }

    /// Lowercases for mid-sentence use, keeping acronyms (EDM, R&B) and proper nouns.
    private static func sentenceCase(_ genre: String) -> String {
        genre.split(separator: " ").map { token -> String in
            let word = String(token)
            if let proper = properTokens[word.lowercased()] { return proper }
            if word.contains("&") { return word }
            let letters = word.filter(\.isLetter)
            if letters.count >= 2, letters.count <= 4, letters == letters.uppercased() { return word }
            return word.lowercased()
        }.joined(separator: " ")
    }

    // MARK: - Text

    private static func clean(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    private static func capitalizedFirst(_ s: String) -> String {
        guard let first = s.first else { return s }
        return first.uppercased() + s.dropFirst()
    }

    private static func titleCased(_ s: String) -> String {
        s.split(separator: " ").map { capitalizedFirst(String($0)) }.joined(separator: " ")
    }
}
