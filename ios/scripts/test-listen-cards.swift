import Foundation

// Listen tab cover cards: feed HTML to text, book blurb search / parsing /
// caching (with stubbed network), meta lines, and which books and episodes
// get cards. Compiled with the real BookBlurbs.swift (-D LISTEN_CARDS_TESTS).

/// Answers every request from `handler`; nil fails it like a dropped connection.
final class StubProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _handler: ((URLRequest) -> (Int, String)?)?
    private static var _requests: [URL] = []

    static func reset(_ handler: @escaping (URLRequest) -> (Int, String)?) {
        lock.lock()
        _handler = handler
        _requests = []
        lock.unlock()
    }

    static var requests: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    static func count(host: String) -> Int {
        requests.filter { $0.host == host }.count
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.lock.lock()
        Self._requests.append(url)
        let handler = Self._handler
        Self.lock.unlock()
        guard let (status, body) = handler?(request),
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@main
struct ListenCardsTests {
    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        if condition {
            print("  ok  \(message)")
        } else {
            failures += 1
            print("  FAIL \(message)")
        }
    }

    static func equal<T: Equatable>(_ got: T, _ want: T, _ message: String) {
        check(got == want, got == want ? message : "\(message) — got \(got), want \(want)")
    }

    static let appleKings = """
    {"resultCount":2,"results":[
     {"wrapperType":"audiobook","collectionName":"Words of Radiance (Unabridged)","artistName":"Brandon Sanderson",
      "description":"<b>Book two.</b> A different book entirely, long enough to count as a description.",
      "releaseDate":"2014-03-04T08:00:00Z"},
     {"wrapperType":"audiobook","collectionName":"The Way of Kings (Unabridged)","artistName":"Brandon Sanderson",
      "description":"<b>From #1 <i>New York Times</i> bestselling author Brandon Sanderson.</b><br /><br />Roshar is a world of stone and storms. Uncanny tempests of incredible power sweep across the rocky terrain. Animals hide in shells, trees pull in branches, and grass retracts into the soilless ground.",
      "releaseDate":"2010-08-31T07:00:00Z"}
    ]}
    """

    static let googleHailMary = """
    {"items":[{"volumeInfo":{"title":"Project Hail Mary","authors":["Andy Weir"],
     "description":"Ryland Grace is the sole survivor on a desperate, last-chance mission&#8212;and if he fails, humanity and the earth itself will perish.",
     "publishedDate":"2021-05-04"}}]}
    """

    static let appleEmpty = #"{"resultCount":0,"results":[]}"#

    static func main() async {
        htmlToText()
        blurbText()
        search()
        parsing()
        metaLines()
        bookPicks()
        episodePicks()
        await blurbCache()

        print(failures == 0 ? "\nAll listen card tests passed." : "\n\(failures) listen card test(s) FAILED.")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: HTML → text

    static func htmlToText() {
        print("html to text")
        let html = "<p>Hello <b>world</b></p><p>Second&nbsp;para &amp; more</p>"
        equal(ListenText.plainText(html, keepParagraphs: true), "Hello world\n\nSecond para & more",
              "paragraphs kept for book pages")
        equal(ListenText.plainText(html), "Hello world Second para & more", "one line for cards")
        equal(ListenText.plainText("Line one<br>Line two<br/><br />Para", keepParagraphs: true),
              "Line one\nLine two\n\nPara", "<br> is a line break, two make a paragraph")
        equal(ListenText.plainText("It&#8217;s &#x201C;great&#x201D; &mdash; really"),
              "It’s “great” — really", "numeric and named entities decoded")
        equal(ListenText.plainText("&amp;lt;b&amp;gt;"), "&lt;b&gt;", "entities decode once, not twice")
        equal(ListenText.plainText("Fish &chips; &foo"), "Fish &chips; &foo", "unknown entities left alone")
        equal(ListenText.plainText("We love you <3 see you next week"), "We love you <3 see you next week",
              "a heart isn't a tag")
        equal(ListenText.plainText("a < b and c > d"), "a < b and c > d", "comparison signs survive")
        equal(ListenText.plainText("Great show <a href=\"https://exa"), "Great show", "half a tag at the end dropped")
        equal(ListenText.plainText("<script>var x = 1;</script><style>p{}</style>Hi"), "Hi", "script and style dropped")
        equal(ListenText.plainText(String(repeating: "a", count: 10) + "<b class='x'>bold</b>", maxInput: 14),
              String(repeating: "a", count: 10), "input cut inside a tag")
        equal(ListenText.plainText("  \n\t "), nil, "whitespace only is nothing")
        equal(ListenText.plainText("<p></p><br>"), nil, "tags only is nothing")
        equal(ListenText.plainText(nil), nil, "nil in, nil out")
        equal(ListenText.cardText("<i>Hi</i>   there", memoKey: "e1"), "Hi there", "card text")
        equal(ListenText.cardText("<i>Hi</i>   there", memoKey: "e1"), "Hi there", "card text again (memo)")
        equal(ListenText.cardText("<p></p>", memoKey: "e2"), nil, "empty card text is nil")
        equal(ListenText.cardText("<p></p>", memoKey: "e2"), nil, "empty card text is nil from the memo too")
    }

    static func blurbText() {
        print("blurb summary")
        let story = "Roshar is a world of stone and storms. Uncanny tempests of incredible power sweep across the rocky terrain, shaping ecology and civilization alike."
        equal(ListenText.blurbSummary("From the #1 New York Times bestselling author.\n\n\(story)"), story,
              "marketing opener dropped when a real description follows")
        equal(ListenText.blurbSummary("A quiet opening line.\n\n\(story)"), "A quiet opening line. \(story)",
              "an ordinary first paragraph stays")
        equal(ListenText.blurbSummary("Bestselling!\n\nShort rest."), "Bestselling! Short rest.",
              "opener kept when little follows it")
        equal(ListenText.blurbSummary("One\nline\n\n\nmore   space"), "One line more space", "runs on one line")
        check(!ListenText.isPromoLead(String(repeating: "bestselling ", count: 30)), "a long paragraph isn't a promo line")
    }

    // MARK: Search

    static func search() {
        print("search text")
        equal(BlurbSearch.searchTitle("The Way of Kings (The Stormlight Archive, Book 1) [Unabridged]"),
              "The Way of Kings", "brackets and edition words dropped")
        equal(BlurbSearch.searchTitle("Dune: Unabridged"), "Dune", "trailing edition word and colon dropped")
        equal(BlurbSearch.searchTitle("01 - Project Hail Mary"), "Project Hail Mary", "folder track prefix dropped")
        equal(BlurbSearch.searchTitle("1984"), "1984", "a number title stays")
        equal(BlurbSearch.searchTitle("2001: A Space Odyssey"), "2001: A Space Odyssey", "a leading year stays")
        equal(BlurbSearch.searchTitle("(Untitled)"), "(Untitled)", "nothing left falls back to the original")

        equal(BlurbSearch.searchAuthor("Brandon Sanderson, Michael Kramer, Kate Reading"), "Brandon Sanderson",
              "narrators after a comma dropped")
        equal(BlurbSearch.searchAuthor("Neil Gaiman & Terry Pratchett"), "Neil Gaiman", "first of two authors")
        equal(BlurbSearch.searchAuthor("Andy Weir; Ray Porter"), "Andy Weir", "semicolon list")
        equal(BlurbSearch.searchAuthor("Ben Anderson"), "Ben Anderson", "\"and\" inside a name isn't a split")
        equal(BlurbSearch.searchAuthor("Read by Ray Porter"), nil, "narrator-only credit gives no author")
        equal(BlurbSearch.searchAuthor("Unknown author"), nil, "placeholder author ignored")
        equal(BlurbSearch.searchAuthor("   "), nil, "blank author ignored")
        equal(BlurbSearch.searchAuthor(nil), nil, "no author")

        let kings = BlurbSearch.Query(title: "The Way of Kings", author: "Brandon Sanderson")
        check(BlurbSearch.matches(kings, title: "The Way of Kings (Unabridged)", authors: ["Brandon Sanderson"]),
              "same book matches")
        check(!BlurbSearch.matches(kings, title: "Words of Radiance", authors: ["Brandon Sanderson"]),
              "same author, other book rejected")
        check(!BlurbSearch.matches(kings, title: "The Way of Kings", authors: ["Someone Else"]),
              "same title, other author rejected")
        check(BlurbSearch.matches(kings, title: "The Way of Kings", authors: []), "no author listed: title decides")
        let pride = BlurbSearch.Query(title: "Pride & Prejudice", author: "Jane Austen")
        check(BlurbSearch.matches(pride, title: "Pride and Prejudice", authors: ["Jane Austen"]), "& and \"and\" agree")
        check(BlurbSearch.matches(BlurbSearch.Query(title: "Les Misérables", author: nil),
                                  title: "Les Miserables", authors: []), "accents folded")
        check(!BlurbSearch.matches(kings, title: nil, authors: []), "result without a title rejected")

        let apple = BlurbSearch.appleURL(for: pride)?.absoluteString ?? ""
        check(apple.hasPrefix("https://itunes.apple.com/search?"), "Apple search endpoint")
        check(apple.contains("term=Pride%20%26%20Prejudice%20Jane%20Austen"), "ampersand in a title escaped")
        check(apple.contains("media=audiobook") && apple.contains("entity=audiobook"), "audiobooks only")
        let google = BlurbSearch.googleURL(for: pride)?.absoluteString ?? ""
        check(google.hasPrefix("https://www.googleapis.com/books/v1/volumes?"), "Google Books endpoint")
        check(google.contains("q=intitle%3APride%20%26%20Prejudice%20inauthor%3AJane%20Austen"), "intitle / inauthor query")
        check(google.contains("fields=items%28volumeInfo%28title%2Cauthors%2Cdescription%2CpublishedDate%29%29"),
              "only the fields we read")
        let noAuthor = BlurbSearch.googleURL(for: BlurbSearch.Query(title: "Dune", author: nil))?.absoluteString ?? ""
        check(noAuthor.contains("q=intitle%3ADune&") && !noAuthor.contains("inauthor"), "no author, no inauthor")

        equal(BlurbSearch.year(from: "2010-08-31T07:00:00Z"), 2010, "year from an ISO date")
        equal(BlurbSearch.year(from: "2021"), 2021, "year alone")
        equal(BlurbSearch.year(from: "circa"), nil, "no year")
        equal(BlurbSearch.year(from: nil), nil, "missing year")
    }

    static func parsing() {
        print("parsing")
        let kings = BlurbSearch.Query(title: "The Way of Kings (Unabridged)", author: "Brandon Sanderson, Michael Kramer")
        let found = BlurbSearch.parseApple(Data(appleKings.utf8), query: kings)
        equal(found?.year, 2010, "Apple: skips the other book, takes the match's year")
        check(found?.text?.hasPrefix("From #1 New York Times bestselling author Brandon Sanderson.\n\nRoshar is a world") == true,
              "Apple: HTML stripped, paragraphs kept")
        check(found.map { ListenText.blurbSummary($0.text ?? "").hasPrefix("Roshar is a world") } == true,
              "Apple: the card summary skips the bestseller line")
        equal(BlurbSearch.parseApple(Data(appleEmpty.utf8), query: kings), nil, "Apple: no results")
        equal(BlurbSearch.parseApple(Data("not json".utf8), query: kings), nil, "Apple: junk")

        let hail = BlurbSearch.Query(title: "Project Hail Mary", author: "Andy Weir")
        let google = BlurbSearch.parseGoogle(Data(googleHailMary.utf8), query: hail)
        equal(google?.year, 2021, "Google: published year")
        check(google?.text?.contains("mission—and if he fails") == true, "Google: entities decoded")
        equal(BlurbSearch.parseGoogle(Data("{}".utf8), query: hail), nil, "Google: no items")
        let short = #"{"items":[{"volumeInfo":{"title":"Project Hail Mary","description":"Great."}}]}"#
        equal(BlurbSearch.parseGoogle(Data(short.utf8), query: hail), nil, "Google: a tagline isn't a description")
        let wrong = #"{"items":[{"volumeInfo":{"title":"The Martian","authors":["Andy Weir"],"description":"Six days ago, astronaut Mark Watney became one of the first people to walk on Mars."}}]}"#
        equal(BlurbSearch.parseGoogle(Data(wrong.utf8), query: hail), nil, "Google: another book by the author rejected")

        let sentence = "This sentence is exactly the sort of thing a long description repeats. "
        let long = String(repeating: sentence, count: 40)
        let trimmed = BlurbSearch.cleanDescription(long) ?? ""
        check(trimmed.count <= BlurbSearch.maxTextLength && trimmed.hasSuffix("repeats."), "long text ends at a sentence")
        let noStops = String(repeating: "word ", count: 500)
        check(BlurbSearch.cleanDescription(noStops)?.hasSuffix("word…") == true, "no sentence end: cut at a word")
    }

    // MARK: Meta lines

    static func metaLines() {
        print("meta lines")
        equal(ListenText.length(0), nil, "no length")
        equal(ListenText.length(.nan), nil, "bad length")
        equal(ListenText.length(30), "1 min", "under a minute shows 1 min")
        equal(ListenText.length(48 * 60 + 40), "48 min", "minutes round down like AudiobookFormat")
        equal(ListenText.length(3_600), "1 hr", "whole hour")
        equal(ListenText.length(5 * 3_600 + 17 * 60 + 5), "5 hr 17 min", "hours and minutes")
        equal(ListenText.metaLine(["A", nil, "  ", "B"]), "A · B", "blank parts skipped")
        equal(ListenText.bookMeta(author: "Andy Weir", year: 2021, duration: 16 * 3_600 + 10 * 60),
              "Andy Weir · 2021 · 16 hr 10 min", "book meta")
        equal(ListenText.bookMeta(author: nil, year: 0, duration: nil), "", "book meta with nothing known")

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let locale = Locale(identifier: "en_US")
        let now = date("2026-12-16T15:00:00Z")
        func day(_ iso: String) -> String {
            ListenText.episodeDate(date(iso), now: now, calendar: calendar, locale: locale)
        }
        equal(day("2026-12-16T08:00:00Z"), "Today", "today")
        equal(day("2026-12-15T23:30:00Z"), "Yesterday", "yesterday")
        equal(day("2026-12-14T10:00:00Z"), "Dec 14", "this year: month and day")
        equal(day("2025-11-03T10:00:00Z"), "Nov 3, 2025", "another year adds the year")
        equal(ListenText.episodeMeta(show: "Hard Fork", published: date("2026-12-14T10:00:00Z"),
                                     duration: 48 * 60 + 20, now: now, calendar: calendar, locale: locale),
              "Hard Fork · Dec 14 · 48 min", "episode meta")
        equal(ListenText.episodeMeta(show: "Hard Fork", published: nil, duration: nil,
                                     now: now, calendar: calendar, locale: locale),
              "Hard Fork", "episode meta without date or length")
    }

    // MARK: Picks

    static func bookPicks() {
        print("books for you")
        typealias B = ListenPicks.Book
        func book(_ id: String, _ created: String?, hours: Double = 8, at position: TimeInterval = 0,
                  finished: Bool = false) -> B {
            B(id: id, created: created, duration: hours * 3_600, position: position, finished: finished)
        }
        let now = date("2026-12-16T12:00:00Z")
        let shelf = [
            book("old1", "2025-01-01T10:00:00Z"),
            book("new2", "2026-12-01T10:00:00Z"),
            book("done", "2026-12-12T10:00:00Z", finished: true),
            book("new1", "2026-12-10T10:00:00Z"),
            book("old2", "2024-05-01T10:00:00Z"),
            book("going", "2026-12-14T10:00:00Z", at: 600),
            book("new3", "2026-11-20T10:00:00Z"),
            book("old3", nil),
            book("barely", "2023-02-02T10:00:00Z", at: 12),
        ]
        let picks = ListenPicks.booksForYou(shelf, now: now, limit: 4)
        equal(picks.count, 4, "four cards")
        equal(Array(picks.prefix(2)), ["new1", "new2"], "newest additions first, half the row at most")
        check(!picks.contains("done") && !picks.contains("going"), "finished and started books left out")
        equal(Set(picks).count, picks.count, "no book twice")
        equal(ListenPicks.booksForYou(shelf, now: now, limit: 4), picks, "same picks all day")
        var seen = Set<String>()
        for offset in 0..<30 {
            let later = now.addingTimeInterval(Double(offset) * 86_400)
            seen.formUnion(ListenPicks.booksForYou(shelf, now: later, limit: 4).dropFirst(2))
        }
        check(seen.count >= 3, "the rest rotates day to day (\(seen.count) different)")
        check(ListenPicks.booksForYou(shelf, now: now, limit: 0).isEmpty, "no room, no picks")
        let oldOnly = [book("a", "2020-01-01"), book("b", nil)]
        equal(Set(ListenPicks.booksForYou(oldOnly, now: now, limit: 4)), ["a", "b"], "nothing new: rotation only")
        check(ListenPicks.booksForYou([], now: now).isEmpty, "empty shelf")
        check(book("x", nil, at: 12).isStarted == false, "a few seconds in isn't started")

        print("quick listens")
        let short = [
            book("q2", nil, hours: 2),
            book("q1", nil, hours: 0.5),
            book("q3", nil, hours: 3.99),
            book("four", nil, hours: 4),
            book("clip", nil, hours: 0.05),
            book("started", nil, hours: 1, at: 900),
            book("finished", nil, hours: 1, finished: true),
            book("carded", nil, hours: 1),
        ]
        equal(ListenPicks.quickListens(short, excluding: ["carded"]), ["q1", "q2", "q3"],
              "short, unstarted, not on a card, shortest first")
        equal(ListenPicks.quickListens(short, excluding: [], limit: 2), ["q1", "carded"], "limit")
    }

    static func episodePicks() {
        print("new episodes")
        struct Ep {
            var id: String
            var show: String
            var daysAgo: Double?
            var played = false
            var trailer = false
        }
        let now = date("2026-12-16T12:00:00Z")
        let feed = [
            Ep(id: "C1", show: "C", daysAgo: 40),
            Ep(id: "A2", show: "A", daysAgo: 1.5),
            Ep(id: "A1", show: "A", daysAgo: 0.5),
            Ep(id: "B1", show: "B", daysAgo: 6),
            Ep(id: "A3", show: "A", daysAgo: 2.5),
            Ep(id: "D1", show: "D", daysAgo: 70),
            Ep(id: "E1", show: "E", daysAgo: 0.2, played: true),
            Ep(id: "F1", show: "F", daysAgo: 0.1, trailer: true),
            Ep(id: "G1", show: "G", daysAgo: -3),
            Ep(id: "H1", show: "H", daysAgo: nil),
        ]
        func pick(limit: Int, perShow: Int = 2) -> [String] {
            ListenPicks.newEpisodes(feed, now: now, perShow: perShow, limit: limit) { ep in
                ListenPicks.Episode(
                    show: ep.show,
                    published: ep.daysAgo.map { now.addingTimeInterval(-$0 * 86_400) },
                    played: ep.played,
                    isTrailer: ep.trailer)
            }.map(\.id)
        }
        equal(pick(limit: 3), ["A1", "B1", "C1"], "one per show first, so a daily show can't fill the row")
        equal(pick(limit: 4), ["A1", "A2", "B1", "C1"], "spare room takes a second from a show, newest first")
        equal(pick(limit: 8), ["A1", "A2", "B1", "C1"], "two per show at most")
        equal(pick(limit: 8, perShow: 3), ["A1", "A2", "A3", "B1", "C1"], "per-show cap is a setting")
        check(pick(limit: 0).isEmpty, "no room")

        check(ListenPicks.isPlayed(position: 0, duration: 100, completed: true), "completed is played")
        check(ListenPicks.isPlayed(position: 96, duration: 100, completed: false), "95% in is played")
        check(!ListenPicks.isPlayed(position: 50, duration: 100, completed: false), "halfway isn't")
        check(!ListenPicks.isPlayed(position: 500, duration: nil, completed: false), "unknown length isn't")
        equal(ListenPicks.dailyRank("x", day: 5), ListenPicks.dailyRank("x", day: 5), "daily rank is stable")
        equal(ListenPicks.dayStamp(date("2026-12-16T23:59:00Z")), "2026-12-16", "day stamp in UTC")
    }

    // MARK: Blurb cache (stubbed network)

    static func blurbCache() async {
        print("blurb cache")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration: config)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("listen-cards-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let apple = "itunes.apple.com"
        let google = "www.googleapis.com"

        // Apple has it.
        let file = folder.appendingPathComponent("blurbs.json")
        let blurbs = BookBlurbs(fileURL: file, session: session, saveDelay: 0)
        StubProtocol.reset { request in
            request.url?.host == apple ? (200, appleKings) : (200, "{}")
        }
        let title = "The Way of Kings (Unabridged)"
        let author = "Brandon Sanderson, Michael Kramer"
        check(blurbs.cached(title: title, author: author) == nil, "nothing cached before asking")
        async let first = blurbs.blurb(title: title, author: author)
        async let twin = blurbs.blurb(title: title, author: author)
        let (one, two) = await (first, twin)
        equal(one?.year, 2010, "Apple answer used")
        check(one?.text?.contains("Roshar") == true && two?.text == one?.text, "both callers get it")
        equal(StubProtocol.count(host: apple), 1, "one request for two callers")
        equal(StubProtocol.count(host: google), 0, "Google not asked when Apple has it")
        check(StubProtocol.requests.first?.absoluteString.contains("term=The%20Way%20of%20Kings%20Brandon%20Sanderson") == true,
              "searches the clean title and first author")
        _ = await blurbs.blurb(title: title, author: author)
        equal(StubProtocol.requests.count, 1, "cached after that")

        // Apple misses, Google has it.
        StubProtocol.reset { request in
            request.url?.host == apple ? (200, appleEmpty) : (200, googleHailMary)
        }
        let hail = await blurbs.blurb(title: "Project Hail Mary", author: "Andy Weir")
        equal(hail?.year, 2021, "Google fills in when Apple has nothing")
        equal(StubProtocol.count(host: google), 1, "Google asked once")

        // Saved to disk for the next launch.
        try? await Task.sleep(nanoseconds: 300_000_000)
        let reopened = BookBlurbs(fileURL: file, session: session, saveDelay: 0)
        check(reopened.cached(title: title, author: author)?.text?.contains("Roshar") == true, "blurbs survive a relaunch")
        check(reopened.cached(title: "Project Hail Mary", author: "Andy Weir")?.year == 2021, "both of them")

        // Google refuses (429): a miss is remembered and Google rests.
        let restFile = folder.appendingPathComponent("rest.json")
        let resting = BookBlurbs(fileURL: restFile, session: session, saveDelay: 0)
        StubProtocol.reset { request in
            request.url?.host == apple ? (200, appleEmpty) : (429, #"{"error":{"code":429}}"#)
        }
        let miss = await resting.blurb(title: "Obscure Book", author: "Nobody")
        check(miss != nil && miss?.text == nil, "no source has it: remembered as none")
        check(resting.cached(title: "Obscure Book", author: "Nobody")?.text == nil
                && resting.cached(title: "Obscure Book", author: "Nobody") != nil, "the miss is cached")
        _ = await resting.blurb(title: "Another Obscure Book", author: "Nobody")
        equal(StubProtocol.count(host: google), 1, "Google rests after a 429")
        equal(StubProtocol.count(host: apple), 2, "Apple still asked")
        try? await Task.sleep(nanoseconds: 300_000_000)
        let restingAgain = BookBlurbs(fileURL: restFile, session: session, saveDelay: 0)
        _ = await restingAgain.blurb(title: "Third Obscure Book", author: "Nobody")
        equal(StubProtocol.count(host: google), 1, "the rest survives a relaunch")

        // Offline: nothing cached, and no hammering.
        let offline = BookBlurbs(fileURL: folder.appendingPathComponent("offline.json"), session: session, saveDelay: 0)
        StubProtocol.reset { _ in nil }
        let none = await offline.blurb(title: "Offline Book", author: nil)
        check(none == nil, "network failure gives nil")
        check(offline.cached(title: "Offline Book", author: nil) == nil, "and caches nothing")
        let before = StubProtocol.requests.count
        _ = await offline.blurb(title: "Offline Book", author: nil)
        equal(StubProtocol.requests.count, before, "a failed book waits before asking again")

        let stale = BookBlurb(text: nil, year: nil, fetchedAt: Date().addingTimeInterval(-6 * 86_400))
        check(!BookBlurbs.isUsable(stale, now: Date()), "an old miss is asked again")
        let fresh = BookBlurb(text: nil, year: nil, fetchedAt: Date().addingTimeInterval(-86_400))
        check(BookBlurbs.isUsable(fresh, now: Date()), "a recent miss is trusted")
        let kept = BookBlurb(text: "Text", year: nil, fetchedAt: Date().addingTimeInterval(-400 * 86_400))
        check(BookBlurbs.isUsable(kept, now: Date()), "a found blurb doesn't expire")
        equal(BookBlurbs.key(title: "Les Misérables!", author: "Victor HUGO"), "les miserables|victor hugo",
              "cache key folds case, accents and punctuation")
    }

    static func date(_ iso: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: iso)!
    }
}
