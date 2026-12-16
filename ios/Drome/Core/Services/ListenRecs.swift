import Foundation
import NaturalLanguage

/// Shows and audiobooks to try next, from Apple's public directory: the
/// charts in the genres a listener already follows, and more by the authors
/// they listen to. Requests carry a genre, an author's name or Apple ids,
/// never who is asking.
enum ListenRecs {
    typealias Fetch = @Sendable (URL) async throws -> Data

    struct HTTPStatus: Error {
        let code: Int
    }

    static let liveFetch: Fetch = { url in
        let request = URLRequest(url: url, timeoutInterval: 15)
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw HTTPStatus(code: code) }
        return data
    }

    // MARK: Results

    struct Podcast: Codable, Equatable, Sendable, Identifiable {
        var id: String { appleID }
        var appleID: String
        var title: String
        var author: String?
        var summary: String?
        var artworkURL: String?
        var genre: String?
        var feedURL: String
        var link: String?
        /// Why it's here ("Popular in True Crime").
        var reason: String
    }

    struct Book: Codable, Equatable, Sendable, Identifiable {
        var id: String { appleID }
        var appleID: String
        var title: String
        var author: String
        /// Apple's blurb, in HTML.
        var summary: String?
        var artworkURL: String?
        var genre: String?
        var year: Int?
        var link: String?
        /// Why it's here ("More by Ann Leckie", "Popular in Romance").
        var reason: String
    }

    struct PodcastPicks: Codable, Equatable, Sendable {
        /// From the listener's own genres, not the general chart.
        var personal: Bool
        var shows: [Podcast]
    }

    struct BookPicks: Codable, Equatable, Sendable {
        var personal: Bool
        var books: [Book]
    }

    // MARK: What the listener has

    struct FollowedShow: Equatable, Sendable {
        var title: String
        var feedURL: String
        var category: String?
        /// An episode in progress or played lately.
        var active = false
    }

    struct OwnedBook: Equatable, Sendable {
        var title: String
        var author: String?
        var genre: String?
        /// How far in, 0…1.
        var listened: Double = 0
        var finished = false
    }

    // MARK: Podcasts

    static let podcastLimit = 15

    /// The top genres among followed shows (shows listened to lately count
    /// twice), as Apple genre ids. Empty when nothing maps to a genre.
    static func podcastGenres(_ shows: [FollowedShow], limit: Int = 3) -> [Int] {
        var score: [Int: Int] = [:]
        var firstSeen: [Int: Int] = [:]
        for (index, show) in shows.enumerated() {
            guard let genre = show.category.flatMap(AppleGenres.podcastGenre(named:)) else { continue }
            score[genre, default: 0] += show.active ? 2 : 1
            if firstSeen[genre] == nil { firstSeen[genre] = index }
        }
        return score.keys
            .sorted { a, b in
                if score[a] != score[b] { return score[a, default: 0] > score[b, default: 0] }
                return firstSeen[a, default: 0] < firstSeen[b, default: 0]
            }
            .prefix(limit)
            .map { $0 }
    }

    /// Changes when the shows to look for would: other genres, another store.
    static func podcastSignature(_ shows: [FollowedShow], country: String) -> String {
        let genres = podcastGenres(shows)
        return country + ":" + (genres.isEmpty ? "top" : genres.map(String.init).joined(separator: ","))
    }

    /// Popular shows in the listener's genres that they don't follow, taking
    /// turns between genres. With no genre to go on, the general chart.
    /// Nil when Apple couldn't be reached at all.
    static func podcasts(
        following shows: [FollowedShow],
        dismissed: Set<String>,
        country: String,
        fetch: @escaping Fetch = liveFetch
    ) async -> PodcastPicks? {
        let genres = podcastGenres(shows)
        let followedTitles = Set(shows.map { titleKey($0.title) }.filter { !$0.isEmpty })
        let followedFeeds = Set(shows.map { feedKey($0.feedURL) })

        var queues: [[(ChartEntry, String)]] = []
        var reached = false
        let charts: [Int?] = genres.isEmpty ? [nil] : genres.map { Optional($0) }
        await withTaskGroup(of: (Int, [ChartEntry]?).self) { group in
            for (index, genre) in charts.enumerated() {
                group.addTask {
                    (index, await chart(.podcasts, genre: genre, country: country, limit: 50, fetch: fetch))
                }
            }
            var answers = [[ChartEntry]?](repeating: nil, count: charts.count)
            for await (index, entries) in group {
                answers[index] = entries
            }
            for (index, entries) in answers.enumerated() {
                guard let entries else { continue }
                reached = true
                let genreName = charts[index].flatMap(AppleGenres.podcastName)
                queues.append(entries.compactMap { entry in
                    guard !dismissed.contains(entry.appleID),
                          !followedTitles.contains(titleKey(entry.title))
                    else { return nil }
                    let reason = genreName.map { "Popular in \($0)" } ?? entry.genre ?? "Popular"
                    return (entry, reason)
                })
            }
        }
        guard reached else { return nil }

        var seen = Set<String>()
        let candidates = takeTurns(queues).filter { seen.insert($0.0.appleID).inserted }.prefix(podcastLimit + 10)
        guard !candidates.isEmpty else { return PodcastPicks(personal: !genres.isEmpty, shows: []) }

        // Charts name shows; subscribing needs the feed.
        guard let url = lookupURL(ids: candidates.map { $0.0.appleID }, country: country),
              let data = try? await fetch(url)
        else { return nil }
        let feeds = parseFeeds(data)
        var shows: [Podcast] = []
        for (entry, reason) in candidates {
            guard let feed = feeds[entry.appleID],
                  !followedFeeds.contains(feedKey(feed)),
                  !dismissed.contains(feed)
            else { continue }
            shows.append(Podcast(
                appleID: entry.appleID, title: entry.title, author: entry.artist, summary: entry.summary,
                artworkURL: entry.artworkURL.map { artwork($0, side: 600) }, genre: entry.genre,
                feedURL: feed, link: entry.link, reason: reason))
            if shows.count >= podcastLimit { break }
        }
        return PodcastPicks(personal: !genres.isEmpty, shows: shows)
    }

    // MARK: Books

    static let bookLimit = 16

    /// Authors worth more of, by how much of them the listener has heard:
    /// finished books count most, started ones next, untouched ones a little.
    static func bookAuthors(_ owned: [OwnedBook], limit: Int = 4) -> [String] {
        var score: [String: Double] = [:]
        var spelled: [String: String] = [:]
        var firstSeen: [String: Int] = [:]
        for (index, book) in owned.enumerated() {
            guard let name = book.author.flatMap(primaryAuthor) else { continue }
            let key = name.lowercased()
            score[key, default: 0] += weight(book)
            if spelled[key] == nil { spelled[key] = name }
            if firstSeen[key] == nil { firstSeen[key] = index }
        }
        return score.keys
            .sorted { a, b in
                if score[a] != score[b] { return score[a, default: 0] > score[b, default: 0] }
                return firstSeen[a, default: 0] < firstSeen[b, default: 0]
            }
            .prefix(limit)
            .compactMap { spelled[$0] }
    }

    static func bookSignature(_ owned: [OwnedBook], country: String) -> String {
        let authors = bookAuthors(owned).map { $0.lowercased() }
        let genres = libraryGenres(owned).map(String.init)
        return country + ":" + authors.joined(separator: "|") + ":" + genres.joined(separator: ",")
    }

    /// More by the listener's authors, then the chart in their top genres,
    /// leaving out what's already on the shelf. Nil when Apple couldn't be
    /// reached at all.
    static func books(
        owned: [OwnedBook],
        dismissed: Set<String>,
        country: String,
        language: String = preferredLanguage(),
        fetch: @escaping Fetch = liveFetch
    ) async -> BookPicks? {
        let authors = bookAuthors(owned)
        let shelf = OwnedTitles(owned.map(\.title))
        var genreScore: [Int: Double] = [:]
        for book in owned {
            if let genre = book.genre.flatMap(AppleGenres.audiobookGenre(named:)) {
                genreScore[genre, default: 0] += weight(book)
            }
        }
        let ownedWeight = Dictionary(
            owned.map { (titleKey($0.title), weight($0)) }, uniquingKeysWith: max)

        var reached = false
        var authorQueues: [[(SearchBook, String)]] = []
        await withTaskGroup(of: (Int, [SearchBook]?).self) { group in
            for (index, author) in authors.enumerated() {
                group.addTask {
                    guard let url = authorSearchURL(author, country: country),
                          let data = try? await fetch(url)
                    else { return (index, nil) }
                    return (index, parseAuthorSearch(data))
                }
            }
            var answers = [[SearchBook]?](repeating: nil, count: authors.count)
            for await (index, found) in group {
                answers[index] = found
            }
            for (index, found) in answers.enumerated() {
                guard let found else { continue }
                reached = true
                let author = authors[index]
                var queue: [(SearchBook, String)] = []
                for book in found where isByAuthor(book.author, author) {
                    if shelf.contains(book.title) {
                        // What the listener owns says which genres they like.
                        if let genre = book.genre.flatMap(AppleGenres.audiobookGenre(named:)) {
                            genreScore[genre, default: 0] += ownedWeight[titleKey(book.title)] ?? 1
                        }
                        continue
                    }
                    guard !dismissed.contains(book.appleID), !isBundle(book.title),
                          !isOtherLanguage(book.summary, than: language)
                    else { continue }
                    queue.append((book, "More by \(author)"))
                }
                authorQueues.append(Array(queue.prefix(4)))
            }
        }

        let genres = genreScore.keys
            .sorted { a, b in
                if genreScore[a] != genreScore[b] { return genreScore[a, default: 0] > genreScore[b, default: 0] }
                return a < b
            }
            .prefix(2)
        let charts: [Int?] = genres.isEmpty && authorQueues.allSatisfy(\.isEmpty) ? [nil] : genres.map { Optional($0) }
        var chartQueues: [[(SearchBook, String)]] = []
        await withTaskGroup(of: (Int, [ChartEntry]?).self) { group in
            for (index, genre) in charts.enumerated() {
                group.addTask {
                    (index, await chart(.audiobooks, genre: genre, country: country, limit: 50, fetch: fetch))
                }
            }
            var answers = [[ChartEntry]?](repeating: nil, count: charts.count)
            for await (index, entries) in group {
                answers[index] = entries
            }
            for (index, entries) in answers.enumerated() {
                guard let entries else { continue }
                reached = true
                let genreName = charts[index].flatMap(AppleGenres.audiobookName)
                let queue = entries.compactMap { entry -> (SearchBook, String)? in
                    // A chart lists every book of a hit series; only the
                    // first is somewhere to start.
                    guard !dismissed.contains(entry.appleID), !shelf.contains(entry.title), !isBundle(entry.title),
                          (seriesNumber(entry.title) ?? 1) <= 1,
                          !isOtherLanguage(entry.summary, than: language)
                    else { return nil }
                    let book = SearchBook(
                        appleID: entry.appleID, title: entry.title, author: entry.artist ?? "",
                        summary: entry.summary, artworkURL: entry.artworkURL, genre: entry.genre,
                        year: entry.year, link: entry.link)
                    return (book, genreName.map { "Popular in \($0)" } ?? "Popular audiobook")
                }
                chartQueues.append(Array(queue.prefix(8)))
            }
        }
        guard reached else { return nil }

        // Two of the listener's authors, then one from the charts.
        let fromAuthors = takeTurns(authorQueues)
        let fromCharts = takeTurns(chartQueues)
        var picks: [(SearchBook, String)] = []
        var a = 0, c = 0
        while a < fromAuthors.count || c < fromCharts.count {
            for _ in 0..<2 where a < fromAuthors.count {
                picks.append(fromAuthors[a])
                a += 1
            }
            if c < fromCharts.count {
                picks.append(fromCharts[c])
                c += 1
            }
        }
        var seenIDs = Set<String>()
        var seenTitles = Set<String>()
        var books: [Book] = []
        for (book, reason) in picks {
            let key = mainTitleKey(book.title)
            guard seenIDs.insert(book.appleID).inserted, key.isEmpty || seenTitles.insert(key).inserted else { continue }
            books.append(Book(
                appleID: book.appleID, title: book.title, author: book.author, summary: book.summary,
                artworkURL: book.artworkURL.map { artwork($0, side: 600) }, genre: book.genre,
                year: book.year, link: book.link, reason: reason))
            if books.count >= bookLimit { break }
        }
        return BookPicks(personal: !authors.isEmpty || !genres.isEmpty, books: books)
    }

    static func libraryGenres(_ owned: [OwnedBook], limit: Int = 2) -> [Int] {
        var score: [Int: Double] = [:]
        for book in owned {
            if let genre = book.genre.flatMap(AppleGenres.audiobookGenre(named:)) {
                score[genre, default: 0] += weight(book)
            }
        }
        return score.keys
            .sorted { a, b in
                if score[a] != score[b] { return score[a, default: 0] > score[b, default: 0] }
                return a < b
            }
            .prefix(limit)
            .map { $0 }
    }

    static func weight(_ book: OwnedBook) -> Double {
        if book.finished || book.listened >= 0.97 { return 3 }
        if book.listened > 0.02 { return 1.5 + book.listened }
        return 0.5
    }

    /// The first author in a library's author tag: "Brandon Sanderson,
    /// Michael Kramer" → "Brandon Sanderson"; "Sanderson, Brandon" →
    /// "Brandon Sanderson".
    static func primaryAuthor(_ raw: String) -> String? {
        var text = raw
        for separator in [";", "/", " & ", " and ", " feat. ", " with "] {
            text = text.replacingOccurrences(of: separator, with: "\u{1F}", options: .caseInsensitive)
        }
        let groups = text.split(separator: "\u{1F}")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let first = groups.first else { return nil }
        let parts = first.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let lead = parts.first else { return nil }
        // "Sanderson, Brandon": a surname, then a first name.
        if parts.count == 2, !lead.contains(" "), parts[1].split(separator: " ").count <= 2,
           !["jr", "jr.", "sr", "sr.", "ii", "iii", "phd"].contains(parts[1].lowercased()) {
            return "\(parts[1]) \(lead)"
        }
        let unknown: Set<String> = ["unknown", "unknown author", "various", "various authors", "anonymous"]
        return unknown.contains(lead.lowercased()) ? nil : lead
    }

    /// Every longer word of the author's name is in Apple's credit, so
    /// "J.R.R. Tolkien" matches "J. R. R. Tolkien" and co-written books count.
    static func isByAuthor(_ credit: String, _ author: String) -> Bool {
        let wanted = words(author).filter { $0.count >= 3 }
        guard !wanted.isEmpty else { return false }
        let have = Set(words(credit))
        return wanted.allSatisfy(have.contains)
    }

    static func isBundle(_ title: String) -> Bool {
        let key = " " + words(title).joined(separator: " ") + " "
        let markers = [" box set ", " boxed set ", " boxset ", " omnibus ", " bundle ", " collection ",
                       " books 1 ", " summary of ", " study guide "]
        if markers.contains(where: key.contains) { return true }
        // "Books 1-3"
        return key.range(of: #" books \d+ \d+ "#, options: .regularExpression) != nil
    }

    /// "This Inevitable Ruin: Dungeon Crawler Carl, Book 7" → 7.
    static func seriesNumber(_ title: String) -> Int? {
        let lowered = title.lowercased()
        let numbered = [#"\bbook\s+\d{1,3}\b"#, #"\bvol(ume)?\.?\s+\d{1,3}\b"#, #"\bpart\s+\d{1,3}\b"#, #"#\d{1,3}\b"#]
        for pattern in numbered {
            if let range = lowered.range(of: pattern, options: .regularExpression),
               let number = Int(lowered[range].filter(\.isNumber)) {
                return number
            }
        }
        let spelled = ["one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10]
        if let range = lowered.range(of: #"\bbook (one|two|three|four|five|six|seven|eight|nine|ten)\b"#, options: .regularExpression),
           let word = lowered[range].split(separator: " ").last {
            return spelled[String(word)]
        }
        return nil
    }

    /// The listener's language: "en" from "en-GB".
    static func preferredLanguage() -> String {
        let first = Locale.preferredLanguages.first ?? "en"
        return String(first.prefix { $0 != "-" && $0 != "_" }).lowercased()
    }

    /// Apple's blurb is plainly in another language: an English search for
    /// Gillian Flynn also finds "Perdida", Gone Girl in Spanish.
    static func isOtherLanguage(_ text: String?, than language: String) -> Bool {
        guard let text else { return false }
        let plain = text.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        guard plain.count >= 60 else { return false }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(plain.prefix(600)))
        guard let (top, confidence) = recognizer.languageHypotheses(withMaximum: 1).first,
              confidence >= 0.8
        else { return false }
        let found = top.rawValue.lowercased()
        return found != language && !found.hasPrefix(language + "-")
    }

    // MARK: Titles

    /// Shelf titles in the forms worth comparing: whole, and each part split
    /// at ":" or " - " ("01 - The Way of Kings", "Mistborn: The Final Empire").
    struct OwnedTitles {
        private var keys: Set<String> = []

        init(_ titles: [String]) {
            for title in titles {
                keys.formUnion(ListenRecs.titleKeys(title))
            }
        }

        func contains(_ title: String) -> Bool {
            !keys.isDisjoint(with: ListenRecs.titleKeys(title))
        }
    }

    static func titleKeys(_ title: String) -> Set<String> {
        var out = Set<String>()
        let whole = titleKey(title)
        if !whole.isEmpty { out.insert(whole) }
        let cleaned = stripBrackets(title)
        for part in cleaned.components(separatedBy: CharacterSet(charactersIn: ":")).flatMap({ $0.components(separatedBy: " - ") }) {
            let key = titleKey(part)
            // A bare number, "Book 2" or "A Novel" says nothing about which
            // book it is.
            guard key.count >= 3, key.contains(where: \.isLetter), !isSeriesMarker(key),
                  !genericParts.contains(key)
            else { continue }
            out.insert(key)
        }
        return out
    }

    /// Subtitles that many books share.
    static let genericParts: Set<String> = [
        "novel", "novella", "memoir", "thriller", "mystery", "romance", "story", "stories",
        "short stories", "audiobook", "audio", "dramatized adaptation", "original", "edition",
        "special edition", "anniversary edition", "illustrated", "complete", "unabridged",
        "abridged", "true story", "biography", "fantasy", "horror", "graphic audio",
    ]

    /// Lowercased words without accents, brackets ("(Unabridged)"), a
    /// leading or trailing "The"/"A"/"An", or "A Novel".
    static func titleKey(_ title: String) -> String {
        var parts = words(stripBrackets(title))
        let noise: Set<String> = ["unabridged", "abridged"]
        parts.removeAll { noise.contains($0) }
        if parts.count > 2, parts.suffix(2) == ["a", "novel"] { parts.removeLast(2) }
        if parts.count > 1, ["the", "a", "an"].contains(parts[0]) { parts.removeFirst() }
        if parts.count > 1, ["the", "a", "an"].contains(parts[parts.count - 1]) { parts.removeLast() }
        return parts.joined(separator: " ")
    }

    /// The title before any subtitle, for spotting one book listed twice.
    static func mainTitleKey(_ title: String) -> String {
        let cleaned = stripBrackets(title)
        let main = cleaned.components(separatedBy: ":").first ?? cleaned
        return titleKey(main)
    }

    static func isSeriesMarker(_ key: String) -> Bool {
        key.range(of: #"^(book|volume|vol|part|episode|season)( \d+| one| two| three)?$"#, options: .regularExpression) != nil
    }

    static func stripBrackets(_ text: String) -> String {
        text.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
    }

    static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "&", with: " and ")
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }

    static func feedKey(_ url: String) -> String {
        var key = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for scheme in ["https://", "http://"] where key.hasPrefix(scheme) {
            key.removeFirst(scheme.count)
        }
        if key.hasPrefix("www.") { key.removeFirst(4) }
        while key.hasSuffix("/") { key.removeLast() }
        return key
    }

    // MARK: Turn-taking

    /// One from each queue in turn: [a1, b1, c1, a2, b2, …].
    static func takeTurns<T>(_ queues: [[T]]) -> [T] {
        var out: [T] = []
        let longest = queues.map(\.count).max() ?? 0
        for index in 0..<longest {
            for queue in queues where index < queue.count {
                out.append(queue[index])
            }
        }
        return out
    }

    // MARK: Apple endpoints

    enum ChartKind: String, Sendable {
        case podcasts = "toppodcasts"
        case audiobooks = "topaudiobooks"
    }

    /// The App Store country for this device, "us" when it isn't a plain
    /// two-letter region.
    static func storefront(_ locale: Locale = .current) -> String {
        let region = locale.region?.identifier.lowercased() ?? "us"
        return region.count == 2 && region.allSatisfy({ $0.isASCII && $0.isLetter }) ? region : "us"
    }

    static func chartURL(_ kind: ChartKind, genre: Int?, country: String, limit: Int) -> URL? {
        var path = "https://itunes.apple.com/\(country)/rss/\(kind.rawValue)/limit=\(max(1, min(limit, 100)))"
        if let genre { path += "/genre=\(genre)" }
        return URL(string: path + "/json")
    }

    static func lookupURL(ids: [String], country: String) -> URL? {
        guard !ids.isEmpty else { return nil }
        var components = URLComponents(string: "https://itunes.apple.com/lookup")
        components?.queryItems = [
            URLQueryItem(name: "id", value: ids.joined(separator: ",")),
            URLQueryItem(name: "entity", value: "podcast"),
            URLQueryItem(name: "country", value: country),
        ]
        return components?.url
    }

    static func authorSearchURL(_ author: String, country: String, limit: Int = 30) -> URL? {
        var components = URLComponents(string: "https://itunes.apple.com/search")
        components?.queryItems = [
            URLQueryItem(name: "term", value: author),
            URLQueryItem(name: "media", value: "audiobook"),
            URLQueryItem(name: "entity", value: "audiobook"),
            URLQueryItem(name: "attribute", value: "authorTerm"),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "country", value: country),
        ]
        return components?.url
    }

    /// A chart from this device's store, else the US one (Apple answers 400
    /// for a country without a store). Nil when neither answered.
    static func chart(_ kind: ChartKind, genre: Int?, country: String, limit: Int, fetch: Fetch) async -> [ChartEntry]? {
        var answered = false
        for store in country == "us" ? ["us"] : [country, "us"] {
            guard let url = chartURL(kind, genre: genre, country: store, limit: limit),
                  let data = try? await fetch(url)
            else { continue }
            answered = true
            let entries = parseChart(data)
            if !entries.isEmpty { return entries }
        }
        return answered ? [] : nil
    }

    /// Apple's artwork at another size: ".../170x170bb.png" → ".../600x600bb.png".
    static func artwork(_ url: String, side: Int) -> String {
        url.replacingOccurrences(
            of: #"/\d+x\d+(bb|cc|sr)?\.(png|jpg|jpeg|webp)$"#,
            with: "/\(side)x\(side)bb.$2",
            options: .regularExpression)
    }

    // MARK: Parsing

    struct ChartEntry: Equatable, Sendable {
        var appleID: String
        var title: String
        var artist: String?
        var summary: String?
        var artworkURL: String?
        var genre: String?
        var link: String?
        var year: Int?
    }

    struct SearchBook: Equatable, Sendable {
        var appleID: String
        var title: String
        var author: String
        var summary: String?
        var artworkURL: String?
        var genre: String?
        var year: Int?
        var link: String?
    }

    /// Apple's legacy RSS charts. One entry comes as an object rather than a
    /// list, and audiobooks carry a list of links where podcasts carry one.
    static func parseChart(_ data: Data) -> [ChartEntry] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let feed = root["feed"] as? [String: Any]
        else { return [] }
        let raw: [[String: Any]]
        if let list = feed["entry"] as? [[String: Any]] {
            raw = list
        } else if let one = feed["entry"] as? [String: Any] {
            raw = [one]
        } else {
            return []
        }
        return raw.compactMap(chartEntry)
    }

    private static func chartEntry(_ entry: [String: Any]) -> ChartEntry? {
        let idAttributes = (entry["id"] as? [String: Any])?["attributes"] as? [String: Any]
        guard let id = idAttributes?["im:id"] as? String, !id.isEmpty,
              let title = label(entry["im:name"])
        else { return nil }
        let images = entry["im:image"] as? [[String: Any]] ?? []
        let artwork = images.last.flatMap { $0["label"] as? String }
        let category = (entry["category"] as? [String: Any])?["attributes"] as? [String: Any]
        let links = entry["link"] as? [[String: Any]] ?? (entry["link"] as? [String: Any]).map { [$0] } ?? []
        let page = links
            .compactMap { $0["attributes"] as? [String: Any] }
            .first { ($0["rel"] as? String) == "alternate" }?["href"] as? String
        return ChartEntry(
            appleID: id, title: title, artist: label(entry["im:artist"]), summary: label(entry["summary"]),
            artworkURL: artwork, genre: category?["label"] as? String, link: page,
            year: label(entry["im:releaseDate"]).flatMap(year))
    }

    private static func label(_ value: Any?) -> String? {
        guard let text = (value as? [String: Any])?["label"] as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Apple id → feed URL, from a lookup.
    static func parseFeeds(_ data: Data) -> [String: String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = root["results"] as? [[String: Any]]
        else { return [:] }
        var feeds: [String: String] = [:]
        for result in results {
            guard let feed = result["feedUrl"] as? String,
                  feed.hasPrefix("https://") || feed.hasPrefix("http://"),
                  let id = appleID(result["collectionId"])
            else { continue }
            feeds[id] = feed
        }
        return feeds
    }

    static func parseAuthorSearch(_ data: Data) -> [SearchBook] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = root["results"] as? [[String: Any]]
        else { return [] }
        return results.compactMap { result in
            guard let id = appleID(result["collectionId"]),
                  let title = (result["collectionName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty,
                  let author = result["artistName"] as? String
            else { return nil }
            return SearchBook(
                appleID: id, title: title, author: author,
                summary: result["description"] as? String,
                artworkURL: (result["artworkUrl100"] as? String) ?? (result["artworkUrl60"] as? String),
                genre: result["primaryGenreName"] as? String,
                year: (result["releaseDate"] as? String).flatMap(year),
                link: result["collectionViewUrl"] as? String)
        }
    }

    private static func appleID(_ value: Any?) -> String? {
        if let number = value as? NSNumber { return number.stringValue }
        if let text = value as? String, !text.isEmpty { return text }
        return nil
    }

    static func year(_ date: String) -> Int? {
        guard date.count >= 4, let year = Int(date.prefix(4)), (1000...3000).contains(year) else { return nil }
        return year
    }
}

// MARK: - Apple genres

/// Apple's podcast and audiobook genres by name. Feeds name categories the
/// way Apple does ("Society & Culture"), sometimes in an older spelling
/// ("News & Politics"); library tags are looser ("Sci-Fi", "Thriller").
enum AppleGenres {
    static func key(_ name: String) -> String {
        ListenRecs.words(name.replacingOccurrences(of: "&amp;", with: "&")).joined(separator: " ")
    }

    static func podcastGenre(named name: String) -> Int? {
        podcastIDs[key(name)]
    }

    static func podcastName(_ id: Int) -> String? {
        podcastNames[id]
    }

    static func audiobookGenre(named name: String) -> Int? {
        audiobookIDs[key(name)]
    }

    static func audiobookName(_ id: Int) -> String? {
        audiobookNames[id]
    }

    static let podcastNames: [Int: String] = [
        1301: "Arts", 1482: "Books", 1402: "Design", 1459: "Fashion & Beauty", 1306: "Food",
        1405: "Performing Arts", 1406: "Visual Arts",
        1321: "Business", 1410: "Careers", 1493: "Entrepreneurship", 1412: "Investing", 1491: "Management",
        1492: "Marketing", 1494: "Non-Profit",
        1303: "Comedy", 1496: "Comedy Interviews", 1495: "Improv", 1497: "Stand-Up",
        1304: "Education", 1501: "Courses", 1499: "How To", 1498: "Language Learning", 1500: "Self-Improvement",
        1483: "Fiction", 1486: "Comedy Fiction", 1484: "Drama", 1485: "Science Fiction",
        1511: "Government",
        1512: "Health & Fitness", 1513: "Alternative Health", 1514: "Fitness", 1518: "Medicine",
        1517: "Mental Health", 1515: "Nutrition", 1516: "Sexuality",
        1487: "History",
        1305: "Kids & Family", 1519: "Education for Kids", 1521: "Parenting", 1522: "Pets & Animals",
        1520: "Stories for Kids",
        1502: "Leisure", 1510: "Animation & Manga", 1503: "Automotive", 1504: "Aviation", 1506: "Crafts",
        1507: "Games", 1505: "Hobbies", 1508: "Home & Garden", 1509: "Video Games",
        1310: "Music", 1523: "Music Commentary", 1524: "Music History", 1525: "Music Interviews",
        1489: "News", 1490: "Business News", 1526: "Daily News", 1531: "Entertainment News",
        1530: "News Commentary", 1527: "Politics", 1529: "Sports News", 1528: "Tech News",
        1314: "Religion & Spirituality", 1438: "Buddhism", 1439: "Christianity", 1463: "Hinduism", 1440: "Islam",
        1441: "Judaism", 1532: "Religion", 1444: "Spirituality",
        1533: "Science", 1538: "Astronomy", 1539: "Chemistry", 1540: "Earth Sciences", 1541: "Life Sciences",
        1536: "Mathematics", 1534: "Natural Sciences", 1537: "Nature", 1542: "Physics", 1535: "Social Sciences",
        1324: "Society & Culture", 1543: "Documentary", 1302: "Personal Journals", 1443: "Philosophy",
        1320: "Places & Travel", 1544: "Relationships",
        1545: "Sports", 1549: "Baseball", 1548: "Basketball", 1554: "Cricket", 1560: "Fantasy Sports",
        1547: "Football", 1553: "Golf", 1550: "Hockey", 1552: "Rugby", 1551: "Running", 1546: "Soccer",
        1558: "Swimming", 1556: "Tennis", 1557: "Volleyball", 1559: "Wilderness", 1555: "Wrestling",
        1309: "TV & Film", 1562: "After Shows", 1564: "Film History", 1565: "Film Interviews",
        1563: "Film Reviews", 1561: "TV Reviews",
        1318: "Technology",
        1488: "True Crime",
    ]

    private static let podcastIDs: [String: Int] = {
        var ids: [String: Int] = [:]
        for (id, name) in podcastNames { ids[key(name)] = id }
        // Apple's names before the 2019 shuffle, still in plenty of feeds.
        let older: [String: Int] = [
            "News & Politics": 1489, "Games & Hobbies": 1502, "Science & Medicine": 1533,
            "Sports & Recreation": 1545, "Government & Organizations": 1511, "Health": 1512,
            "Tech": 1318, "Gadgets": 1318, "Podcasting": 1318, "Software How-To": 1318,
            "Literature": 1482, "Self-Help": 1500, "Professional": 1321, "Amateur": 1505,
            "Video Games & Gaming": 1509, "Personal Finance": 1412, "Natural Science": 1534,
            "Social Science": 1535, "Higher Education": 1304, "K-12": 1304,
        ]
        for (name, id) in older { ids[key(name)] = id }
        return ids
    }()

    static let audiobookNames: [Int: String] = [
        50000041: "Arts & Entertainment", 50000042: "Biographies & Memoirs",
        50000043: "Business & Personal Finance", 50000045: "Classics", 50000046: "Comedy",
        50000047: "Drama & Poetry", 50000040: "Fiction", 50000049: "History",
        50000044: "Kids & Young Adults", 50000050: "Languages", 50000093: "Light Novels",
        50000051: "Mysteries & Thrillers", 50000052: "Nonfiction", 50000053: "Religion & Spirituality",
        50000069: "Romance", 50000055: "Sci-Fi & Fantasy", 50000054: "Science & Nature",
        50000056: "Self-Development", 50000057: "Sports & Outdoors", 50000058: "Technology",
        50000059: "Travel & Adventure",
    ]

    private static let audiobookIDs: [String: Int] = {
        var ids: [String: Int] = [:]
        for (id, name) in audiobookNames { ids[key(name)] = id }
        // How libraries tag them.
        let tags: [Int: [String]] = [
            50000055: ["Fantasy", "Science Fiction", "Sci-Fi", "SciFi", "SF", "Science Fiction & Fantasy",
                       "Epic Fantasy", "Urban Fantasy", "High Fantasy", "Space Opera", "LitRPG", "Dystopian",
                       "Speculative Fiction", "Cyberpunk", "Progression Fantasy"],
            50000051: ["Mystery", "Mysteries", "Thriller", "Thrillers", "Crime", "Suspense", "Horror",
                       "Detective", "Mystery & Thriller", "Mystery, Thriller & Suspense", "Crime Fiction",
                       "Psychological Thriller", "Cozy Mystery"],
            50000042: ["Biography", "Biographies", "Memoir", "Memoirs", "Autobiography", "Biography & Memoir"],
            50000043: ["Business", "Finance", "Economics", "Personal Finance", "Money", "Leadership",
                       "Entrepreneurship", "Investing"],
            50000045: ["Classic", "Classic Literature", "Classic Fiction"],
            50000046: ["Humor", "Humour", "Comedy & Humor", "Satire"],
            50000047: ["Poetry", "Drama", "Plays", "Theater", "Theatre"],
            50000040: ["Literary Fiction", "General Fiction", "Historical Fiction", "Contemporary Fiction",
                       "Literature", "Novel", "Novels", "Women's Fiction", "Literature & Fiction", "Short Stories"],
            50000049: ["World History", "Military History", "Historical"],
            50000044: ["Kids", "Children", "Children's", "Childrens", "Young Adult", "YA", "Teen",
                       "Teens", "Middle Grade", "Juvenile", "Juvenile Fiction"],
            50000050: ["Language", "Language Learning"],
            50000052: ["Non-Fiction", "Non Fiction", "True Crime", "Politics", "Essays", "Current Affairs",
                       "Social Science", "Philosophy"],
            50000053: ["Religion", "Spirituality", "Christian", "Christianity", "Faith", "Buddhism"],
            50000069: ["Romantasy", "Romantic Comedy", "Contemporary Romance", "Historical Romance"],
            50000054: ["Science", "Nature", "Popular Science", "Physics", "Biology", "Astronomy", "Mathematics"],
            50000056: ["Self-Help", "Self Help", "Self-Improvement", "Personal Development", "Psychology",
                       "Health", "Wellness", "Health & Wellness", "Productivity", "Mindfulness", "Relationships"],
            50000057: ["Sports", "Outdoors", "Sport"],
            50000058: ["Tech", "Computers", "Computing", "Programming", "Science & Technology"],
            50000059: ["Travel", "Adventure", "Action & Adventure"],
            50000041: ["Arts", "Art", "Music", "Film", "Entertainment", "Performing Arts"],
            50000093: ["Light Novel"],
        ]
        for (id, names) in tags {
            for name in names { ids[key(name)] = id }
        }
        return ids
    }()
}
