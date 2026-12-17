import Foundation
import NaturalLanguage

/// A book's text cut into display lines for read-along: a sentence each, long
/// sentences split at a comma or dash, very short ones joined to a neighbour.
/// Words keep their punctuation for display; `keys(for:)` gives the bare
/// forms the aligner compares with what the narrator says.
struct ReadAlongText: Codable, Equatable, Sendable {
    static let currentVersion = 1

    struct Section: Codable, Equatable, Sendable {
        var title: String
        /// First line of the section.
        var line: Int
    }

    struct LineFlags: OptionSet, Codable, Equatable, Sendable {
        let rawValue: UInt8
        static let heading = LineFlags(rawValue: 1)
        static let paragraphStart = LineFlags(rawValue: 2)
        static let sectionStart = LineFlags(rawValue: 4)
    }

    var version: Int = currentVersion
    var title: String?
    var author: String?
    var language: String?
    /// Every display word in reading order ("Holmes,", "“Yes.”").
    var words: [String]
    /// The first word of each line; lines are back to back.
    var lineStarts: [Int]
    var lineFlags: [LineFlags]
    var sections: [Section]

    static let maxLineWords = 26

    var lineCount: Int { lineStarts.count }

    func wordRange(ofLine line: Int) -> Range<Int> {
        let start = lineStarts[line]
        let end = line + 1 < lineStarts.count ? lineStarts[line + 1] : words.count
        return start..<end
    }

    func lineText(_ line: Int) -> String {
        words[wordRange(ofLine: line)].joined(separator: " ")
    }

    /// The line holding word `word` (binary search over line starts).
    func line(containing word: Int) -> Int {
        guard !lineStarts.isEmpty else { return 0 }
        var lo = 0, hi = lineStarts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if lineStarts[mid] <= word { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    /// The same words in shorter lines, for text set so large that a long
    /// line wouldn't fit on screen: lines over `maxWords` are cut at their
    /// clause breaks, as long sentences are. Headings stay whole.
    func relined(maxWords: Int) -> ReadAlongText {
        let limit = Swift.max(4, maxWords)
        guard limit < Self.maxLineWords else { return self }
        var starts: [Int] = []
        var flags: [LineFlags] = []
        var newLine: [Int] = []
        for line in 0..<lineCount {
            newLine.append(starts.count)
            let range = wordRange(ofLine: line)
            let lineFlags = self.lineFlags[line]
            guard !lineFlags.contains(.heading), range.count > limit else {
                starts.append(range.lowerBound)
                flags.append(lineFlags)
                continue
            }
            var start = range.lowerBound
            for (index, piece) in Self.split(Array(words[range]), max: limit).enumerated() {
                starts.append(start)
                flags.append(index == 0 ? lineFlags : lineFlags.subtracting([.paragraphStart, .sectionStart]))
                start += piece.count
            }
        }
        var copy = self
        copy.lineStarts = starts
        copy.lineFlags = flags
        copy.sections = sections.map { section in
            var moved = section
            if newLine.indices.contains(section.line) { moved.line = newLine[section.line] }
            return moved
        }
        return copy
    }

    /// The section a line belongs to.
    func section(containing line: Int) -> Section? {
        var found: Section?
        for section in sections where section.line <= line { found = section }
        return found
    }

    /// Changes when the words change, so old timings can be thrown away.
    var signature: String {
        var hasher = StableHash()
        for word in words { hasher.add(word) }
        return "\(words.count)-\(hasher.value)"
    }

    // MARK: Building

    init(title: String?, author: String?, language: String?, words: [String],
         lineStarts: [Int], lineFlags: [LineFlags], sections: [Section]) {
        self.title = title
        self.author = author
        self.language = language
        self.words = words
        self.lineStarts = lineStarts
        self.lineFlags = lineFlags
        self.sections = sections
    }

    init(document: EpubDocument) {
        var words: [String] = []
        var lineStarts: [Int] = []
        var lineFlags: [LineFlags] = []
        var sections: [Section] = []
        let tokenizer = NLTokenizer(unit: .sentence)
        if let language = document.language?.split(separator: "-").first {
            tokenizer.setLanguage(NLLanguage(rawValue: String(language).lowercased()))
        }
        for section in document.sections {
            var firstInSection = true
            if let title = section.title {
                sections.append(Section(title: Self.shortTitle(title), line: lineStarts.count))
            }
            for block in section.blocks {
                let lines = block.isHeading
                    ? [Self.splitWords(block.text)]
                    : Self.lines(for: block.text, tokenizer: tokenizer)
                var firstInBlock = true
                for line in lines where !line.isEmpty {
                    var flags: LineFlags = []
                    if block.isHeading { flags.insert(.heading) }
                    if firstInBlock { flags.insert(.paragraphStart) }
                    if firstInSection { flags.insert(.sectionStart) }
                    lineStarts.append(words.count)
                    lineFlags.append(flags)
                    words.append(contentsOf: line)
                    firstInBlock = false
                    firstInSection = false
                }
            }
        }
        self.init(title: document.title, author: document.author, language: document.language,
                  words: words, lineStarts: lineStarts, lineFlags: lineFlags, sections: sections)
    }

    /// Sentences of one paragraph as lines of words.
    static func lines(for paragraph: String, tokenizer: NLTokenizer) -> [[String]] {
        tokenizer.string = paragraph
        var sentences: [[String]] = []
        tokenizer.enumerateTokens(in: paragraph.startIndex..<paragraph.endIndex) { range, _ in
            let words = splitWords(String(paragraph[range]))
            if !words.isEmpty { sentences.append(words) }
            return true
        }
        if sentences.isEmpty {
            let words = splitWords(paragraph)
            if !words.isEmpty { sentences.append(words) }
        }
        // Long sentences split; tiny ones ("“No.”") ride along with a neighbour.
        var lines: [[String]] = []
        for sentence in sentences {
            for piece in split(sentence, max: maxLineWords) {
                if let last = lines.last, (last.count <= 4 || piece.count <= 3),
                   last.count + piece.count <= 18 {
                    lines[lines.count - 1].append(contentsOf: piece)
                } else {
                    lines.append(piece)
                }
            }
        }
        return lines
    }

    static func splitWords(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    /// Cuts a long run of words at the clause break nearest its middle
    /// (after , ; : or a dash), or at the middle when there is none.
    static func split(_ words: [String], max: Int) -> [[String]] {
        guard words.count > max else { return [words] }
        let minimum = Swift.max(4, words.count / 5)
        let middle = words.count / 2
        var best: Int?
        for index in minimum..<(words.count - minimum) {
            let word = words[index - 1]
            guard let last = word.last(where: { !"”’\")]".contains($0) }) else { continue }
            if ",;:—–".contains(last) || word == "—" || word == "–" {
                if best == nil || abs(index - middle) < abs(best! - middle) { best = index }
            }
        }
        let cut = best ?? middle
        return split(Array(words[..<cut]), max: max) + split(Array(words[cut...]), max: max)
    }

    /// "II. THE RED-HEADED LEAGUE" → "II. The Red-Headed League", cut short
    /// when very long.
    static func shortTitle(_ title: String) -> String {
        var text = title
        if !text.contains(where: \.isLowercase) {
            let roman = "^M{0,3}(CM|CD|D?C{0,3})(XC|XL|L?X{0,3})(IX|IV|V?I{0,3})$"
            text = text.split(separator: " ").map { word -> String in
                let letters = String(word.filter(\.isLetter))
                if letters.count <= 1 || letters.range(of: roman, options: .regularExpression) != nil {
                    return String(word)
                }
                return word.capitalized
            }.joined(separator: " ")
        }
        return text.count > 80 ? String(text.prefix(80)) + "…" : text
    }

    // MARK: Matching keys

    private static let numberWords: [String: String] = [
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5",
        "six": "6", "seven": "7", "eight": "8", "nine": "9", "ten": "10", "eleven": "11",
        "twelve": "12", "thirteen": "13", "fourteen": "14", "fifteen": "15", "sixteen": "16",
        "seventeen": "17", "eighteen": "18", "nineteen": "19", "twenty": "20",
    ]

    /// The bare forms of a word for matching: lower case, accents and
    /// apostrophes dropped, split at hyphens and dashes, small numbers as
    /// digits. "Well-known," → ["well", "known"]; "Don’t" → ["dont"];
    /// "—" → [].
    static func keys(for word: String) -> [String] {
        var keys: [String] = []
        var current = String.UnicodeScalarView()
        let folded = word.lowercased().folding(options: [.diacriticInsensitive, .widthInsensitive],
                                               locale: nil)
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.append(scalar)
            } else if scalar == "'" || scalar == "’" || scalar == "‘" || scalar == "ʼ" {
                continue
            } else if scalar == "&" {
                if !current.isEmpty { keys.append(String(current)); current = String.UnicodeScalarView() }
                keys.append("and")
            } else if !current.isEmpty {
                keys.append(String(current))
                current = String.UnicodeScalarView()
            }
        }
        if !current.isEmpty { keys.append(String(current)) }
        return keys.map { numberWords[$0] ?? $0 }
    }
}

/// FNV-1a: the same value on every launch, unlike `Hasher`.
struct StableHash {
    private(set) var value: UInt64 = 0xcbf2_9ce4_8422_2325

    mutating func add(_ text: String) {
        for byte in text.utf8 {
            value ^= UInt64(byte)
            value = value &* 0x0000_0100_0000_01B3
        }
        value ^= 0xFF
        value = value &* 0x0000_0100_0000_01B3
    }
}
