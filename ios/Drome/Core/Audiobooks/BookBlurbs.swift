#if os(iOS) || os(macOS) || LISTEN_CARDS_TESTS
import Foundation

// Book blurbs, plus the Foundation-only text and picking helpers behind the
// Listen tab's cover cards (Audiobooks for You, Quick Listens, New Episodes).
// They share this file so one swiftc runner covers them:
// scripts/run-listen-cards-tests.sh builds it on the Mac with
// -D LISTEN_CARDS_TESTS. tvOS has none of these pages, so it skips the file.

// MARK: - Blurbs

/// A short description of a book.
struct BookBlurb: Codable, Equatable, Sendable {
    /// Plain text, paragraphs split by a blank line. nil when no source had one.
    var text: String?
    /// Year of the edition the text describes, when the source gave one.
    var year: Int?
    var fetchedAt: Date
}

/// Short descriptions for audiobook cards and book pages. Navidrome albums
/// have no description, so this asks Apple's audiobook search first (the
/// audiobook edition's publisher summary), then Google Books. Keyless Google
/// calls share one daily quota and are often refused with 429, so Google is
/// the fallback and rests for a day after a refusal. Answers are kept in
/// memory and in Caches. Every failure is quiet: the card just shows no blurb.
final class BookBlurbs: @unchecked Sendable {
    static let shared = BookBlurbs()

    /// "Nothing found" is trusted this long; sources add books over time.
    static let missLifetime: TimeInterval = 5 * 86_400
    /// After a network failure, the same book waits this long to be asked again.
    static let retryDelay: TimeInterval = 10 * 60
    static let googleRest: TimeInterval = 86_400
    static let maxEntries = 500

    private let lock = NSLock()
    private var entries: [String: BookBlurb] = [:]
    private var googlePausedUntil: Date?
    private var loadedFromDisk = false
    private var inflight: [String: Task<BookBlurb?, Never>] = [:]
    private var retryAfter: [String: Date] = [:]
    private var saveScheduled = false

    private let fileURL: URL?
    private let session: URLSession
    private let saveDelay: TimeInterval
    private let io = DispatchQueue(label: "drome.book-blurbs", qos: .utility)

    init(fileURL: URL? = BookBlurbs.defaultFileURL, session: URLSession = .shared, saveDelay: TimeInterval = 1) {
        self.fileURL = fileURL
        self.session = session
        self.saveDelay = saveDelay
    }

    static var defaultFileURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("BookBlurbs.json")
    }

    static func key(title: String, author: String?) -> String {
        "\(BlurbSearch.fold(title))|\(BlurbSearch.fold(author ?? ""))"
    }

    /// A miss expires so the book gets another look; a found text doesn't.
    static func isUsable(_ entry: BookBlurb, now: Date) -> Bool {
        entry.text != nil || now.timeIntervalSince(entry.fetchedAt) < missLifetime
    }

    /// What's known without the network. nil: not asked yet, or a miss old
    /// enough to ask again. A non-nil blurb with nil text means "none found".
    func cached(title: String, author: String?, now: Date = Date()) -> BookBlurb? {
        let key = Self.key(title: title, author: author)
        return locked {
            loadIfNeededLocked()
            guard let entry = entries[key], Self.isUsable(entry, now: now) else { return nil }
            return entry
        }
    }

    /// The blurb for a book, asking the sources when it isn't cached.
    /// nil when the network failed (nothing is cached then).
    func blurb(title: String, author: String?) async -> BookBlurb? {
        let now = Date()
        if let hit = cached(title: title, author: author, now: now) { return hit }
        let key = Self.key(title: title, author: author)
        let task: Task<BookBlurb?, Never>? = locked {
            if let wait = retryAfter[key], wait > now { return nil }
            if let running = inflight[key] { return running }
            let started = Task.detached(priority: .utility) { [weak self] () -> BookBlurb? in
                await self?.lookUp(title: title, author: author, key: key)
            }
            inflight[key] = started
            return started
        }
        guard let task else { return nil }
        let result = await task.value
        locked { inflight[key] = nil }
        return result
    }

    // MARK: Lookup

    private enum Answer {
        case data(Data)
        case refused
        case failed
    }

    private func lookUp(title: String, author: String?, key: String) async -> BookBlurb? {
        let query = BlurbSearch.Query(title: title, author: author)
        var networkFailed = false

        switch await ask(BlurbSearch.appleURL(for: query)) {
        case .data(let data):
            if let found = BlurbSearch.parseApple(data, query: query) {
                return remember(found, key: key)
            }
        case .refused, .failed:
            networkFailed = true
        }

        if googleAllowed() {
            switch await ask(BlurbSearch.googleURL(for: query)) {
            case .data(let data):
                if let found = BlurbSearch.parseGoogle(data, query: query) {
                    return remember(found, key: key)
                }
            case .refused:
                pauseGoogle()
            case .failed:
                networkFailed = true
            }
        }

        if networkFailed {
            locked { retryAfter[key] = Date().addingTimeInterval(Self.retryDelay) }
            return nil
        }
        return remember(BlurbSearch.Found(text: nil, year: nil), key: key)
    }

    private func ask(_ url: URL?) async -> Answer {
        guard let url else { return .failed }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await session.data(for: request)
            switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
            case 200..<300: return .data(data)
            case 403, 429: return .refused
            default: return .failed
            }
        } catch {
            return .failed
        }
    }

    private func remember(_ found: BlurbSearch.Found, key: String) -> BookBlurb {
        let entry = BookBlurb(text: found.text, year: found.year, fetchedAt: Date())
        locked {
            loadIfNeededLocked()
            entries[key] = entry
            retryAfter[key] = nil
            trimLocked()
        }
        scheduleSave()
        return entry
    }

    private func googleAllowed() -> Bool {
        let now = Date()
        return locked {
            loadIfNeededLocked()
            guard let until = googlePausedUntil else { return true }
            return until <= now
        }
    }

    private func pauseGoogle() {
        locked { googlePausedUntil = Date().addingTimeInterval(Self.googleRest) }
        scheduleSave()
    }

    // MARK: Disk

    private struct Disk: Codable {
        var entries: [String: BookBlurb]
        var googlePausedUntil: Date?
    }

    private func loadIfNeededLocked() {
        guard !loadedFromDisk else { return }
        loadedFromDisk = true
        guard let fileURL,
              let data = try? Data(contentsOf: fileURL),
              let disk = try? JSONDecoder().decode(Disk.self, from: data) else { return }
        entries.merge(disk.entries) { current, _ in current }
        googlePausedUntil = disk.googlePausedUntil
    }

    private func trimLocked() {
        guard entries.count > Self.maxEntries else { return }
        let oldest = entries.sorted { $0.value.fetchedAt < $1.value.fetchedAt }
            .prefix(entries.count - Self.maxEntries)
        for (key, _) in oldest { entries[key] = nil }
    }

    /// One write for a burst of answers (a screen of cards asks together).
    private func scheduleSave() {
        guard let fileURL else { return }
        let start: Bool = locked {
            if saveScheduled { return false }
            saveScheduled = true
            return true
        }
        guard start else { return }
        io.asyncAfter(deadline: .now() + saveDelay) { [weak self] in
            guard let self else { return }
            let disk: Disk = self.locked {
                self.saveScheduled = false
                return Disk(entries: self.entries, googlePausedUntil: self.googlePausedUntil)
            }
            guard let data = try? JSONEncoder().encode(disk) else { return }
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    /// Plain lock/unlock in a sync helper: NSLock's own calls aren't allowed
    /// straight from async code.
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

/// The pure half of BookBlurbs: query text, URLs, matching and parsing.
enum BlurbSearch {
    struct Query: Equatable {
        var title: String
        var author: String?

        init(title: String, author: String?) {
            self.title = BlurbSearch.searchTitle(title)
            self.author = BlurbSearch.searchAuthor(author)
        }
    }

    struct Found: Equatable {
        var text: String?
        var year: Int?
    }

    /// Long enough for the book page; cards only show two lines of it.
    static let maxTextLength = 1_600
    /// Shorter than this is a tagline, not a description.
    static let minTextLength = 40

    /// "The Way of Kings (Stormlight Archive, Book 1) [Unabridged]" → "The Way of Kings".
    static func searchTitle(_ raw: String) -> String {
        var title = raw.replacingOccurrences(
            of: "\\s*[\\(\\[\\{][^\\)\\]\\}]*[\\)\\]\\}]", with: " ", options: .regularExpression)
        title = title.replacingOccurrences(
            of: "(?i)\\b(unabridged|abridged|audiobook|audio book)\\b", with: " ", options: .regularExpression)
        // Folder-style track prefixes: "01 - Dune".
        title = title.replacingOccurrences(of: "^\\s*\\d{1,3}\\s*[-–.]\\s+", with: "", options: .regularExpression)
        title = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        title = title.trimmingCharacters(in: CharacterSet(charactersIn: " -–—:,.;"))
        return title.isEmpty ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : title
    }

    /// First credited name only: "Brandon Sanderson, Michael Kramer" →
    /// "Brandon Sanderson". Placeholders ("Unknown author") give nil.
    static func searchAuthor(_ raw: String?) -> String? {
        guard var author = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty else {
            return nil
        }
        let placeholders: Set<String> = ["unknown", "unknown author", "unknown artist", "various", "various artists"]
        if placeholders.contains(author.lowercased()) { return nil }
        if let cut = author.range(
            of: "(?i)\\s*(;|,|&|/|\\bfeat\\b\\.?|\\bft\\.|\\band\\b|\\bread by\\b|\\bnarrated by\\b).*$",
            options: .regularExpression) {
            author = String(author[..<cut.lowerBound])
        }
        author = author.trimmingCharacters(in: .whitespaces)
        return author.isEmpty ? nil : author
    }

    static func appleURL(for query: Query) -> URL? {
        let term = [query.title, query.author].compactMap { $0 }.joined(separator: " ")
        return url("https://itunes.apple.com/search", [
            ("term", term),
            ("media", "audiobook"),
            ("entity", "audiobook"),
            ("limit", "5"),
        ])
    }

    static func googleURL(for query: Query) -> URL? {
        var q = "intitle:\(query.title)"
        if let author = query.author { q += " inauthor:\(author)" }
        return url("https://www.googleapis.com/books/v1/volumes", [
            ("q", q),
            ("maxResults", "3"),
            ("printType", "books"),
            ("fields", "items(volumeInfo(title,authors,description,publishedDate))"),
        ])
    }

    /// Every value is fully escaped: URLComponents leaves `&` and `+` alone,
    /// which would split a title like "Pride & Prejudice".
    static func url(_ base: String, _ items: [(String, String)]) -> URL? {
        let query = items.map { name, value in
            "\(name)=\(value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")"
        }.joined(separator: "&")
        return URL(string: "\(base)?\(query)")
    }

    private static let unreserved = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

    private struct AppleResponse: Decodable {
        struct Item: Decodable {
            var collectionName: String?
            var artistName: String?
            var description: String?
            var releaseDate: String?
        }
        var results: [Item]?
    }

    private struct GoogleResponse: Decodable {
        struct Item: Decodable {
            struct Info: Decodable {
                var title: String?
                var authors: [String]?
                var description: String?
                var publishedDate: String?
            }
            var volumeInfo: Info?
        }
        var items: [Item]?
    }

    /// First result that is this book and has a usable description.
    static func parseApple(_ data: Data, query: Query) -> Found? {
        guard let response = try? JSONDecoder().decode(AppleResponse.self, from: data) else { return nil }
        for item in response.results ?? [] {
            guard matches(query, title: item.collectionName, authors: [item.artistName].compactMap { $0 }),
                  let text = cleanDescription(item.description) else { continue }
            return Found(text: text, year: year(from: item.releaseDate))
        }
        return nil
    }

    static func parseGoogle(_ data: Data, query: Query) -> Found? {
        guard let response = try? JSONDecoder().decode(GoogleResponse.self, from: data) else { return nil }
        for item in response.items ?? [] {
            guard let info = item.volumeInfo,
                  matches(query, title: info.title, authors: info.authors ?? []),
                  let text = cleanDescription(info.description) else { continue }
            return Found(text: text, year: year(from: info.publishedDate))
        }
        return nil
    }

    /// Search results are fuzzy; only keep one whose title carries the
    /// book's words (all of a short title, most of a long one) and, when we
    /// know the author, shares a name with it.
    static func matches(_ query: Query, title: String?, authors: [String]) -> Bool {
        guard let title else { return false }
        let wanted = significantWords(query.title)
        guard !wanted.isEmpty else { return false }
        let found = Set(significantWords(searchTitle(title)))
        let hits = wanted.filter(found.contains).count
        let needed = wanted.count <= 2 ? wanted.count : Int((Double(wanted.count) * 0.6).rounded(.up))
        guard hits >= needed else { return false }
        guard let author = query.author else { return true }
        let names = Set(authors.flatMap(significantWords))
        guard !names.isEmpty else { return true }
        return significantWords(author).contains(where: names.contains)
    }

    private static let stopWords: Set<String> = ["the", "a", "an", "of", "and", "in", "on", "to", "for", "by"]

    static func significantWords(_ text: String) -> [String] {
        fold(text).split(separator: " ").map(String.init).filter { word in
            !stopWords.contains(word) && (word.count >= 2 || word.allSatisfy(\.isNumber))
        }
    }

    /// Lowercased, accents dropped, punctuation turned into single spaces.
    static func fold(_ text: String) -> String {
        let folded = text.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: Locale(identifier: "en_US_POSIX"))
        let spaced = String(folded.unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0) ? Character($0) : " "
        })
        return spaced.split(separator: " ").joined(separator: " ")
    }

    static func year(from published: String?) -> Int? {
        guard let published, published.count >= 4,
              let year = Int(published.prefix(4)), (1000...2999).contains(year) else { return nil }
        return year
    }

    /// Plain paragraphs, trimmed to a readable length at a sentence end.
    static func cleanDescription(_ raw: String?) -> String? {
        guard let text = ListenText.plainText(raw, keepParagraphs: true),
              text.count >= minTextLength else { return nil }
        guard text.count > maxTextLength else { return text }
        let head = String(text.prefix(maxTextLength))
        if let end = head.range(of: ". ", options: .backwards),
           head.distance(from: head.startIndex, to: end.lowerBound) > maxTextLength / 2 {
            return String(head[..<end.lowerBound]) + "."
        }
        if let space = head.lastIndex(of: " ") {
            return String(head[..<space]) + "…"
        }
        return head + "…"
    }
}

// MARK: - Card text

/// Text for the Listen tab's cover cards.
enum ListenText {
    /// Plain text from feed or store HTML: tags dropped, entities decoded,
    /// whitespace tidied. `keepParagraphs` keeps blank-line paragraph breaks
    /// (book pages); otherwise everything runs on one line (two-line cards).
    /// nil when nothing readable is left.
    static func plainText(_ html: String?, keepParagraphs: Bool = false, maxInput: Int = 8_000) -> String? {
        guard var text = html, !text.isEmpty else { return nil }
        if text.count > maxInput { text = String(text.prefix(maxInput)) }
        if text.contains("<") {
            text = text.replacingOccurrences(
                of: "(?is)<(script|style)\\b[^>]*>.*?</\\1\\s*>", with: " ", options: .regularExpression)
            text = text.replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
            text = text.replacingOccurrences(
                of: "(?i)</(p|div|li|ul|ol|h[1-6]|blockquote)\\s*>", with: "\n\n", options: .regularExpression)
            // Only `<` + letter, `/`, `!` or `?` opens a tag, so "<3" and "a < b" survive.
            text = text.replacingOccurrences(of: "<[a-zA-Z/!?][^>]*>", with: "", options: .regularExpression)
            // A tag cut in half by `maxInput`.
            text = text.replacingOccurrences(of: "<[a-zA-Z/!?][^>]*$", with: "", options: .regularExpression)
        }
        if text.contains("&") { text = decodeEntities(text) }
        text = tidyWhitespace(text, keepParagraphs: keepParagraphs)
        return text.isEmpty ? nil : text
    }

    private static let cardMemo: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 200
        return cache
    }()

    /// `plainText` on one line, remembered per item so redrawing a page of
    /// cards doesn't re-run the regexes. `memoKey` names the item.
    static func cardText(_ raw: String?, memoKey: String) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let key = "\(memoKey)#\(raw.utf8.count)" as NSString
        if let hit = cardMemo.object(forKey: key) {
            return hit.length == 0 ? nil : hit as String
        }
        let text = plainText(raw, maxInput: 3_000) ?? ""
        cardMemo.setObject(text as NSString, forKey: key)
        return text.isEmpty ? nil : text
    }

    /// A book blurb on one line for a card. A short marketing opener
    /// ("From the #1 New York Times bestselling author…") is dropped when a
    /// real description follows, so the two visible lines say what the book is about.
    static func blurbSummary(_ text: String) -> String {
        var paragraphs = text.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if paragraphs.count >= 2, isPromoLead(paragraphs[0]),
           paragraphs.dropFirst().joined(separator: " ").count >= 120 {
            paragraphs.removeFirst()
        }
        return paragraphs.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func isPromoLead(_ paragraph: String) -> Bool {
        guard paragraph.count <= 280 else { return false }
        let lower = paragraph.lowercased()
        let cues = [
            "bestsell", "best-sell", "best sell", "award-winning", "award winning", "#1",
            "new york times", "acclaimed", "from the author of", "now a major", "pulitzer",
            "booker", "winner of", "narrated by", "read by", "includes a bonus",
        ]
        return cues.contains(where: lower.contains)
    }

    /// Non-empty parts joined with the app's middle dot.
    static func metaLine(_ parts: [String?]) -> String {
        parts.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    /// "48 min", "5 hr 17 min" (same rounding as AudiobookFormat.length, so a
    /// card and its book page agree). nil when the length is unknown.
    static func length(_ seconds: TimeInterval) -> String? {
        guard seconds.isFinite, seconds >= 1 else { return nil }
        let minutes = Int(seconds.rounded()) / 60
        if minutes < 60 { return "\(max(1, minutes)) min" }
        let hours = minutes / 60
        let rest = minutes % 60
        return rest == 0 ? "\(hours) hr" : "\(hours) hr \(rest) min"
    }

    /// "Brandon Sanderson · 2010 · 45 hr 30 min"
    static func bookMeta(author: String?, year: Int?, duration: TimeInterval?) -> String {
        metaLine([
            author,
            year.flatMap { $0 > 0 ? String($0) : nil },
            duration.flatMap(length),
        ])
    }

    /// "Hard Fork · Dec 14 · 48 min"
    static func episodeMeta(
        show: String?,
        published: Date?,
        duration: TimeInterval?,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        metaLine([
            show,
            published.map { episodeDate($0, now: now, calendar: calendar, locale: locale) },
            duration.flatMap(length),
        ])
    }

    /// "Today", "Yesterday", "Dec 14", or "Dec 14, 2025" from another year.
    static func episodeDate(
        _ date: Date,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        formatter.setLocalizedDateFormatFromTemplate(sameYear ? "MMMd" : "yMMMd")
        return formatter.string(from: date)
    }

    // MARK: Helpers

    /// One pass, so "&amp;lt;" becomes the text "&lt;" and not "<".
    static func decodeEntities(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character == "&",
               let semicolon = text[index...].prefix(12).firstIndex(of: ";"),
               let decoded = entity(String(text[text.index(after: index)..<semicolon])) {
                out += decoded
                index = text.index(after: semicolon)
                continue
            }
            out.append(character)
            index = text.index(after: index)
        }
        return out
    }

    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "ndash": "–", "mdash": "—", "hellip": "…", "lsquo": "‘", "rsquo": "’",
        "ldquo": "“", "rdquo": "”", "laquo": "«", "raquo": "»", "bull": "•",
        "middot": "·", "copy": "©", "reg": "®", "trade": "™", "eacute": "é",
        "egrave": "è", "aacute": "á", "iacute": "í", "oacute": "ó", "uacute": "ú",
        "ntilde": "ñ", "uuml": "ü", "ouml": "ö", "auml": "ä", "ccedil": "ç",
    ]

    private static func entity(_ name: String) -> String? {
        guard name.hasPrefix("#") else { return namedEntities[name] }
        let body = name.dropFirst()
        let value: UInt32?
        if let first = body.first, first == "x" || first == "X" {
            value = UInt32(body.dropFirst(), radix: 16)
        } else {
            value = UInt32(body, radix: 10)
        }
        guard let value, value > 0, let scalar = Unicode.Scalar(value) else { return nil }
        return String(Character(scalar))
    }

    private static func tidyWhitespace(_ text: String, keepParagraphs: Bool) -> String {
        guard keepParagraphs else {
            return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                line.split(whereSeparator: { $0.isWhitespace && !$0.isNewline }).joined(separator: " ")
            }
        var paragraphs: [String] = []
        var current: [String] = []
        for line in lines {
            if line.isEmpty {
                if !current.isEmpty {
                    paragraphs.append(current.joined(separator: "\n"))
                    current = []
                }
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty { paragraphs.append(current.joined(separator: "\n")) }
        return paragraphs.joined(separator: "\n\n")
    }
}

// MARK: - Card picks

/// What goes on the Listen tab's card sections.
enum ListenPicks {
    /// A book counts as started after this much listening (the shelf's rule).
    static let startedAfter: TimeInterval = 30

    struct Book: Equatable {
        var id: String
        /// Navidrome's ISO 8601 "created" stamp.
        var created: String?
        var duration: TimeInterval
        var position: TimeInterval
        var finished: Bool

        var isStarted: Bool { !finished && position > ListenPicks.startedAfter }
    }

    /// "Audiobooks for You": books not started and not finished. The newest
    /// additions lead (up to half the cards), then a daily rotation of the
    /// rest, so the back of a big shelf gets a turn and the order holds all day.
    static func booksForYou(_ books: [Book], now: Date, limit: Int = 4, recentDays: Int = 30) -> [String] {
        guard limit > 0 else { return [] }
        let pool = books.filter { !$0.finished && !$0.isStarted }
        let cutoff = dayStamp(now.addingTimeInterval(-Double(recentDays) * 86_400))
        let recent = pool
            .filter { book in book.created.map { String($0.prefix(10)) >= cutoff } ?? false }
            .sorted { ($0.created ?? "") > ($1.created ?? "") }
            .prefix(max(1, limit / 2))
        var picked = recent.map(\.id)
        let taken = Set(picked)
        let day = dayNumber(now)
        let rest = pool
            .filter { !taken.contains($0.id) }
            .map { (book: $0, rank: dailyRank($0.id, day: day)) }
            .sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.book.id < $1.book.id }
        picked += rest.prefix(max(0, limit - picked.count)).map(\.book.id)
        return picked
    }

    /// "Quick Listens": short books not started, shortest first. Under five
    /// minutes is a sample or a stray file rather than a book.
    static func quickListens(
        _ books: [Book],
        excluding: Set<String>,
        limit: Int = 12,
        minLength: TimeInterval = 5 * 60,
        maxLength: TimeInterval = 4 * 3_600
    ) -> [String] {
        books
            .filter {
                !$0.finished && !$0.isStarted && !excluding.contains($0.id)
                    && $0.duration >= minLength && $0.duration < maxLength
            }
            .sorted { $0.duration != $1.duration ? $0.duration < $1.duration : $0.id < $1.id }
            .prefix(limit)
            .map(\.id)
    }

    struct Episode: Equatable {
        var show: String
        var published: Date?
        var played: Bool
        var isTrailer: Bool
    }

    /// "New Episodes": unplayed, newest first. The newest from each show
    /// comes first so one daily show can't fill the row; spare slots then
    /// take more from the same shows, up to `perShow` each.
    static func newEpisodes<Item>(
        _ items: [Item],
        now: Date,
        maxAge: TimeInterval = 60 * 86_400,
        perShow: Int = 2,
        limit: Int = 4,
        facts: (Item) -> Episode
    ) -> [Item] {
        guard limit > 0, perShow > 0 else { return [] }
        let oldest = now.addingTimeInterval(-maxAge)
        // Feeds with a fast clock (or scheduled posts) date items ahead.
        let latest = now.addingTimeInterval(86_400)
        let candidates = items.enumerated()
            .compactMap { index, item -> (index: Int, date: Date, show: String)? in
                let fact = facts(item)
                guard !fact.played, !fact.isTrailer,
                      let date = fact.published, date >= oldest, date <= latest else { return nil }
                return (index, date, fact.show)
            }
            .sorted { $0.date != $1.date ? $0.date > $1.date : $0.index < $1.index }

        var chosen: [Int] = []
        var perShowCount: [String: Int] = [:]
        for pass in 1...2 {
            for candidate in candidates where chosen.count < limit {
                let count = perShowCount[candidate.show, default: 0]
                let cap = pass == 1 ? 1 : perShow
                guard count < cap, !chosen.contains(candidate.index) else { continue }
                perShowCount[candidate.show] = count + 1
                chosen.append(candidate.index)
            }
        }
        let order = Dictionary(uniqueKeysWithValues: candidates.enumerated().map { ($1.index, $0) })
        return chosen
            .sorted { (order[$0] ?? 0) < (order[$1] ?? 0) }
            .map { items[$0] }
    }

    /// Finished, or close enough (the player's 95% rule).
    static func isPlayed(position: TimeInterval, duration: TimeInterval?, completed: Bool) -> Bool {
        if completed { return true }
        guard let duration, duration > 0 else { return false }
        return position >= duration * 0.95
    }

    /// Stable per-day order (FNV-1a). Swift's `hashValue` changes every launch.
    static func dailyRank(_ id: String, day: Int) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in "\(day)|\(id)".utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }

    static func dayNumber(_ date: Date) -> Int {
        Int((date.timeIntervalSince1970 / 86_400).rounded(.down))
    }

    /// "yyyy-MM-dd" in UTC, the head of Navidrome's created stamps.
    static func dayStamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
#endif
