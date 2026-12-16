import Foundation

/// Typo-tolerant matching for searching downloads offline (song title,
/// artist, album; book title and author; episode and show). Pure, so the
/// swiftc test runner checks the same file the app ships.
enum DownloadSearch {
    /// One searchable field, tokenized once so typing only scores.
    struct Field: Sendable {
        var tokens: [String]
        /// Folded text without spaces, so "acdc" finds "AC/DC".
        var squashed: String
        /// How much a hit here counts for ranking (title above album).
        var weight: Double

        init(_ text: String?, weight: Double = 1) {
            tokens = LyricsFuzzySearch.tokens(from: text ?? "")
            squashed = tokens.joined()
            self.weight = weight
        }
    }

    struct Entry<ID: Hashable & Sendable>: Sendable {
        var id: ID
        var fields: [Field]

        init(id: ID, fields: [Field]) {
            self.id = id
            self.fields = fields
        }
    }

    struct Query: Sendable {
        var tokens: [String]
        var squashed: String

        init(_ raw: String) {
            tokens = LyricsFuzzySearch.tokens(from: raw)
            squashed = tokens.joined()
        }

        var isEmpty: Bool { tokens.isEmpty }
    }

    /// Weakest per-word match that still counts (one typo in a long word).
    static let minimumSimilarity = 0.55

    /// 0 when it doesn't match; higher ranks first.
    static func score(_ query: Query, _ fields: [Field]) -> Double {
        guard !query.isEmpty else { return 0 }
        var total = 0.0
        var counted = 0
        var misses = 0
        let contentWords = query.tokens.filter { !LyricsFuzzySearch.fillerTokens.contains($0) }.count
        for (index, word) in query.tokens.enumerated() {
            // The word still being typed may be a short prefix ("be" → Beatles).
            let typing = index == query.tokens.count - 1
            var bestRaw = 0.0
            var bestWeighted = 0.0
            for field in fields {
                for token in field.tokens {
                    var similarity = LyricsFuzzySearch.tokenSimilarity(word, token)
                    if similarity == 0, typing, token.hasPrefix(word) {
                        similarity = 0.8
                    }
                    bestRaw = max(bestRaw, similarity)
                    bestWeighted = max(bestWeighted, similarity * field.weight)
                }
            }
            if bestRaw < minimumSimilarity {
                // A stray "the" / "of" shouldn't sink an otherwise good hit.
                if query.tokens.count > 1, LyricsFuzzySearch.fillerTokens.contains(word) { continue }
                // One badly misspelled word in a longer query ("project hale
                // mary") still finds it when the rest lands.
                if contentWords >= 3, misses == 0 {
                    misses += 1
                    continue
                }
                return squashedScore(query, fields)
            }
            total += bestWeighted
            counted += 1
        }
        guard counted > 0 else { return squashedScore(query, fields) }
        // A missed word counts as zero, so full matches still rank above it.
        var score = total / Double(counted + misses)
        // The whole query as written inside one field beats loose word hits.
        if query.squashed.count >= 2,
           let field = fields.first(where: { $0.squashed.contains(query.squashed) }) {
            score += 0.3 * field.weight
        }
        return score
    }

    /// "acdc" ↔ "AC/DC", "ledzep" ↔ "Led Zeppelin".
    private static func squashedScore(_ query: Query, _ fields: [Field]) -> Double {
        guard query.squashed.count >= 3 else { return 0 }
        var best = 0.0
        for field in fields where field.squashed.contains(query.squashed) {
            best = max(best, 0.9 * field.weight)
        }
        return best
    }

    /// Matching ids, best first; ties keep the incoming order.
    static func rank<ID>(_ entries: [Entry<ID>], query raw: String) -> [ID] {
        let query = Query(raw)
        guard !query.isEmpty else { return entries.map(\.id) }
        var scored: [(id: ID, score: Double, order: Int)] = []
        for (order, entry) in entries.enumerated() {
            let value = score(query, entry.fields)
            if value > 0 { scored.append((entry.id, value, order)) }
        }
        scored.sort { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
        return scored.map(\.id)
    }
}
