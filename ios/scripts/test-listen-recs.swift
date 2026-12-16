import Foundation

// Listen recommendations: Apple genre names, author and title matching, the
// chart / lookup / search parsers, and the podcast and audiobook pipelines
// against canned Apple answers. Compiled with the real ListenRecs.swift.

final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    func add(_ url: URL) {
        lock.lock()
        urls.append(url)
        lock.unlock()
    }

    var all: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return urls
    }
}

@main
struct ListenRecsTests {
    nonisolated(unsafe) static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        if condition {
            print("  ok  \(message)")
        } else {
            failures += 1
            print("  FAIL \(message)")
        }
    }

    static func main() async {
        genres()
        authors()
        titles()
        parsing()
        helpers()
        await podcastPipeline()
        await bookPipeline()
        print(failures == 0 ? "\nAll listen recommendation tests passed." : "\n\(failures) failure(s).")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: Genres

    static func genres() {
        print("genres")
        let podcasts: [(String, Int?)] = [
            ("Technology", 1318),
            ("Society &amp; Culture", 1324),
            ("society and culture", 1324),
            ("News & Politics", 1489),
            ("Tech News", 1528),
            ("TV & Film", 1309),
            ("True Crime", 1488),
            ("Games & Hobbies", 1502),
            ("Audiobook", nil),
            ("", nil),
        ]
        for (name, id) in podcasts {
            check(AppleGenres.podcastGenre(named: name) == id, "podcast genre \"\(name)\" → \(id.map(String.init) ?? "none")")
        }
        let books: [(String, Int?)] = [
            ("Sci-Fi & Fantasy", 50000055),
            ("Sci-Fi", 50000055),
            ("Science Fiction & Fantasy", 50000055),
            ("fantasy", 50000055),
            ("Thriller", 50000051),
            ("Mystery, Thriller & Suspense", 50000051),
            ("Self-Help", 50000056),
            ("Young Adult", 50000044),
            ("Biographies & Memoirs", 50000042),
            ("Non-Fiction", 50000052),
            ("Audiobook", nil),
            ("Spoken Word", nil),
        ]
        for (name, id) in books {
            check(AppleGenres.audiobookGenre(named: name) == id, "book genre \"\(name)\" → \(id.map(String.init) ?? "none")")
        }
        check(AppleGenres.audiobookName(50000055) == "Sci-Fi & Fantasy", "audiobook genre names")
        check(AppleGenres.podcastName(1488) == "True Crime", "podcast genre names")

        let shows = [
            ListenRecs.FollowedShow(title: "Hard Fork", feedURL: "https://a/1", category: "Technology"),
            ListenRecs.FollowedShow(title: "Decoder", feedURL: "https://a/2", category: "Technology"),
            ListenRecs.FollowedShow(title: "SmartLess", feedURL: "https://a/3", category: "Comedy", active: true),
            ListenRecs.FollowedShow(title: "Serial", feedURL: "https://a/4", category: "True Crime"),
            ListenRecs.FollowedShow(title: "Mystery feed", feedURL: "https://a/5", category: nil),
            ListenRecs.FollowedShow(title: "Odd", feedURL: "https://a/6", category: "Podcast"),
        ]
        check(ListenRecs.podcastGenres(shows) == [1318, 1303, 1488], "followed genres rank by count, lately played counts twice, ties by first seen")
        check(ListenRecs.podcastGenres([]) == [], "no shows, no genres")
        check(ListenRecs.podcastSignature(shows, country: "us") == "us:1318,1303,1488", "podcast signature")
        check(ListenRecs.podcastSignature([], country: "gb") == "gb:top", "signature without genres")
    }

    // MARK: Authors

    static func authors() {
        print("authors")
        let primaries: [(String, String?)] = [
            ("Brandon Sanderson", "Brandon Sanderson"),
            ("Brandon Sanderson, Michael Kramer, Kate Reading", "Brandon Sanderson"),
            ("Sanderson, Brandon", "Brandon Sanderson"),
            ("Tolkien, J.R.R.", "J.R.R. Tolkien"),
            ("Stephen King & Peter Straub", "Stephen King"),
            ("Neil Gaiman and Terry Pratchett", "Neil Gaiman"),
            ("Douglas Preston; Lincoln Child", "Douglas Preston"),
            ("Martin Luther King, Jr.", "Martin Luther King"),
            ("Unknown Author", nil),
            ("  ", nil),
        ]
        for (raw, expected) in primaries {
            check(ListenRecs.primaryAuthor(raw) == expected, "primary author of \"\(raw)\" → \(expected ?? "none")")
        }
        check(ListenRecs.isByAuthor("Brandon Sanderson & Janci Patterson", "Brandon Sanderson"), "co-written book counts")
        check(ListenRecs.isByAuthor("J. R. R. Tolkien", "J.R.R. Tolkien"), "initials spelled either way")
        check(ListenRecs.isByAuthor("Gabriel García Márquez", "Gabriel Garcia Marquez"), "accents")
        check(!ListenRecs.isByAuthor("Brandon Mull", "Brandon Sanderson"), "another Brandon")
        check(!ListenRecs.isByAuthor("Anyone", "J. R."), "a name of initials only matches nothing")

        let owned = [
            ListenRecs.OwnedBook(title: "A", author: "Sanderson, Brandon", finished: true),
            ListenRecs.OwnedBook(title: "B", author: "Brandon Sanderson", listened: 0.4),
            ListenRecs.OwnedBook(title: "C", author: "Gillian Flynn", listened: 0.5),
            ListenRecs.OwnedBook(title: "D", author: "Ann Leckie"),
            ListenRecs.OwnedBook(title: "E", author: "Ann Leckie"),
            ListenRecs.OwnedBook(title: "F", author: nil),
        ]
        check(ListenRecs.bookAuthors(owned) == ["Brandon Sanderson", "Gillian Flynn", "Ann Leckie"],
              "authors rank by listening; \"Last, First\" joins the same author")
        check(ListenRecs.weight(.init(title: "x", finished: true)) == 3, "finished weighs most")
        check(ListenRecs.weight(.init(title: "x", listened: 0.5)) == 2, "started weighs by how far")
        check(ListenRecs.weight(.init(title: "x")) == 0.5, "untouched weighs a little")
        let moved = owned + [ListenRecs.OwnedBook(title: "G", author: "Ann Leckie", finished: true)]
        check(ListenRecs.bookSignature(owned, country: "us") != ListenRecs.bookSignature(moved, country: "us"),
              "book signature follows the author ranking")
    }

    // MARK: Titles

    static func titles() {
        print("titles")
        let shelf = ListenRecs.OwnedTitles([
            "Mistborn: The Final Empire",
            "01 - The Way of Kings",
            "The Calamity Club: A Novel",
            "Project Hail Mary [Dramatized Adaptation]",
        ])
        check(shelf.contains("Mistborn"), "a short title matches the shelf's long one")
        check(shelf.contains("The Way of Kings (Unabridged)"), "track numbers, articles and (Unabridged) don't matter")
        check(shelf.contains("Way of Kings, The"), "a trailing article")
        check(shelf.contains("Project Hail Mary"), "brackets")
        check(shelf.contains("The Final Empire"), "the subtitle alone")
        check(!shelf.contains("The Well of Ascension: Mistborn, Book 2"), "the next book in the series isn't owned")
        check(!shelf.contains("The Midnight Library: A Novel"), "\"A Novel\" alone isn't a match")
        check(!shelf.contains("Dune"), "something else")
        check(ListenRecs.titleKey("The Calamity Club: A Novel") == "calamity club", "title key drops A Novel and the article")
        check(ListenRecs.mainTitleKey("Blightfall (Unabridged)") == ListenRecs.mainTitleKey("Blightfall"), "same book listed twice")
        check(ListenRecs.isSeriesMarker("book 2") && ListenRecs.isSeriesMarker("volume one") && !ListenRecs.isSeriesMarker("bookshop"), "series markers")

        let numbers: [(String, Int?)] = [
            ("This Inevitable Ruin: Dungeon Crawler Carl, Book 7 (Unabridged)", 7),
            ("The Way of Kings: Book One of the Stormlight Archive", 1),
            ("Words of Radiance: Book Two of the Stormlight Archive", 2),
            ("Red Rising, Vol. 3", 3),
            ("The Expanse #4", 4),
            ("The Way of Kings, Part 2", 2),
            ("Project Hail Mary", nil),
            ("Bookshop Tales 9", nil),
        ]
        for (title, number) in numbers {
            check(ListenRecs.seriesNumber(title) == number, "series number of \"\(title)\" → \(number.map(String.init) ?? "none")")
        }
        let spanish = "Una novela de suspenso sobre un matrimonio que se desmorona. En la mañana de su quinto aniversario de bodas, Amy desaparece de su casa."
        let english = "On the morning of their fifth wedding anniversary, Amy disappears from the house, and her husband becomes the prime suspect."
        check(ListenRecs.isOtherLanguage(spanish, than: "en"), "a Spanish blurb isn't English")
        check(!ListenRecs.isOtherLanguage(english, than: "en"), "an English blurb is")
        check(!ListenRecs.isOtherLanguage("<b>Perdida</b>", than: "en"), "too little text to judge")
        check(!ListenRecs.isOtherLanguage(spanish, than: "es"), "a Spanish listener keeps it")

        check(ListenRecs.isBundle("The Stormlight Archive Books 1-4 Box Set"), "box set")
        check(ListenRecs.isBundle("Mistborn Trilogy Boxed Set"), "boxed set")
        check(ListenRecs.isBundle("The Expanse, Books 4-6"), "a run of books")
        check(ListenRecs.isBundle("Summary of Atomic Habits"), "summaries")
        check(!ListenRecs.isBundle("Warbreaker"), "a book")
        check(!ListenRecs.isBundle("The Collector"), "a word that only starts like a marker")

        check(ListenRecs.feedKey("https://www.Example.com/feed/") == ListenRecs.feedKey("http://example.com/feed"), "feed keys ignore scheme, www and slashes")
    }

    // MARK: Parsing

    static func entry(
        _ id: String, _ name: String, artist: String, genre: String, genreID: String = "1318",
        linkList: Bool = false, summary: String? = nil, release: String? = "2026-05-05T00:00:00-07:00"
    ) -> [String: Any] {
        var e: [String: Any] = [
            "im:name": ["label": name],
            "im:image": [
                ["label": "https://is1-ssl.mzstatic.com/image/thumb/x/\(id).png/55x55bb.png"],
                ["label": "https://is1-ssl.mzstatic.com/image/thumb/x/\(id).png/170x170bb.png"],
            ],
            "im:artist": ["label": artist],
            "id": ["label": "https://podcasts.apple.com/us/podcast/x/id\(id)", "attributes": ["im:id": id]],
            "category": ["attributes": ["im:id": genreID, "term": genre, "label": genre]],
        ]
        let page: [String: Any] = ["attributes": ["rel": "alternate", "type": "text/html", "href": "https://apple.example/id\(id)"]]
        if linkList {
            e["link"] = [page, ["attributes": ["rel": "enclosure", "href": "https://audio.example/\(id).m4a"]]]
        } else {
            e["link"] = page
        }
        if let summary { e["summary"] = ["label": summary] }
        if let release { e["im:releaseDate"] = ["label": release] }
        return e
    }

    static func chart(_ entries: [[String: Any]]) -> Data {
        // Apple sends a lone entry as an object.
        let feed: [String: Any] = entries.count == 1 ? ["entry": entries[0]] : ["entry": entries]
        return try! JSONSerialization.data(withJSONObject: ["feed": feed])
    }

    static func searchBook(_ id: Int, _ name: String, by artist: String, genre: String) -> [String: Any] {
        [
            "collectionId": id, "collectionName": name, "artistName": artist, "primaryGenreName": genre,
            "releaseDate": "2010-08-31T07:00:00Z",
            "artworkUrl100": "https://is1-ssl.mzstatic.com/image/thumb/x/\(id).jpg/100x100bb.jpg",
            "description": "<b>Blurb</b> for \(name)",
            "collectionViewUrl": "https://books.apple.com/us/audiobook/x/id\(id)",
        ]
    }

    static func results(_ items: [[String: Any]]) -> Data {
        try! JSONSerialization.data(withJSONObject: ["resultCount": items.count, "results": items])
    }

    static func parsing() {
        print("parsing")
        let list = ListenRecs.parseChart(chart([
            entry("1", "All-In", artist: "All-In Podcast, LLC", genre: "Technology", summary: "Besties."),
            entry("2", "The Calamity Club: A Novel", artist: "Kathryn Stockett", genre: "Fiction", genreID: "50000040", linkList: true, release: nil),
        ]))
        check(list.count == 2, "chart entries")
        check(list.first?.appleID == "1" && list.first?.title == "All-In" && list.first?.artist == "All-In Podcast, LLC", "chart ids, names and artists")
        check(list.first?.summary == "Besties." && list.first?.genre == "Technology" && list.first?.year == 2026, "chart summary, genre and year")
        check(list.first?.artworkURL?.hasSuffix("170x170bb.png") == true, "the largest chart image")
        check(list.first?.link == "https://apple.example/id1", "a single link")
        check(list.last?.link == "https://apple.example/id2" && list.last?.year == nil, "a list of links picks the page, not the preview")
        let one = ListenRecs.parseChart(chart([entry("9", "Solo", artist: "A", genre: "Comedy")]))
        check(one.map(\.appleID) == ["9"], "a lone entry sent as an object")
        check(ListenRecs.parseChart(Data("{\"feed\":{}}".utf8)).isEmpty, "an empty chart")
        check(ListenRecs.parseChart(Data("nope".utf8)).isEmpty, "not JSON")

        let feeds = ListenRecs.parseFeeds(results([
            ["collectionId": 1502871393, "feedUrl": "https://rss.libsyn.com/shows/254861/destinations/1928300.xml"],
            ["collectionId": 7, "feedUrl": "ftp://nope"],
            ["collectionId": 8],
        ]))
        check(feeds == ["1502871393": "https://rss.libsyn.com/shows/254861/destinations/1928300.xml"], "lookup feeds, http(s) only")

        let found = ListenRecs.parseAuthorSearch(results([
            searchBook(1440716035, "The Way of Kings", by: "Brandon Sanderson", genre: "Sci-Fi & Fantasy"),
            ["collectionId": 2, "artistName": "Nobody"],
        ]))
        check(found.count == 1 && found.first?.appleID == "1440716035" && found.first?.year == 2010, "author search results")
        check(found.first?.genre == "Sci-Fi & Fantasy" && found.first?.summary?.contains("Blurb") == true, "search genre and blurb")
    }

    // MARK: Helpers

    static func helpers() {
        print("helpers")
        check(ListenRecs.takeTurns([[1, 2, 3], [10], [20, 21]]) == [1, 10, 20, 2, 21, 3], "take turns between queues")
        check(ListenRecs.takeTurns([[Int]]()) == [], "no queues")
        check(ListenRecs.artwork("https://x/a.png/170x170bb.png", side: 600) == "https://x/a.png/600x600bb.png", "chart artwork upsized")
        check(ListenRecs.artwork("https://x/a.jpg/100x100bb.jpg", side: 600) == "https://x/a.jpg/600x600bb.jpg", "search artwork upsized")
        check(ListenRecs.artwork("https://x/cover.png", side: 600) == "https://x/cover.png", "other artwork untouched")
        check(ListenRecs.storefront(Locale(identifier: "en_GB")) == "gb", "storefront from the region")
        check(ListenRecs.storefront(Locale(identifier: "en")) == "us", "no region, US store")
        check(ListenRecs.storefront(Locale(identifier: "en_001")) == "us", "a numeric region, US store")
        check(ListenRecs.chartURL(.podcasts, genre: 1318, country: "us", limit: 50)?.absoluteString
              == "https://itunes.apple.com/us/rss/toppodcasts/limit=50/genre=1318/json", "chart URL")
        check(ListenRecs.chartURL(.audiobooks, genre: nil, country: "gb", limit: 500)?.absoluteString
              == "https://itunes.apple.com/gb/rss/topaudiobooks/limit=100/json", "chart URL without genre, capped")
        let search = ListenRecs.authorSearchURL("Brandon Sanderson", country: "us")?.absoluteString ?? ""
        check(search.contains("term=Brandon%20Sanderson") && search.contains("attribute=authorTerm") && search.contains("media=audiobook"),
              "author search URL")
    }

    // MARK: Pipelines

    static func query(_ url: URL, _ name: String) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    static func podcastPipeline() async {
        print("podcast picks")
        let log = RequestLog()
        let tech = chart([
            entry("1", "Hard Fork", artist: "NYT", genre: "Technology"),
            entry("2", "All-In", artist: "All-In Podcast", genre: "Technology"),
            entry("3", "Decoder Clone", artist: "Someone", genre: "Technology"),
            entry("6", "Acquired", artist: "Ben & David", genre: "Technology"),
        ])
        let crime = chart([
            entry("4", "Crime Junkie", artist: "audiochuck", genre: "True Crime", genreID: "1488"),
            entry("5", "Morbid", artist: "Morbid Network", genre: "True Crime", genreID: "1488"),
        ])
        let fetch: ListenRecs.Fetch = { url in
            log.add(url)
            let text = url.absoluteString
            if text.contains("/zz/") { throw ListenRecs.HTTPStatus(code: 400) }
            if text.contains("genre=1318") { return tech }
            if text.contains("genre=1488") { return crime }
            if text.contains("/lookup") {
                return results([
                    ["collectionId": 2, "feedUrl": "https://feeds.example/allin"],
                    ["collectionId": 3, "feedUrl": "http://www.followed.example/decoder/"],
                    ["collectionId": 4, "feedUrl": "https://feeds.example/crimejunkie"],
                    ["collectionId": 6, "feedUrl": "https://feeds.example/acquired"],
                ])
            }
            throw ListenRecs.HTTPStatus(code: 404)
        }
        let following = [
            ListenRecs.FollowedShow(title: "Hard Fork", feedURL: "https://feeds.example/hardfork", category: "Technology"),
            ListenRecs.FollowedShow(title: "Decoder", feedURL: "https://followed.example/decoder", category: "Tech"),
            ListenRecs.FollowedShow(title: "Serial", feedURL: "https://feeds.example/serial", category: "True Crime"),
        ]
        let picks = await ListenRecs.podcasts(following: following, dismissed: ["5"], country: "zz", fetch: fetch)
        check(picks?.personal == true, "picks from the listener's genres")
        check(picks?.shows.map(\.appleID) == ["2", "4", "6"],
              "genres take turns; followed shows (by title or feed) and dismissed ones are left out")
        check(picks?.shows.first?.reason == "Popular in Technology" && picks?.shows[1].reason == "Popular in True Crime", "reasons name the genre")
        check(picks?.shows.first?.feedURL == "https://feeds.example/allin", "feeds from the lookup")
        check(picks?.shows.first?.artworkURL?.hasSuffix("600x600bb.png") == true, "large artwork")
        let urls = log.all
        check(urls.contains { $0.absoluteString.contains("/us/rss/toppodcasts/limit=50/genre=1318") }, "a country without a store falls back to the US chart")
        let lookup = urls.first { $0.path == "/lookup" }
        check(lookup.flatMap { query($0, "id") } == "2,3,6,4" || lookup.flatMap { query($0, "id") } == "2,4,3,6",
              "one lookup for the candidates")
        check(!urls.contains { $0.absoluteString.localizedCaseInsensitiveContains("serial") || $0.absoluteString.contains("feeds.example") },
              "requests never carry the listener's shows")

        let general = chart([entry("7", "The Daily", artist: "NYT", genre: "Daily News", genreID: "1526")])
        let generalFetch: ListenRecs.Fetch = { url in
            if url.absoluteString.contains("/rss/toppodcasts/limit=50/json") { return general }
            if url.path == "/lookup" { return results([["collectionId": 7, "feedUrl": "https://feeds.example/daily"]]) }
            throw ListenRecs.HTTPStatus(code: 404)
        }
        let unmapped = [ListenRecs.FollowedShow(title: "Odd", feedURL: "https://odd", category: "Podcast")]
        let top = await ListenRecs.podcasts(following: unmapped, dismissed: [], country: "us", fetch: generalFetch)
        check(top?.personal == false && top?.shows.map(\.appleID) == ["7"], "no genre to go on: the general chart")
        check(top?.shows.first?.reason == "Daily News", "general picks say their own genre")

        let offline: ListenRecs.Fetch = { _ in throw URLError(.notConnectedToInternet) }
        let none = await ListenRecs.podcasts(following: following, dismissed: [], country: "us", fetch: offline)
        check(none == nil, "offline: nil, so a saved list stays")
    }

    static func bookPipeline() async {
        print("book picks")
        let log = RequestLog()
        let sanderson = results([
            searchBook(1, "Mistborn", by: "Brandon Sanderson", genre: "Sci-Fi & Fantasy"),
            searchBook(2, "The Way of Kings", by: "Brandon Sanderson", genre: "Sci-Fi & Fantasy"),
            searchBook(3, "The Stormlight Archive Books 1-4 Box Set", by: "Brandon Sanderson", genre: "Sci-Fi & Fantasy"),
            searchBook(4, "Words of Radiance", by: "Brandon Sanderson", genre: "Sci-Fi & Fantasy"),
            searchBook(5, "Fablehaven", by: "Brandon Mull", genre: "Kids & Young Adults"),
            searchBook(6, "The Way of Kings (Unabridged)", by: "Brandon Sanderson", genre: "Sci-Fi & Fantasy"),
            searchBook(7, "Elantris", by: "Brandon Sanderson", genre: "Sci-Fi & Fantasy"),
        ])
        var perdida = searchBook(22, "Perdida", by: "Gillian Flynn", genre: "Mysteries & Thrillers")
        perdida["description"] = "Una novela de suspenso sobre un matrimonio que se desmorona. En la mañana de su quinto aniversario de bodas, Amy desaparece."
        let flynn = results([
            searchBook(20, "Gone Girl", by: "Gillian Flynn", genre: "Mysteries & Thrillers"),
            perdida,
            searchBook(21, "Sharp Objects", by: "Gillian Flynn", genre: "Mysteries & Thrillers"),
        ])
        let fantasy = chart([
            entry("1", "Mistborn: The Final Empire", artist: "Brandon Sanderson", genre: "Sci-Fi & Fantasy", genreID: "50000055", linkList: true),
            entry("31", "This Inevitable Ruin: Dungeon Crawler Carl, Book 7 (Unabridged)", artist: "Matt Dinniman", genre: "Sci-Fi & Fantasy", genreID: "50000055", linkList: true),
            entry("30", "Project Hail Mary", artist: "Andy Weir", genre: "Sci-Fi & Fantasy", genreID: "50000055", linkList: true),
        ])
        let thrillers = chart([
            entry("40", "Gone Girl: A Novel", artist: "Gillian Flynn", genre: "Mysteries & Thrillers", genreID: "50000051", linkList: true),
            entry("41", "The Silent Patient", artist: "Alex Michaelides", genre: "Mysteries & Thrillers", genreID: "50000051", linkList: true),
        ])
        let fetch: ListenRecs.Fetch = { url in
            log.add(url)
            if url.path == "/search" {
                switch query(url, "term") {
                case "Brandon Sanderson": return sanderson
                case "Gillian Flynn": return flynn
                default: return results([])
                }
            }
            if url.absoluteString.contains("genre=50000055") { return fantasy }
            if url.absoluteString.contains("genre=50000051") { return thrillers }
            throw ListenRecs.HTTPStatus(code: 404)
        }
        let owned = [
            ListenRecs.OwnedBook(title: "Mistborn: The Final Empire", author: "Sanderson, Brandon", genre: "Fantasy", finished: true),
            ListenRecs.OwnedBook(title: "Dark Places", author: "Gillian Flynn", genre: "Thriller", listened: 0.5),
            ListenRecs.OwnedBook(title: "Some Book", author: "Nobody Known", genre: "Audiobook"),
        ]
        let picks = await ListenRecs.books(owned: owned, dismissed: ["7"], country: "us", language: "en", fetch: fetch)
        check(picks?.personal == true, "picks from the listener's authors")
        check(picks?.books.map(\.appleID) == ["2", "20", "30", "4", "21", "41"],
              "two by the listener's authors, then one from their genres' charts; owned, boxed, dismissed, other authors, other languages, later books of a charting series and repeats left out")
        check(picks?.books.first?.reason == "More by Brandon Sanderson", "author reason")
        check(picks?.books[2].reason == "Popular in Sci-Fi & Fantasy", "chart reason")
        check(picks?.books.last?.reason == "Popular in Mysteries & Thrillers", "second genre")
        check(picks?.books.first?.artworkURL?.hasSuffix("600x600bb.jpg") == true, "large covers")
        check(picks?.books.first?.year == 2010 && picks?.books.first?.summary?.contains("Blurb") == true, "year and blurb carried along")
        let urls = log.all
        check(!urls.contains { $0.absoluteString.localizedCaseInsensitiveContains("mistborn") || $0.absoluteString.localizedCaseInsensitiveContains("dark%20places") },
              "requests never carry the listener's titles")
        check(urls.filter { $0.path == "/search" }.count == 3, "one search per top author")

        let empty = await ListenRecs.books(owned: [], dismissed: [], country: "us", fetch: { url in
            if url.absoluteString.contains("/rss/topaudiobooks/limit=50/json") {
                return chart([
                    entry("50", "Onyx Storm", artist: "Rebecca Yarros", genre: "Romance", genreID: "50000069", linkList: true),
                    entry("51", "The Women", artist: "Kristin Hannah", genre: "Fiction", genreID: "50000040", linkList: true),
                ])
            }
            throw ListenRecs.HTTPStatus(code: 404)
        })
        check(empty?.personal == false && empty?.books.map(\.appleID) == ["50", "51"], "nothing to go on: the general chart")
        check(empty?.books.first?.reason == "Popular audiobook", "general reason")

        let offline = await ListenRecs.books(owned: owned, dismissed: [], country: "us", fetch: { _ in throw URLError(.timedOut) })
        check(offline == nil, "offline: nil")
    }
}
