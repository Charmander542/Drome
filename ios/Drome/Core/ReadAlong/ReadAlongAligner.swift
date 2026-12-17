import Foundation

// Lines a book's text up with its narration. The phone transcribes the audio
// (with a time for every word); this file finds those words in the book and
// pins each matched book word to the moment it was spoken. Unmatched words
// (misheard names, numbers, the narrator's slips) take their time from the
// matched words around them. Plain Foundation so the tests compile it with
// swiftc.

/// A word the transcriber heard, on the book's timeline.
struct SpokenWord: Equatable, Sendable {
    var text: String
    var start: TimeInterval
    var end: TimeInterval
}

/// One book word pinned to the audio.
struct ReadAlongAnchor: Equatable, Sendable {
    var word: Int
    var start: TimeInterval
    var end: TimeInterval
}

// MARK: - Index

/// The book's matching keys plus a table of every three-key run, built once
/// per text so a stretch of speech can be found anywhere in the book.
final class ReadAlongIndex: @unchecked Sendable {
    /// Vocabulary id of every key, in reading order.
    let keyIDs: [Int32]
    /// The display word each key came from.
    let keyWords: [Int32]
    /// Vocabulary: id → key and its UTF-8 bytes.
    let keyStrings: [String]
    private let keyBytes: [[UInt8]]
    private let vocabulary: [String: Int32]
    private let trigramHashes: [UInt64]
    private let trigramPositions: [Int32]

    var keyCount: Int { keyIDs.count }

    init(text: ReadAlongText) {
        var vocabulary: [String: Int32] = [:]
        var strings: [String] = []
        var ids: [Int32] = []
        var owners: [Int32] = []
        ids.reserveCapacity(text.words.count + text.words.count / 8)
        owners.reserveCapacity(text.words.count + text.words.count / 8)
        for (index, word) in text.words.enumerated() {
            for key in ReadAlongText.keys(for: word) {
                let id: Int32
                if let known = vocabulary[key] {
                    id = known
                } else {
                    id = Int32(strings.count)
                    vocabulary[key] = id
                    strings.append(key)
                }
                ids.append(id)
                owners.append(Int32(index))
            }
        }
        var hashes: [UInt64] = []
        var positions: [Int32] = []
        if ids.count >= 3 {
            var pairs: [(hash: UInt64, position: Int32)] = []
            pairs.reserveCapacity(ids.count - 2)
            for p in 0..<(ids.count - 2) {
                pairs.append((Self.trigram(ids[p], ids[p + 1], ids[p + 2]), Int32(p)))
            }
            pairs.sort { $0.hash != $1.hash ? $0.hash < $1.hash : $0.position < $1.position }
            hashes = pairs.map(\.hash)
            positions = pairs.map(\.position)
        }
        keyIDs = ids
        keyWords = owners
        keyStrings = strings
        keyBytes = strings.map { Array($0.utf8) }
        self.vocabulary = vocabulary
        trigramHashes = hashes
        trigramPositions = positions
    }

    func id(of key: String) -> Int32? { vocabulary[key] }

    func bytes(ofKeyAt position: Int) -> [UInt8] { keyBytes[Int(keyIDs[position])] }

    static func trigram(_ a: Int32, _ b: Int32, _ c: Int32) -> UInt64 {
        let mask: UInt64 = 0x1F_FFFF
        return (UInt64(UInt32(bitPattern: a)) & mask) << 42
            | (UInt64(UInt32(bitPattern: b)) & mask) << 21
            | (UInt64(UInt32(bitPattern: c)) & mask)
    }

    /// Book key positions where this three-key run starts.
    func positions(ofTrigram hash: UInt64) -> ArraySlice<Int32> {
        var lo = 0, hi = trigramHashes.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if trigramHashes[mid] < hash { lo = mid + 1 } else { hi = mid }
        }
        var end = lo
        while end < trigramHashes.count, trigramHashes[end] == hash { end += 1 }
        return trigramPositions[lo..<end]
    }

    /// The first key position belonging to `word` or a later word.
    func keyPosition(ofWord word: Int) -> Int {
        var lo = 0, hi = keyWords.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if Int(keyWords[mid]) < word { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}

// MARK: - Aligner

struct ReadAlongAligner {
    let index: ReadAlongIndex

    struct Outcome: Equatable {
        var anchors: [ReadAlongAnchor]
        /// Book key position just after the last match: where the next
        /// stretch of speech should be looked for.
        var nextKey: Int?
        /// Share of the spoken keys that found their book word.
        var coverage: Double
    }

    private struct SpokenKey {
        var id: Int32
        var bytes: [UInt8]
        var start: TimeInterval
        var end: TimeInterval
    }

    private struct Pair: Equatable {
        var s: Int
        var t: Int
    }

    /// Finds `words` in the book: near `hint` (a key position) when given,
    /// otherwise anywhere it can be placed with confidence.
    func align(_ words: [SpokenWord], near hint: Int?) -> Outcome {
        let spoken = spokenKeys(words)
        let empty = Outcome(anchors: [], nextKey: hint, coverage: 0)
        guard spoken.count >= 3, index.keyCount >= 3 else { return empty }
        if let hint {
            let lo = max(0, hint - 400)
            let hi = min(index.keyCount, hint + max(1500, spoken.count * 4 + 600))
            if lo < hi, let pairs = match(spoken, in: lo..<hi),
               pairs.count >= max(3, spoken.count * 15 / 100) {
                return outcome(pairs, spoken)
            }
        }
        guard let region = locate(spoken), let pairs = match(spoken, in: region),
              pairs.count >= max(3, spoken.count / 10) else { return empty }
        return outcome(pairs, spoken)
    }

    // MARK: Finding the place

    /// Every three-key run the speech shares with the book votes for an
    /// offset; a clear winner says where this stretch is.
    private func locate(_ spoken: [SpokenKey]) -> Range<Int>? {
        let bucket = 64
        var votes: [Int: Int] = [:]
        for i in 0..<(spoken.count - 2) {
            let a = spoken[i].id, b = spoken[i + 1].id, c = spoken[i + 2].id
            guard a >= 0, b >= 0, c >= 0 else { continue }
            let hits = index.positions(ofTrigram: ReadAlongIndex.trigram(a, b, c))
            guard !hits.isEmpty, hits.count <= 12 else { continue }
            for position in hits {
                votes[Self.floorDiv(Int(position) - i, bucket), default: 0] += 1
            }
        }
        guard !votes.isEmpty else { return nil }
        let scored = votes.keys.map { key in
            (key: key, score: (votes[key - 1] ?? 0) + (votes[key] ?? 0) + (votes[key + 1] ?? 0))
        }.sorted { $0.score != $1.score ? $0.score > $1.score : $0.key < $1.key }
        let best = scored[0]
        let rival = scored.first { abs($0.key - best.key) > 2 }?.score ?? 0
        // Twice the runner-up: an audiobook intro reads the title and author,
        // which also match the book's own title page.
        guard best.score >= 5, best.score >= rival * 2 else { return nil }
        let diagonal = best.key * bucket + bucket / 2
        let lo = max(0, diagonal - 300)
        let hi = min(index.keyCount, diagonal + spoken.count * 2 + 400)
        return lo < hi ? lo..<hi : nil
    }

    // MARK: Matching inside a region

    private func match(_ spoken: [SpokenKey], in region: Range<Int>) -> [Pair]? {
        // 1. Shared three-key runs, unless a run is too common to mean anything.
        var candidates: [Pair] = []
        for i in 0..<(spoken.count - 2) {
            let a = spoken[i].id, b = spoken[i + 1].id, c = spoken[i + 2].id
            guard a >= 0, b >= 0, c >= 0 else { continue }
            let hits = index.positions(ofTrigram: ReadAlongIndex.trigram(a, b, c))
            var inside: [Int] = []
            for position in hits {
                let p = Int(position)
                if p >= region.lowerBound, p + 2 < region.upperBound { inside.append(p) }
                if inside.count > 4 { break }
            }
            guard !inside.isEmpty, inside.count <= 4 else { continue }
            for p in inside { candidates.append(Pair(s: i, t: p)) }
        }
        guard !candidates.isEmpty else { return nil }

        // 2. The longest run of matches moving forward through both, minus
        // stray links that nothing near them agrees with.
        let chain = supported(longestChain(candidates))
        guard chain.count >= 2 else { return nil }

        // 3. Each link stands for three matched keys.
        var solid: [Pair] = []
        for link in chain {
            for k in 0..<3 {
                let pair = Pair(s: link.s + k, t: link.t + k)
                if let last = solid.last, pair.s <= last.s || pair.t <= last.t { continue }
                solid.append(pair)
            }
        }

        // 4. Word-by-word matching in the gaps between links, then outward
        // from the first and last link for as long as the words keep agreeing.
        var middle: [Pair] = []
        for (n, pair) in solid.enumerated() {
            middle.append(pair)
            if n + 1 < solid.count {
                let next = solid[n + 1]
                middle += fill(spoken, s: (pair.s + 1)..<next.s, t: (pair.t + 1)..<next.t)
            }
        }
        let solidKeys = Set(solid.map(\.s))
        middle = pruneStrays(middle, solid: solidKeys, spoken: spoken)
        let before = extend(spoken, from: solid[0], step: -1, region: region)
        let after = extend(spoken, from: solid[solid.count - 1], step: 1, region: region)
        return before.reversed() + middle + after
    }

    /// Walks away from a matched pair one word at a time, allowing a skipped
    /// word or two, and stops at the first place nothing lines up (where an
    /// intro or credits give way to the book, say).
    private func extend(_ spoken: [SpokenKey], from anchor: Pair, step: Int, region: Range<Int>) -> [Pair] {
        let offsets = [(1, 1), (1, 2), (2, 1), (2, 2), (1, 3), (3, 1)]
        var pairs: [Pair] = []
        var current = anchor
        while true {
            var next: Pair?
            for (ds, dt) in offsets {
                let s = current.s + ds * step, t = current.t + dt * step
                guard s >= 0, s < spoken.count, t >= region.lowerBound, t < region.upperBound,
                      t < index.keyCount else { continue }
                let weight = similarity(spoken[s], at: t)
                guard weight > 0 else { continue }
                // Off the diagonal, only a real word counts ("the" is everywhere).
                if (ds, dt) != (1, 1), spoken[s].bytes.count < 4 { continue }
                next = Pair(s: s, t: t)
                break
            }
            guard let found = next else { break }
            pairs.append(found)
            current = found
        }
        return pairs
    }

    /// Longest chain increasing in both spoken and book order.
    private func longestChain(_ candidates: [Pair]) -> [Pair] {
        // Same spoken key: book positions descending, so at most one is used.
        let sorted = candidates.sorted { $0.s != $1.s ? $0.s < $1.s : $0.t > $1.t }
        var tails: [Int] = []
        var previous = [Int](repeating: -1, count: sorted.count)
        for (n, pair) in sorted.enumerated() {
            var lo = 0, hi = tails.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if sorted[tails[mid]].t < pair.t { lo = mid + 1 } else { hi = mid }
            }
            if lo > 0 { previous[n] = tails[lo - 1] }
            if lo == tails.count { tails.append(n) } else { tails[lo] = n }
        }
        var chain: [Pair] = []
        var k = tails.last ?? -1
        while k >= 0 {
            chain.append(sorted[k])
            k = previous[k]
        }
        return chain.reversed()
    }

    /// Links whose offset (book − spoken) a couple of neighbours share.
    private func supported(_ chain: [Pair]) -> [Pair] {
        if chain.count < 3 {
            guard chain.count == 2 else { return [] }
            let d0 = chain[0].t - chain[0].s, d1 = chain[1].t - chain[1].s
            return abs(d0 - d1) <= 15 ? chain : []
        }
        var kept: [Pair] = []
        for (k, link) in chain.enumerated() {
            let offset = link.t - link.s
            var support = 0
            for j in max(0, k - 8)...min(chain.count - 1, k + 8) where j != k {
                if abs((chain[j].t - chain[j].s) - offset) <= 15 { support += 1 }
            }
            if support >= 2 { kept.append(link) }
        }
        return kept
    }

    /// Best word-by-word match of two short stretches (weighted LCS).
    private func fill(_ spoken: [SpokenKey], s: Range<Int>, t: Range<Int>) -> [Pair] {
        let m = s.count, n = t.count
        guard m > 0, n > 0, m * n <= 160_000 else { return [] }
        let width = n + 1
        var score = [Float](repeating: 0, count: (m + 1) * width)
        var move = [UInt8](repeating: 0, count: (m + 1) * width)
        for i in 1...m {
            let key = spoken[s.lowerBound + i - 1]
            for j in 1...n {
                let up = score[(i - 1) * width + j]
                let left = score[i * width + j - 1]
                var best = up
                var direction: UInt8 = 0
                if left > best {
                    best = left
                    direction = 1
                }
                let weight = similarity(key, at: t.lowerBound + j - 1)
                if weight > 0 {
                    let diagonal = score[(i - 1) * width + j - 1] + weight
                    if diagonal > best {
                        best = diagonal
                        direction = 2
                    }
                }
                score[i * width + j] = best
                move[i * width + j] = direction
            }
        }
        var pairs: [Pair] = []
        var i = m, j = n
        while i > 0, j > 0 {
            switch move[i * width + j] {
            case 2:
                pairs.append(Pair(s: s.lowerBound + i - 1, t: t.lowerBound + j - 1))
                i -= 1
                j -= 1
            case 1:
                j -= 1
            default:
                i -= 1
            }
        }
        return pairs.reversed()
    }

    /// A short word matched on its own, far from any other match, is
    /// usually a coincidence ("the" heard here, "the" printed there).
    private func pruneStrays(_ pairs: [Pair], solid: Set<Int>, spoken: [SpokenKey]) -> [Pair] {
        var kept: [Pair] = []
        for (k, pair) in pairs.enumerated() {
            if solid.contains(pair.s) {
                kept.append(pair)
                continue
            }
            let near: (Pair) -> Bool = { other in
                abs(other.s - pair.s) <= 3 && abs(other.t - pair.t) <= 3
            }
            let hasNeighbour = (k > 0 && near(pairs[k - 1])) || (k + 1 < pairs.count && near(pairs[k + 1]))
            if hasNeighbour || spoken[pair.s].bytes.count >= 5 { kept.append(pair) }
        }
        return kept
    }

    private func similarity(_ key: SpokenKey, at position: Int) -> Float {
        if key.id >= 0, key.id == index.keyIDs[position] { return 1 }
        return Self.isClose(key.bytes, index.bytes(ofKeyAt: position)) ? 0.6 : 0
    }

    /// Near-misses the transcriber makes: one letter off in a word of four
    /// or more, two in a long word ("Holmes's" / "holmes", "colour" / "color").
    static func isClose(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        let la = a.count, lb = b.count
        guard min(la, lb) >= 4, abs(la - lb) <= 2 else { return false }
        let limit = max(la, lb) >= 7 ? 2 : 1
        return editDistance(a, b, limit: limit) <= limit
    }

    /// Levenshtein distance, giving up once it passes `limit`.
    static func editDistance(_ a: [UInt8], _ b: [UInt8], limit: Int) -> Int {
        if a == b { return 0 }
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            var rowBest = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
                rowBest = min(rowBest, current[j])
            }
            if rowBest > limit { return limit + 1 }
            swap(&previous, &current)
        }
        return previous[b.count]
    }

    private func spokenKeys(_ words: [SpokenWord]) -> [SpokenKey] {
        var keys: [SpokenKey] = []
        keys.reserveCapacity(words.count + words.count / 8)
        for word in words {
            let parts = ReadAlongText.keys(for: word.text)
            guard !parts.isEmpty else { continue }
            let letters = Double(parts.reduce(0) { $0 + $1.count })
            let span = max(0, word.end - word.start)
            var cursor = word.start
            for part in parts {
                let share = letters > 0 ? span * Double(part.count) / letters : span / Double(parts.count)
                keys.append(SpokenKey(id: index.id(of: part) ?? -1, bytes: Array(part.utf8),
                                      start: cursor, end: cursor + share))
                cursor += share
            }
        }
        return keys
    }

    private func outcome(_ pairs: [Pair], _ spoken: [SpokenKey]) -> Outcome {
        var anchors: [ReadAlongAnchor] = []
        for pair in pairs {
            let word = Int(index.keyWords[pair.t])
            let key = spoken[pair.s]
            if let last = anchors.last {
                if last.word == word {
                    anchors[anchors.count - 1].end = max(last.end, key.end)
                    continue
                }
                guard word > last.word, key.start >= last.start else { continue }
            }
            anchors.append(ReadAlongAnchor(word: word, start: key.start, end: key.end))
        }
        let coverage = Double(pairs.count) / Double(max(1, spoken.count))
        return Outcome(anchors: anchors, nextKey: pairs.last.map { $0.t + 1 }, coverage: coverage)
    }

    static func floorDiv(_ a: Int, _ b: Int) -> Int {
        a >= 0 ? a / b : -((-a + b - 1) / b)
    }
}

// MARK: - Following along

/// Runs batches of heard words through the aligner in order: carries the
/// place in the book from one batch to the next, and gives a batch that
/// found nothing a second chance together with the one after it (an intro
/// running into the first lines, say).
struct ReadAlongFollower {
    let aligner: ReadAlongAligner
    /// Book key position to look near next.
    var hint: Int?
    private var carried: [SpokenWord] = []
    private static let carryLimit = 300

    init(aligner: ReadAlongAligner, hint: Int? = nil) {
        self.aligner = aligner
        self.hint = hint
    }

    struct Step: Equatable {
        var anchors: [ReadAlongAnchor]
        /// The stretch of audio this step accounts for.
        var span: ReadAlongSync.Span
        var coverage: Double
    }

    mutating func add(_ words: [SpokenWord], heardFrom: TimeInterval,
                      through: TimeInterval) -> Step {
        let batch = carried + words
        let from = min(heardFrom, carried.first?.start ?? heardFrom)
        let span = ReadAlongSync.Span(start: from, end: max(from, through))
        guard !batch.isEmpty else { return Step(anchors: [], span: span, coverage: 0) }
        let outcome = aligner.align(batch, near: hint)
        if outcome.anchors.isEmpty {
            carried = Array(batch.suffix(Self.carryLimit))
        } else {
            carried = []
            hint = outcome.nextKey ?? hint
        }
        return Step(anchors: outcome.anchors, span: span, coverage: outcome.coverage)
    }
}

// MARK: - Timings

/// Everything learned about one book's timing so far: matched words and the
/// stretches of audio already listened to. Saved per book, filled in as the
/// listener goes.
struct ReadAlongSync: Codable, Equatable, Sendable {
    static let currentVersion = 1

    struct Span: Codable, Equatable, Sendable {
        var start: TimeInterval
        var end: TimeInterval
    }

    struct Position: Equatable, Sendable {
        var word: Int
        /// False when the word's time was worked out from its neighbours.
        var exact: Bool
    }

    var version = currentVersion
    var textSignature: String
    var audioSignature: String
    private(set) var words: [Int] = []
    private(set) var starts: [Double] = []
    private(set) var ends: [Double] = []
    private(set) var covered: [Span] = []

    init(textSignature: String, audioSignature: String) {
        self.textSignature = textSignature
        self.audioSignature = audioSignature
    }

    var anchorCount: Int { words.count }

    func anchor(at index: Int) -> ReadAlongAnchor {
        ReadAlongAnchor(word: words[index], start: starts[index], end: ends[index])
    }

    /// Adds a freshly heard stretch. Anything older that overlaps it in time
    /// or in words, or that would put the book out of order, gives way.
    mutating func merge(_ anchors: [ReadAlongAnchor], heard span: Span) {
        markCovered(span)
        guard let firstNew = anchors.first, let lastNew = anchors.last else { return }
        let w0 = firstNew.word, w1 = lastNew.word
        let t0 = min(span.start, firstNew.start), t1 = max(span.end, lastNew.end)
        var merged: [ReadAlongAnchor] = []
        merged.reserveCapacity(words.count + anchors.count)
        var inserted = false
        for i in 0..<words.count {
            let old = anchor(at: i)
            if old.start >= t0, old.start <= t1 { continue }
            if old.word >= w0, old.word <= w1 { continue }
            if old.start < t0, old.word > w0 { continue }
            if old.start > t1, old.word < w1 { continue }
            if !inserted, old.start > t1 {
                merged.append(contentsOf: anchors)
                inserted = true
            }
            merged.append(old)
        }
        if !inserted { merged.append(contentsOf: anchors) }
        words = merged.map(\.word)
        starts = merged.map(\.start)
        ends = merged.map(\.end)
    }

    mutating func markCovered(_ span: Span) {
        guard span.end > span.start else { return }
        var all = covered + [span]
        all.sort { $0.start < $1.start }
        var joined: [Span] = []
        for item in all {
            if let last = joined.last, item.start <= last.end + 1.0 {
                joined[joined.count - 1].end = max(last.end, item.end)
            } else {
                joined.append(item)
            }
        }
        covered = joined
    }

    func isCovered(_ time: TimeInterval) -> Bool {
        covered.contains { time >= $0.start - 0.5 && time <= $0.end + 0.5 }
    }

    /// The first moment from `time` on that hasn't been listened to yet,
    /// if it comes before `limit`.
    func firstGap(from time: TimeInterval, before limit: TimeInterval) -> TimeInterval? {
        var cursor = time
        for span in covered where span.end > cursor {
            if span.start > cursor + 0.5 { break }
            cursor = max(cursor, span.end)
        }
        return cursor < limit ? cursor : nil
    }

    /// Covered seconds between two times.
    func coveredSeconds(from start: TimeInterval, to end: TimeInterval) -> TimeInterval {
        covered.reduce(0) { total, span in
            total + max(0, min(end, span.end) - max(start, span.start))
        }
    }

    /// The book word being read at `time`, or nil when the narrator is
    /// somewhere the text doesn't cover (credits, an intro, music).
    func position(at time: TimeInterval) -> Position? {
        guard let a = lastAnchor(startingBy: time) else { return nil }
        if time <= ends[a] + 0.05 { return Position(word: words[a], exact: true) }
        let hold: TimeInterval = 2.5
        guard a + 1 < starts.count else {
            return time <= ends[a] + hold ? Position(word: words[a], exact: true) : nil
        }
        let b = a + 1
        let gapWords = words[b] - words[a] - 1
        let gapTime = starts[b] - ends[a]
        if gapWords <= 0 {
            // A pause between neighbouring words: stay put unless it drags on.
            return gapTime <= 8 || time <= ends[a] + hold ? Position(word: words[a], exact: true) : nil
        }
        guard let pace = Self.pace(words: gapWords, seconds: gapTime) else {
            return time <= ends[a] + hold ? Position(word: words[a], exact: true) : nil
        }
        // The missed words were said just before the next match, at an
        // ordinary pace; any silence before them belongs to the last word.
        let speechStart = starts[b] - pace * Double(gapWords)
        if time < speechStart { return Position(word: words[a], exact: true) }
        let offset = Int(((time - speechStart) / pace).rounded(.down))
        return Position(word: min(words[b] - 1, words[a] + 1 + offset), exact: false)
    }

    /// When `word` is spoken, matched or worked out from its neighbours.
    func time(ofWord word: Int) -> TimeInterval? {
        guard !words.isEmpty else { return nil }
        if word < words[0] { return nil }
        var lo = 0, hi = words.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if words[mid] <= word { lo = mid } else { hi = mid - 1 }
        }
        let a = lo
        if words[a] == word { return starts[a] }
        guard a + 1 < words.count else { return nil }
        let b = a + 1
        let gapWords = words[b] - words[a] - 1
        guard let pace = Self.pace(words: gapWords, seconds: starts[b] - ends[a]) else { return nil }
        let speechStart = starts[b] - pace * Double(gapWords)
        return speechStart + pace * Double(word - words[a] - 1)
    }

    /// The last matched word heard by `time`, if it was heard within `window`.
    func lastWord(before time: TimeInterval, within window: TimeInterval) -> Int? {
        guard let a = lastAnchor(startingBy: time), time - ends[a] <= window else { return nil }
        return words[a]
    }

    /// When the next matched word after `time` starts.
    func nextStart(after time: TimeInterval) -> (word: Int, start: TimeInterval)? {
        let a = lastAnchor(startingBy: time).map { $0 + 1 } ?? 0
        guard a < starts.count else { return nil }
        return (words[a], starts[a])
    }

    private func lastAnchor(startingBy time: TimeInterval) -> Int? {
        guard let first = starts.first, first <= time else { return nil }
        var lo = 0, hi = starts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if starts[mid] <= time { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    /// Seconds per word for words the transcriber missed, or nil when the
    /// gap is too long or too slow to be just speech.
    private static func pace(words: Int, seconds: TimeInterval) -> TimeInterval? {
        guard words > 0, words <= 80, seconds >= 0 else { return nil }
        let perWord = seconds / Double(words)
        guard perWord <= 1.6 else { return nil }
        return min(max(perWord, 0.01), 0.42)
    }
}
