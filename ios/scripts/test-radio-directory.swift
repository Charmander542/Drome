import Foundation

// Radio page rules: stream matching, server + phone merging, shelf order,
// subtitles and the curated Easy add list. Compiled with the real
// RadioCatalog.swift (ios/scripts/run-radio-directory-tests.sh).

@main
struct RadioDirectoryTests {
    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        if condition {
            print("  PASS \(message)")
        } else {
            failures += 1
            print("  FAIL \(message)")
        }
    }

    typealias Station = RadioStationInfo

    static func station(
        _ id: String, _ name: String, _ stream: String, source: Station.Source = .directory,
        home: String? = nil, favicon: String? = nil, tags: [String] = [], country: String? = nil,
        state: String? = nil, languages: [String] = [], directoryID: String? = nil, clicks: Int? = nil
    ) -> Station {
        Station(id: id, source: source, name: name, streamUrl: stream, homePageUrl: home,
                favicon: favicon, tags: tags, countryCode: country, state: state,
                languages: languages, directoryID: directoryID, clickCount: clicks)
    }

    static func main() {
        streamKeys()
        merging()
        recents()
        shelves()
        news()
        labels()
        picks()
        genres()
        storage()
        print(failures == 0 ? "\nAll radio directory tests passed." : "\n\(failures) failure(s).")
        exit(failures == 0 ? 0 : 1)
    }

    static func streamKeys() {
        print("stream keys")
        let key = RadioCatalog.streamKey
        check(key("http://Kexp.StreamGuys1.com/kexp160.aac") == key("https://kexp.streamguys1.com/kexp160.aac"),
              "scheme and host case don't matter")
        check(key("https://kexp.streamguys1.com/kexp160.aac?listenerid=abc&awparams=companionAds%3Atrue")
              == key("https://kexp.streamguys1.com/kexp160.aac"), "listener tracking parameters dropped")
        check(key("https://knkx-live-a.edge.audiocdn.com/6285_128k?aw_0_1st.playerid=jazz24.org&uuid=2kjx")
              == key("https://knkx-live-a.edge.audiocdn.com/6285_128k"), "aw_ and uuid parameters dropped")
        check(key("http://host.example:80/stream/") == key("https://host.example:443/stream"),
              "default ports and trailing slash dropped")
        check(key("http://shout.example:8000/;") == key("http://shout.example:8000/"), "Shoutcast /; is the root")
        check(key("http://shout.example:8000/live") != key("http://shout.example:8010/live"), "other ports differ")
        check(key("https://www.example.com/live") == key("https://example.com/live"), "www. dropped")
        check(key("https://stream.example/play?station=1") != key("https://stream.example/play?station=2"),
              "meaningful query parameters kept")
        check(key("https://stream.example/play?b=2&a=1") == key("https://stream.example/play?a=1&b=2"),
              "query order doesn't matter")
        check(key("https://as-hls.example/bbc_6music-audio%3d320000.m3u8")
              == key("http://as-hls.example/bbc_6music-audio=320000.m3u8"), "percent-encoding doesn't matter")
        check(key("  not a url ") == "not a url", "non-URLs fall back to trimmed lowercase")

        check(RadioCatalog.nameKey("KEXP 90.3!") == RadioCatalog.nameKey("kexp 90.3"), "names fold case and punctuation")
        check(RadioCatalog.nameKey("Rádio Nova") == "radionova", "names fold accents")
        check(RadioCatalog.siteKey("https://www.kexp.org/") == RadioCatalog.siteKey("http://kexp.org"),
              "same website, however it's written")
        check(RadioCatalog.siteKey("https://www.iheart.com/") == nil, "shared front pages don't count")
        check(RadioCatalog.siteKey("https://www.iheart.com/live/kiro-7135/") == "iheart.com/live/kiro-7135",
              "a station's own page on a shared host counts")
        check(RadioCatalog.webAddress("ftp://example.com/a") == nil, "only http(s) addresses")
        check(RadioCatalog.webAddress(" https://example.com/a ") == "https://example.com/a", "addresses trimmed")
    }

    static func merging() {
        print("your stations")
        let server = [
            station("7", "WFMU", "http://stream0.wfmu.org/freeform-high.aac", source: .server),
            station("3", "kexp", "http://kexp.streamguys1.com/kexp160.aac", source: .server,
                    home: "https://www.kexp.org/"),
        ]
        let saved = [
            station("phone:1", "KEXP", "https://kexp.streamguys1.com/kexp160.aac?listenerid=xyz", source: .phone,
                    favicon: "https://kexp.org/logo.png", tags: ["indie"], country: "US",
                    directoryID: "42c0308b-908d-4243-92e5-05d658ecb781"),
            station("phone:2", "Groove Salad", "https://ice6.somafm.com/groovesalad-128-mp3", source: .phone),
        ]
        let yours = RadioCatalog.yourStations(server: server, saved: saved)
        check(yours.map(\.id) == ["phone:2", "3", "7"], "one per stream, A to Z (got \(yours.map(\.id)))")
        let kexp = yours.first { $0.id == "3" }
        check(kexp?.source == .server, "the server copy wins")
        check(kexp?.favicon == "https://kexp.org/logo.png" && kexp?.tags == ["indie"],
              "and keeps the phone copy's logo and tags")
        check(kexp?.directoryID == "42c0308b-908d-4243-92e5-05d658ecb781", "and its directory link")
        check(kexp?.homePageUrl == "https://www.kexp.org/", "server fields aren't overwritten")

        let index = RadioCatalog.Index(yours)
        let directoryKEXP = station("rb:42c0308b-908d-4243-92e5-05d658ecb781", "KEXP: the greatest",
                                    "https://other.example/kexp.mp3",
                                    directoryID: "42c0308b-908d-4243-92e5-05d658ecb781")
        check(index.entry(for: directoryKEXP)?.id == "3", "matched by directory id even when the stream differs")
        let sameStream = station("rb:x", "Groove", "http://ice6.somafm.com/groovesalad-128-mp3/")
        check(index.entry(for: sameStream)?.id == "phone:2", "matched by stream")
        check(!index.contains(station("rb:y", "Other", "https://other.example/live")), "strangers aren't yours")
    }

    static func recents() {
        print("recently played")
        let yours = RadioCatalog.Index([
            station("phone:1", "KEXP", "https://kexp.streamguys1.com/kexp160.aac", source: .phone,
                    favicon: "https://kexp.org/logo.png"),
        ])
        let played = [
            station("rb:a", "KEXP preview", "http://kexp.streamguys1.com/kexp160.aac?listenerid=1"),
            station("rb:b", "FIP", "https://stream.radiofrance.fr/fip/fip.m3u8"),
            station("phone:1", "KEXP", "https://kexp.streamguys1.com/kexp160.aac", source: .phone),
            station("rb:c", "Radio Nova", "https://novazz.ice.infomaniak.ch/novazz-128.mp3"),
        ]
        let shown = RadioCatalog.recents(played, yours: yours, limit: 8)
        check(shown.map(\.id) == ["phone:1", "rb:b", "rb:c"], "saved copy shown once (got \(shown.map(\.id)))")
        check(shown.first?.favicon == "https://kexp.org/logo.png", "with its logo")
        check(RadioCatalog.recents(played, yours: yours, limit: 2).count == 2, "limit respected")
    }

    static func shelves() {
        print("shelf order")
        let stations = [
            station("a", "KEXP", "https://kexp.streamguys1.com/kexp160.aac", home: "https://www.kexp.org/",
                    country: "US", clicks: 1000),
            station("b", "KEXP 90.3 FM Seattle", "http://live-mp3-128.kexp.org/kexp128.mp3",
                    home: "http://kexp.org", country: "US", clicks: 160),
            station("c", "kexp", "https://kexp-mp3-128.streamguys1.com/kexp128.mp3", country: "US", clicks: 75),
            station("d", "KUOW", "https://kuow.example/live", home: "https://www.kuow.org", country: "US", clicks: 58),
            station("e", "KEXP", "https://kexp.streamguys1.com/kexp160.aac?listenerid=9", country: "US", clicks: 5),
        ]
        check(RadioCatalog.dedupe(stations).map(\.id) == ["a", "b", "d"],
              "same stream or same name in a country is a repeat")
        check(RadioCatalog.dedupe(stations, brands: true).map(\.id) == ["a", "d"],
              "brands: one station per website")
        let fr = station("f", "KEXP", "https://fr.example/kexp", country: "FR")
        check(RadioCatalog.dedupe([stations[0], fr]).count == 2, "the same name abroad is someone else")

        let ranked = RadioCatalog.byPopularity([
            station("x", "X", "https://x.example", clicks: 5),
            station("y", "Y", "https://y.example", clicks: 50),
            station("z", "Z", "https://z.example", clicks: 5),
            station("w", "W", "https://w.example"),
        ])
        check(ranked.map(\.id) == ["y", "x", "z", "w"], "most played first, ties keep their order")

        let near = RadioCatalog.nearbyShelf([
            [station("n1", "KEXP", "https://kexp.example/a", home: "https://kexp.org", clicks: 10)],
            [station("n2", "KEXP HD2", "https://kexp.example/b", home: "https://kexp.org/", clicks: 99),
             station("n3", "KNKX", "https://knkx.example/a", clicks: 50)],
        ], total: 24)
        check(near.map(\.id) == ["n1", "n3"], "closest search first, wider ones fill in without repeats")

        let languages = RadioCatalog.preferring(language: "english", [
            station("zh", "Chinese Radio", "https://zh.example", languages: ["chinese"]),
            station("en", "News Radio", "https://en.example", languages: ["american english"]),
            station("none", "Unknown", "https://none.example"),
        ])
        check(languages.map(\.id) == ["en", "none", "zh"], "the listener's language (or unknown) first")

        let spammy = station("s", "Every Genre FM", "https://spam.example",
                             tags: (1...20).map { "tag\($0)" }, clicks: 9000)
        let focused = (1...6).map { station("g\($0)", "Hip Hop \($0)", "https://g\($0).example",
                                            tags: ["hip hop"], clicks: 100 - $0) }
        check(RadioCatalog.genreShelf([spammy] + focused).first?.id == "g1", "genre lists skip tag spammers")
        check(RadioCatalog.genreShelf([spammy] + focused.prefix(2)).first?.id == "s",
              "unless that leaves too few to browse")

        let pages = RadioCatalog.pages((1...7).map { station("p\($0)", "P\($0)", "https://p\($0).example") }, rows: 3)
        check(pages.map(\.stations.count) == [3, 3, 1], "pages of three")

        let local = [station("l1", "Local Jazz", "https://jazz.example/live", directoryID: "u1")]
        let world = [
            station("w1", "Local Jazz", "http://jazz.example/live/", directoryID: "u1"),
            station("w2", "Other Jazz", "https://other.example/jazz", directoryID: "u2"),
            station("w3", "Same Station", "https://moved.example/jazz", directoryID: "u1"),
        ]
        check(RadioCatalog.withoutRepeats(of: local, in: world).map(\.id) == ["w2"],
              "Everywhere skips what the local list already shows")
    }

    static func news() {
        print("news & talk")
        let npr = station("npr", "NPR 24 Hour Program Stream", "https://npr.example",
                          tags: ["news", "news talk", "public radio"], country: "US", clicks: 1500)
        let kuow = station("kuow", "KUOW", "https://kuow.example", tags: ["public radio"], country: "US", clicks: 58)
        let kexp = station("kexp", "KEXP", "https://kexp.example", tags: ["indie", "live", "public radio"],
                           country: "US", clicks: 1000)
        let ws = station("ws", "BBC World Service", "https://ws.example", tags: ["bbc"], country: "GB", clicks: 2800)
        let one = station("r1", "BBC Radio 1", "https://r1.example", tags: ["bbc", "pop"], country: "GB", clicks: 900)
        let club = station("club", "#CLUB CHARTS", "https://club.example", tags: ["charts", "dance", "newsletter"],
                           clicks: 700)
        check(RadioCatalog.isNewsOrTalk(npr), "news tags count")
        check(RadioCatalog.isNewsOrTalk(kuow), "public radio with nothing musical counts")
        check(!RadioCatalog.isNewsOrTalk(kexp), "public radio music stations don't")
        check(RadioCatalog.isNewsOrTalk(ws), "World Service counts by name")
        check(!RadioCatalog.isNewsOrTalk(one), "a BBC pop station doesn't")
        check(!RadioCatalog.isNewsOrTalk(club), "\"newsletter\" isn't news")

        let rmc = station("rmc", "RMC Info Talk Sport", "https://rmc.example", tags: ["sports news"],
                          country: "FR", languages: ["french"], clicks: 4900)
        let fox = station("fox", "Fox News Radio", "https://fox.example", tags: ["news"], country: "US",
                          languages: ["american english"], clicks: 2700)
        let shelf = RadioCatalog.newsShelf(local: [kuow, npr, kexp], world: [rmc, ws, fox, npr],
                                           language: "english", localLimit: 10, total: 18)
        check(shelf.map(\.id) == ["npr", "kuow", "ws", "fox", "rmc"],
              "local first, then the world in your language, no repeats (got \(shelf.map(\.id)))")
        let capped = RadioCatalog.newsShelf(local: [kuow, npr], world: [ws, fox], language: nil, localLimit: 1, total: 3)
        check(capped.map(\.id) == ["npr", "ws", "fox"], "local part capped so the world still shows")
    }

    static func labels() {
        print("labels")
        func names(_ code: String) -> String? { ["FR": "France", "CH": "Switzerland"][code] }
        let kqed = station("k", "KQED", "https://k.example", tags: ["news", "public radio"], country: "US",
                           state: "California")
        check(RadioCatalog.subtitle(for: kqed, homeCountry: "US", countryName: names) == "California · News",
              "state at home, then the main genre")
        let tsf = station("t", "TSF Jazz", "https://t.example", tags: ["jazz"], country: "FR", state: "Île-de-France")
        check(RadioCatalog.subtitle(for: tsf, homeCountry: "US", countryName: names) == "France · Jazz",
              "the country abroad")
        let r4 = station("r4", "BBC Radio 4", "https://r4.example", tags: ["comedy", "drama", "news", "talk"],
                         country: "GB")
        check(RadioCatalog.subtitle(for: r4, homeCountry: "US", countryName: names) == "UK · News",
              "short country names; news before talk")
        let kexp = station("x", "KEXP", "https://x.example",
                           tags: ["afrobeats", "alternative", "ambient", "electronic", "folk", "hip hop",
                                  "indie", "jazz", "seattle"], country: "US", state: "Washington")
        check(RadioCatalog.subtitle(for: kexp, homeCountry: "US") == "Washington · Eclectic",
              "five or more genres read as Eclectic")
        check(RadioCatalog.subtitle(for: tsf, homeCountry: "US", showsPlace: false) == "Jazz",
              "Near you skips the place")
        let both = station("b", "B", "https://b.example", tags: ["indie rock", "alternative"])
        check(RadioCatalog.subtitle(for: both, homeCountry: "US", showsPlace: false) == "Indie · Alternative",
              "Near you shows two genres")
        let odd = station("o", "O", "https://o.example", tags: ["#top100", "128kbps", "radio", "seattle", "zydeco"],
                          state: "Seattle")
        check(RadioCatalog.subtitle(for: odd, homeCountry: nil, showsPlace: false) == "Zydeco",
              "an unknown genre falls back to a tidy tag")
        let bare = station("n", "N", "https://hostname.example/stream")
        check(RadioCatalog.subtitle(for: bare, homeCountry: "US") == nil, "nothing known, no subtitle (never a host)")
        var picked = bare
        picked.blurb = "Seattle · Indie"
        check(RadioCatalog.subtitle(for: picked, homeCountry: "US") == "Seattle · Indie", "curated blurbs win")

        check(RadioCatalog.nearLabel("Oakland, CA") == "Near Oakland, CA", "near label")
        check(RadioCatalog.nearLabel(nil) == "Near you", "near label without a place")
        check(RadioCatalog.countryLabel(code: "us", name: "United States") == "In the US", "In the US")
        check(RadioCatalog.countryLabel(code: "FR", name: "France") == "In France", "In France")
        check(RadioCatalog.countryLabel(code: nil, name: nil) == "Popular now", "no country at all")
        check(RadioCatalog.regionName("CA", countryCode: "US") == "California", "US state codes spelled out")
        check(RadioCatalog.regionName("BC", countryCode: "CA") == "British Columbia", "Canadian provinces too")
        check(RadioCatalog.regionName("NSW", countryCode: "AU") == "New South Wales", "and Australian states")
        check(RadioCatalog.regionName("Bayern", countryCode: "DE") == "Bayern", "other regions pass through")
        check(RadioCatalog.regionName(" ", countryCode: "US") == nil, "blank region is nil")
        check(RadioCatalog.directoryLanguage(forCode: "en") == "english", "en is english")
        check(RadioCatalog.directoryLanguage(forCode: "de") == "german", "de is german")
        check(RadioCatalog.directoryLanguage(forCode: nil) == nil, "no language code, no filter")
    }

    static func picks() {
        print("easy add")
        let all = RadioCatalog.picks
        check((16...24).contains(all.count), "16 to 24 curated stations (\(all.count))")
        check(Set(all.map(\.uuid)).count == all.count, "no duplicate uuids")
        let uuidShape = all.allSatisfy { $0.uuid.range(of: #"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"#,
                                                         options: .regularExpression) != nil }
        check(uuidShape, "uuids are Radio Browser stationuuids")
        check(all.allSatisfy { RadioCatalog.webAddress($0.stream)?.hasPrefix("https://") == true },
              "every fallback stream is https")
        check(all.allSatisfy { $0.blurb.contains(" · ") }, "every blurb reads Place · Genre")
        check(Set(all.map(\.flavour)) == Set(RadioCatalog.Flavour.allCases), "every flavour has stations")
        check(Set(all.map { RadioCatalog.streamKey($0.stream) }).count == all.count, "no two picks share a stream")

        let kexpID = "42c0308b-908d-4243-92e5-05d658ecb781"
        let found = [
            station("rb:\(kexpID)", "KEXP: The greatest radio station in the galaxy",
                    "https://kexp.streamguys1.com/kexp160.aac?listenerid=1", home: "https://www.kexp.org/",
                    favicon: "https://kexp.org/logo.png", tags: ["indie"], country: "US", directoryID: kexpID,
                    clicks: 1094),
        ]
        let resolved = RadioCatalog.resolve(all, found: found)
        check(resolved.map(\.directoryID) == all.map(\.uuid), "curated order kept")
        let kexp = resolved.first { $0.directoryID == kexpID }
        check(kexp?.name == "KEXP" && kexp?.blurb == "Seattle · Indie", "our name and blurb win")
        check(kexp?.streamUrl == "https://kexp.streamguys1.com/kexp160.aac?listenerid=1", "the directory's stream wins")
        check(kexp?.favicon == "https://kexp.org/logo.png" && kexp?.tags == ["indie"], "with its logo and tags")
        check(kexp?.id == "rb:\(kexpID)" && kexp?.source == .directory, "picks are directory previews")
        let npr = resolved.first { $0.name == "NPR" }
        check(npr?.streamUrl == "https://npr-ice.streamguys1.com/live.mp3", "missing from the directory: built-in stream")

        let pages = RadioCatalog.pickPages(resolved, rows: 3)
        check(pages.allSatisfy { $0.stations.count <= 3 }, "pages hold three at most")
        check(pages.first?.title == "News & talk", "first page is News & talk")
        let flavourOf = Dictionary(uniqueKeysWithValues: all.map { ($0.uuid, $0.flavour) })
        check(pages.allSatisfy { page in Set(page.stations.compactMap { $0.directoryID.flatMap { flavourOf[$0] } }).count == 1 },
              "a page never mixes flavours")
        check(pages.flatMap(\.stations).count == all.count, "every pick is on a page")
    }

    static func genres() {
        print("genres")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        func date(_ month: Int, _ day: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12))!
        }
        check(RadioCatalog.genres(on: date(12, 16), calendar: calendar).first?.id == "holiday", "Holiday leads in December")
        check(RadioCatalog.genres(on: date(11, 20), calendar: calendar).first?.id == "holiday", "and from mid-November")
        check(!RadioCatalog.genres(on: date(7, 4), calendar: calendar).contains { $0.id == "holiday" }, "not in July")
        let titles = RadioCatalog.genres.map(\.title)
        for wanted in ["Jazz", "Classical", "Electronic", "Indie", "Hip-hop", "Lo-fi", "Ambient", "Rock",
                       "Soul", "Country", "Latin", "Chill"] {
            check(titles.contains(wanted), "\(wanted) chip")
        }
        check(RadioCatalog.genres.allSatisfy { !$0.tags.isEmpty }, "every genre searches at least one tag")
    }

    static func storage() {
        print("saved stations")
        let saved = Station(id: "phone:1", source: .phone, name: "KEXP", streamUrl: "https://kexp.example",
                            homePageUrl: "https://kexp.org", favicon: "https://kexp.org/logo.png",
                            tags: ["indie"], countryCode: "US", directoryID: "uuid-1",
                            addedAt: Date(timeIntervalSince1970: 1_800_000_000))
        let data = try? JSONEncoder().encode([saved])
        let back = data.flatMap { try? JSONDecoder().decode([Station].self, from: $0) }
        check(back == [saved], "round-trips through JSON")
        let older = #"[{"id":"phone:2","name":"Old","streamUrl":"https://old.example"}]"#
        let decoded = try? JSONDecoder().decode([Station].self, from: Data(older.utf8))
        check(decoded?.first?.source == .phone && decoded?.first?.tags == [], "missing fields get defaults")
    }
}
