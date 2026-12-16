import Foundation

// Listen ▸ Concerts: artist-name matching, Ticketmaster / MusicBrainz /
// companion parsing, cards and months, distance, dates and cache keys.
// Compiled with the real ConcertMatching.swift.

@main
struct ConcertTests {
    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        if condition {
            print("  ok  \(message)")
        } else {
            failures += 1
            print("  FAIL \(message)")
        }
    }

    static let en = Locale(identifier: "en_US_POSIX")

    static func main() {
        matching()
        tributes()
        ticketmaster()
        musicBrainz()
        companion()
        listing()
        dates()
        geo()
        cache()
        print(failures == 0 ? "\nAll concert tests passed." : "\n\(failures) failure(s).")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: Matching

    static func matching() {
        print("artist names")
        let same: [(String, String)] = [
            ("The Beatles", "Beatles"),
            ("Beatles, The", "The Beatles"),
            ("AC/DC", "ACDC"),
            ("Sigur Rós", "Sigur Ros"),
            ("Florence + the Machine", "Florence and The Machine"),
            ("Simon & Garfunkel", "Simon and Garfunkel"),
            ("alt\u{2010}J", "alt-J"),
            ("Beyoncé", "BEYONCE"),
            ("Guns N' Roses", "Guns N Roses"),
            ("Tyler, The Creator", "Tyler, the Creator"),
            ("ＭＵＳＥ", "Muse"),
            ("!!!", "!!!"),
            ("The The", "The The"),
        ]
        for (a, b) in same {
            check(ConcertMatching.isSameArtist(a, b), "\"\(a)\" is \"\(b)\"")
        }
        let different: [(String, String)] = [
            ("Taylor Swift", "Taylor Swift Tribute"),
            ("Muse", "Museum Night"),
            ("Muse", "Amuse"),
            ("Phoebe Bridgers", "Phoebe"),
            ("Prince", "The Revolution"),
            ("!!!", "Chk Chk Chk"),
            ("The The", "The"),
            ("", ""),
        ]
        for (a, b) in different {
            check(!ConcertMatching.isSameArtist(a, b), "\"\(a)\" is not \"\(b)\"")
        }
        check(ConcertMatching.key("The Beatles") == "beatles", "key drops a leading The")
        check(ConcertMatching.key("The 1975") == "1975", "key keeps digits")
    }

    static func tributes() {
        print("tributes and add-ons")
        let dropped: [(String, String)] = [
            ("The Music of Taylor Swift", "Taylor Swift"),
            ("Candlelight: The Best of Coldplay", "Coldplay"),
            ("Candlelight: Coldplay", "Coldplay"),
            ("A Tribute to Prince", "Prince"),
            ("Taylor Swift Tribute Night", "Taylor Swift"),
            ("Taylor Swift Night", "Taylor Swift"),
            ("Taylor Swift Dance Party", "Taylor Swift"),
            ("Olivia Rodrigo vs Taylor Swift", "Taylor Swift"),
            ("Olivia Rodrigo vs Taylor Swift", "Olivia Rodrigo"),
            ("Parking: Muse", "Muse"),
            ("Muse - VIP Packages", "Muse"),
            ("PARKING PASSES ONLY Phoebe Bridgers", "Phoebe Bridgers"),
            ("Outside Lands 2027 - Car Camping", "Muse"),
            ("Purple Rain: A Tribute", "Prince"),
            ("An Evening of Elton John", "Elton John"),
            ("The Jimi Hendrix Experience", "Jimi Hendrix"),
        ]
        for (event, artist) in dropped {
            check(ConcertMatching.isTributeOrAddOn(eventName: event, artist: artist),
                  "drops \"\(event)\" for \(artist)")
        }
        let kept: [(String, String)] = [
            ("Coldplay: Music of the Spheres World Tour", "Coldplay"),
            ("Muse - Will Of The People World Tour", "Muse"),
            ("Phoebe Bridgers: The Reunion Tour", "Phoebe Bridgers"),
            ("The Revolution: A Tribute to Prince", "The Revolution"),
            ("Billy Strings - Night 2", "Billy Strings"),
            ("Billy Strings Night One", "Billy Strings"),
            ("An Evening with Elton John", "Elton John"),
            ("Outside Lands Music & Arts Festival 2027", "Muse"),
            ("Karaoke Kalk", "Karaoke Kalk"),
            ("Phish", "Phish"),
            ("", "Phish"),
        ]
        for (event, artist) in kept {
            check(!ConcertMatching.isTributeOrAddOn(eventName: event, artist: artist),
                  "keeps \"\(event)\" for \(artist)")
        }
    }

    // MARK: Ticketmaster

    static func tmEvent(
        id: String, name: String, attractions: [String], day: String = "2027-03-14",
        time: String = "\"19:30:00\"", status: String = "onsale", dateTBA: Bool = false, timeTBA: Bool = false,
        venue: String = """
        {"name": "Fox Theater - Oakland", "type": "venue", "id": "KovZpZAEkn6A", "postalCode": "94612",
         "timezone": "America/Los_Angeles", "city": {"name": "Oakland"},
         "state": {"name": "California", "stateCode": "CA"},
         "country": {"name": "United States Of America", "countryCode": "US"},
         "address": {"line1": "1807 Telegraph Ave"},
         "location": {"longitude": "-122.27006", "latitude": "37.808376"}}
        """
    ) -> String {
        let lineup = attractions.enumerated().map { index, name in
            """
            {"name": "\(name)", "type": "attraction", "id": "K8vZ91\(index)", "locale": "en-us",
             "classifications": [{"primary": true, "segment": {"id": "KZFzniwnSyZfZ7v7nJ", "name": "Music"}}]}
            """
        }.joined(separator: ",")
        return """
        {
          "name": "\(name)", "type": "event", "id": "\(id)", "test": false,
          "url": "https://www.ticketmaster.com/event/\(id)", "locale": "en-us",
          "images": [
            {"ratio": "3_2", "url": "https://s1.ticketm.net/dam/a/\(id)_ARTIST_PAGE_3_2.jpg", "width": 305, "height": 203, "fallback": false},
            {"ratio": "16_9", "url": "https://s1.ticketm.net/dam/a/\(id)_RETINA_PORTRAIT_16_9.jpg", "width": 640, "height": 360, "fallback": false},
            {"ratio": "16_9", "url": "https://s1.ticketm.net/dam/a/\(id)_TABLET_LANDSCAPE_16_9.jpg", "width": 1024, "height": 576, "fallback": false},
            {"ratio": "16_9", "url": "https://s1.ticketm.net/dam/c/fallback_16_9.jpg", "width": 1024, "height": 576, "fallback": true}
          ],
          "sales": {"public": {"startDateTime": "2026-11-01T17:00:00Z", "startTBD": false}},
          "dates": {
            "start": {"localDate": "\(day)", "localTime": \(time), "dateTime": "2027-03-15T02:30:00Z",
                      "dateTBD": false, "dateTBA": \(dateTBA), "timeTBA": \(timeTBA), "noSpecificTime": false},
            "timezone": "America/Los_Angeles", "status": {"code": "\(status)"}, "spanMultipleDays": false
          },
          "classifications": [{"primary": true, "segment": {"id": "KZFzniwnSyZfZ7v7nJ", "name": "Music"},
                               "genre": {"id": "KnvZfZ7vAeA", "name": "Rock"}}],
          "_links": {"self": {"href": "/discovery/v2/events/\(id)?locale=en-us"}},
          "_embedded": {"venues": [\(venue)], "attractions": [\(lineup)]}
        }
        """
    }

    static func ticketmaster() {
        print("ticketmaster")
        let festivalLineup = ["Muse", "Phoebe Bridgers", "Bleachers", "beabadoobee", "Giant Rooks", "alt-J"]
        let events = [
            tmEvent(id: "G5vReal1", name: "Phoebe Bridgers: The Reunion Tour", attractions: ["Phoebe Bridgers"]),
            tmEvent(id: "G5vReal1", name: "Phoebe Bridgers: The Reunion Tour", attractions: ["Phoebe Bridgers"]),
            tmEvent(id: "G5vTrib1", name: "The Music of Phoebe Bridgers by Candlelight",
                    attractions: ["Phoebe Bridgers", "Listen Up Strings"]),
            tmEvent(id: "G5vTrib2", name: "Motion Sickness: A Phoebe Bridgers Tribute",
                    attractions: ["Motion Sickness - Phoebe Bridgers Tribute"]),
            tmEvent(id: "G5vFest1", name: "Outside Lands Music & Arts Festival - 3 Day Pass",
                    attractions: festivalLineup, day: "2027-08-06"),
            tmEvent(id: "G5vFest2", name: "Phoebe Fan Fest", attractions: ["DJ Garden State", "The Cozy Kids"]),
            tmEvent(id: "G5vPark1", name: "PARKING PASSES ONLY Phoebe Bridgers", attractions: ["Phoebe Bridgers"]),
            tmEvent(id: "G5vCanc1", name: "Phoebe Bridgers", attractions: ["Phoebe Bridgers"], status: "cancelled"),
            tmEvent(id: "G5vTBA01", name: "Phoebe Bridgers", attractions: ["Phoebe Bridgers"], dateTBA: true),
            tmEvent(id: "G5vNoTim", name: "Phoebe Bridgers with Julien Baker", attractions: ["Phoebe Bridgers", "Julien Baker"],
                    day: "2027-03-20", time: "\"20:00:00\"", timeTBA: true),
            tmEvent(id: "G5vObjTm", name: "Phoebe Bridgers", attractions: ["Phoebe Bridgers"], day: "2027-04-02",
                    time: "{\"hour\": 20}",
                    venue: """
                    {"name": "Red Rocks Amphitheatre", "city": {"name": "Morrison"},
                     "state": {"name": "Colorado", "stateCode": "CO"}, "country": {"countryCode": "US"},
                     "location": {"longitude": -105.2057, "latitude": 39.6654}, "timezone": "America/Denver"}
                    """),
            """
            {"name": "Phoebe Bridgers", "id": "G5vNoLine", "dates": {"start": {"localDate": "2027-05-01"}}}
            """,
            """
            {"name": "Broken: no id", "dates": {"start": {"localDate": "2027-05-02"}}}
            """,
        ]
        let page = """
        {"_embedded": {"events": [\(events.joined(separator: ","))]},
         "_links": {"self": {"href": "/discovery/v2/events.json?keyword=Phoebe%20Bridgers&page=0&size=30"}},
         "page": {"size": 30, "totalElements": \(events.count), "totalPages": 1, "number": 0}}
        """
        guard let parsed = try? TicketmasterEvents.parse(Data(page.utf8), artist: "Phoebe Bridgers") else {
            check(false, "the fixture parses")
            return
        }
        let ids = parsed.map(\.id)
        check(ids == ["tm:G5vReal1", "tm:G5vFest1", "tm:G5vNoTim", "tm:G5vObjTm"],
              "only the artist's own shows survive (got \(ids))")
        if let show = parsed.first {
            check(show.artist == "Phoebe Bridgers" && show.title == "Phoebe Bridgers: The Reunion Tour", "artist and title")
            check(show.day == "2027-03-14" && show.time == "19:30:00", "venue-local date and time")
            check(show.timeZone == "America/Los_Angeles", "time zone")
            check(show.venue == "Fox Theater - Oakland" && show.city == "Oakland" && show.region == "CA"
                  && show.countryCode == "US", "venue, city, state code, country")
            check(abs((show.latitude ?? 0) - 37.808376) < 0.0001 && abs((show.longitude ?? 0) + 122.27006) < 0.0001,
                  "coordinates sent as strings")
            check(show.ticketsURL == "https://www.ticketmaster.com/event/G5vReal1", "ticket page")
            check(show.imageURL?.contains("TABLET_LANDSCAPE_16_9") == true, "a real 16:9 picture, not the fallback")
            check(!show.isFestival && show.source == .ticketmaster, "a concert from Ticketmaster")
            check(show.placeLine == "Fox Theater - Oakland · Oakland, CA", "venue · city line")
            check(show.hasOwnTitle, "a tour name is worth showing")
        }
        if parsed.count == 4 {
            check(parsed[1].isFestival, "a festival with the artist on its bill is kept as a festival")
            check(parsed[2].time == nil, "time to be announced means no time")
            check(parsed[3].time == nil && parsed[3].day == "2027-04-02", "a localTime object doesn't sink the event")
            check(abs((parsed[3].latitude ?? 0) - 39.6654) < 0.0001, "coordinates sent as numbers")
            check(parsed[3].timeZone == "America/Los_Angeles", "the event's zone wins over the venue's")
        }

        let none = """
        {"_links": {"self": {"href": "/discovery/v2/events.json?keyword=Nobody&page=0&size=30"}},
         "page": {"size": 30, "totalElements": 0, "totalPages": 0, "number": 0}}
        """
        check((try? TicketmasterEvents.parse(Data(none.utf8), artist: "Nobody"))?.isEmpty == true,
              "no results: no _embedded, no shows, no error")
        check((try? TicketmasterEvents.parse(Data("{\"fault\": {}}".utf8), artist: "X"))?.isEmpty == true,
              "an error body parses to nothing")
        check((try? TicketmasterEvents.parse(Data("not json".utf8), artist: "X")) == nil, "garbage throws")

        let url = TicketmasterEvents.url(apiKey: "k3y", artist: "Florence + the Machine",
                                         latitude: 37.8, longitude: -122.27)?.absoluteString ?? ""
        check(url.hasPrefix("https://app.ticketmaster.com/discovery/v2/events.json?"), "events endpoint")
        check(url.contains("apikey=k3y"), "api key")
        check(url.contains("keyword=Florence%20%2B%20the%20Machine"), "a + in a name is encoded, not a space")
        check(url.contains("classificationName=music"), "music only")
        check(url.contains("sort=date%2Casc"), "soonest first")
        check(url.contains("locale=%2A"), "every locale")
        check(url.contains("geoPoint=9q9p") && url.contains("radius=150") && url.contains("unit=miles"),
              "geohash and radius near a place (got \(url))")
        let anywhere = TicketmasterEvents.url(apiKey: "k", artist: "Simon & Garfunkel")?.absoluteString ?? ""
        check(anywhere.contains("keyword=Simon%20%26%20Garfunkel") && !anywhere.contains("geoPoint"),
              "anywhere: no geoPoint, & encoded")
        check(TicketmasterEvents.rejectsKey(status: 401) && TicketmasterEvents.rejectsKey(status: 403)
              && !TicketmasterEvents.rejectsKey(status: 429), "401/403 reject the key, 429 doesn't")
    }

    // MARK: MusicBrainz

    static func musicBrainz() {
        print("musicbrainz")
        let page = """
        {"created": "2026-12-16T19:48:49.107Z", "count": 6, "offset": 0, "events": [
          {"id": "675127cc-2c4d-49df-bb4b-159687733f88", "type": "Festival", "score": 100, "name": "Southside 2027",
           "life-span": {"begin": "2027-06-18", "end": "2027-06-20"},
           "relations": [
             {"type": "main performer", "type-id": "936c7c95-3156-3889-a062-8a0cd57f8946", "direction": "backward",
              "artist": {"id": "5fd29907-c3c5-4b1d-a799-7cf9bbd288fc", "name": "Angine de Poitrine", "sort-name": "Angine de Poitrine"}},
             {"type": "main performer", "type-id": "936c7c95-3156-3889-a062-8a0cd57f8946", "direction": "backward",
              "artist": {"id": "96855c21-b832-4366-ba12-0d2330c36a86", "name": "Phoebe Bridgers", "sort-name": "Bridgers, Phoebe"}},
             {"type": "held at", "type-id": "e2c6f697-07dc-38b1-be0b-83d740165532", "direction": "backward",
              "place": {"id": "6dc16f15-044d-4e92-9609-e3ae4cfadab0", "name": "Flugplatz Neuhausen ob Eck"}}
           ]},
          {"id": "8b1f6a2e-1111-4c4d-9a9a-000000000001", "score": 100, "name": "Phoebe Bridgers at Blackweir Fields",
           "life-span": {"begin": "2027-06-23", "end": "2027-06-23"}, "time": "19:00",
           "relations": [
             {"type": "support act", "artist": {"id": "x", "name": "CHVRCHES"}},
             {"type": "main performer", "artist": {"id": "96855c21-b832-4366-ba12-0d2330c36a86", "name": "Phoebe Bridgers"}},
             {"type": "held in", "area": {"id": "a", "name": "Cardiff"}}
           ]},
          {"id": "8b1f6a2e-1111-4c4d-9a9a-000000000002", "score": 90, "name": "Hosted night",
           "life-span": {"begin": "2027-07-01"},
           "relations": [{"type": "host", "artist": {"id": "96855c21", "name": "Phoebe Bridgers"}}]},
          {"id": "8b1f6a2e-1111-4c4d-9a9a-000000000003", "score": 80, "name": "Called off",
           "cancelled": true, "life-span": {"begin": "2027-07-02"},
           "relations": [{"type": "main performer", "artist": {"id": "96855c21", "name": "Phoebe Bridgers"}}]},
          {"id": "8b1f6a2e-1111-4c4d-9a9a-000000000004", "score": 70, "name": "Some month",
           "life-span": {"begin": "2027-08"},
           "relations": [{"type": "main performer", "artist": {"id": "96855c21", "name": "Phoebe Bridgers"}}]},
          {"id": "8b1f6a2e-1111-4c4d-9a9a-000000000005", "score": 60, "name": "Phoebe Bridgers Night",
           "life-span": {"begin": "2027-08-09"},
           "relations": [{"type": "main performer", "artist": {"id": "zz", "name": "Phoebe Bridgers Tribute Band"}}]}
        ]}
        """
        guard let parsed = try? MusicBrainzEvents.parse(Data(page.utf8), artist: "Phoebe Bridgers") else {
            check(false, "the fixture parses")
            return
        }
        check(parsed.map(\.id) == ["mb:675127cc-2c4d-49df-bb4b-159687733f88", "mb:8b1f6a2e-1111-4c4d-9a9a-000000000001"],
              "performers with full dates, not hosts, cancelled, month-only or other acts (got \(parsed.map(\.id)))")
        if parsed.count == 2 {
            let fest = parsed[0]
            check(fest.isFestival && fest.title == "Southside 2027", "festival type and name")
            check(fest.day == "2027-06-18" && fest.endDay == "2027-06-20", "festival days")
            check(fest.venue == "Flugplatz Neuhausen ob Eck" && fest.placeID == "6dc16f15-044d-4e92-9609-e3ae4cfadab0",
                  "held-at place kept for lookup")
            check(fest.infoURL == "https://musicbrainz.org/event/675127cc-2c4d-49df-bb4b-159687733f88", "event page link")
            check(fest.ticketsURL == nil && fest.source == .musicBrainz, "no ticket link from MusicBrainz")
            let gig = parsed[1]
            check(!gig.isFestival && gig.time == "19:00" && gig.city == "Cardiff" && gig.endDay == nil,
                  "a single show with a time and a held-in area")
        }

        let place = """
        {"id": "6dc16f15-044d-4e92-9609-e3ae4cfadab0", "type-id": null, "name": "Flugplatz Neuhausen ob Eck",
         "coordinates": {"longitude": 8.903889, "latitude": 47.976389},
         "area": {"name": "Neuhausen ob Eck", "disambiguation": "", "type": null, "sort-name": "Neuhausen ob Eck",
                  "type-id": null, "id": "971cfb7c-4ad2-4cc3-aa75-2ee4c57a385b"},
         "disambiguation": "", "type": null, "life-span": {"ended": false, "end": null, "begin": "1936"}, "address": ""}
        """
        let looked = try? MusicBrainzEvents.parsePlace(Data(place.utf8))
        check(looked?.city == "Neuhausen ob Eck" && abs((looked?.latitude ?? 0) - 47.976389) < 0.0001,
              "place lookup: area and coordinates")
        let placed = MusicBrainzEvents.apply(["6dc16f15-044d-4e92-9609-e3ae4cfadab0": looked!], to: parsed)
        check(placed.first?.city == "Neuhausen ob Eck" && placed.first?.longitude != nil, "places fill in town and coordinates")
        check(placed.last?.city == "Cardiff" && placed.last?.latitude == nil, "events without a looked-up place keep theirs")

        let url = MusicBrainzEvents.searchURL(artist: "Florence + the \"Machine\"", from: "2026-12-16")?.absoluteString ?? ""
        check(url.hasPrefix("https://musicbrainz.org/ws/2/event?query="), "event search endpoint")
        check(url.contains("artist%3A%22Florence%20%2B%20the%20%5C%22Machine%5C%22%22"), "quoted, escaped artist phrase")
        check(url.contains("begin%3A%5B2026-12-16%20TO%20%2A%5D"), "from today on")
        check(url.contains("fmt=json"), "json")
        check(MusicBrainzEvents.placeURL(id: "6dc16f15-044d-4e92-9609-e3ae4cfadab0")?.absoluteString
              == "https://musicbrainz.org/ws/2/place/6dc16f15-044d-4e92-9609-e3ae4cfadab0?fmt=json", "place lookup URL")
        check(MusicBrainzEvents.placeURL(id: "../../oops") == nil, "only real MBIDs get looked up")
        let busy = "{\"error\": \"The MusicBrainz web server is currently busy. Please try again later.\"}"
        check((try? MusicBrainzEvents.parse(Data(busy.utf8), artist: "X"))?.isEmpty == true, "busy answer: nothing")
    }

    // MARK: Companion

    static func companion() {
        print("companion")
        let off = try? CompanionConcerts.parse(Data("{\"enabled\": false, \"concerts\": [], \"note\": \"no key\"}".utf8))
        check(off?.enabled == false && off?.concerts.isEmpty == true && off?.note == "no key", "server without a key")
        let on = """
        {"enabled": true, "source": "ticketmaster",
         "concerts": [
           {"id": "tm:G5vReal1", "artist": "Phoebe Bridgers", "title": "Phoebe Bridgers: The Reunion Tour",
            "day": "2027-03-14", "time": "19:30:00", "timeZone": "America/Los_Angeles", "venue": "Fox Theater - Oakland",
            "city": "Oakland", "region": "CA", "countryCode": "US", "latitude": 37.808376, "longitude": -122.27006,
            "ticketsURL": "https://www.ticketmaster.com/event/G5vReal1", "source": "ticketmaster", "isFestival": false,
            "somethingNew": 1},
           {"id": "tm:Lean", "artist": "Muse", "day": "2027-05-01"},
           {"artist": "Broken"}
         ],
         "checked": ["Phoebe Bridgers", "Muse", "Bleachers"], "failed": ["Giant Rooks"]}
        """
        let page = try? CompanionConcerts.parse(Data(on.utf8))
        check(page?.enabled == true && page?.concerts.count == 2, "two shows decode, a broken one is skipped")
        check(page?.concerts.last?.title == "Muse" && page?.concerts.last?.source == .ticketmaster
              && page?.concerts.last?.isFestival == false, "missing fields get sensible defaults")
        check(page?.checked == ["Phoebe Bridgers", "Muse", "Bleachers"] && page?.failed == ["Giant Rooks"],
              "checked and failed artists")
        let roundTrip = (try? JSONEncoder().encode(page!.concerts)).flatMap { try? JSONDecoder().decode([Concert].self, from: $0) }
        check(roundTrip == page?.concerts, "concerts round-trip through the cache encoding")
    }

    // MARK: Listing

    static func show(_ id: String, _ artist: String, _ day: String, time: String? = nil, venue: String? = "Venue",
                     city: String? = "Town", endDay: String? = nil, lat: Double? = nil, lon: Double? = nil) -> Concert {
        Concert(id: id, artist: artist, title: artist, day: day, endDay: endDay, time: time,
                venue: venue, city: city, latitude: lat, longitude: lon, source: .ticketmaster)
    }

    static func listing() {
        print("cards")
        let order = ["Muse", "Phoebe Bridgers", "Bleachers"]
        let concerts = [
            show("tm:fest", "Bleachers", "2027-06-18", endDay: "2027-06-20"),
            show("tm:fest", "Muse", "2027-06-18", endDay: "2027-06-20"),
            show("tm:fest", "Phoebe Bridgers", "2027-06-18", endDay: "2027-06-20"),
            show("tm:late", "Phoebe Bridgers", "2027-03-14", time: "20:00:00"),
            show("tm:early", "Bleachers", "2027-03-14", time: "19:00:00"),
            show("tm:dupe-a", "Muse", "2027-04-01", venue: "The Fillmore", city: "San Francisco"),
            show("tm:dupe-b", "Muse", "2027-04-01", venue: "The Fillmore", city: "San Francisco"),
            show("tm:past", "Muse", "2026-12-15"),
            show("tm:ongoing", "Muse", "2026-12-15", endDay: "2026-12-17"),
            show("tm:bad", "Muse", "2027-13-40"),
        ]
        let shows = ConcertListing.shows(concerts, artistOrder: order, today: "2026-12-16")
        check(shows.map(\.id) == ["tm:ongoing", "tm:early", "tm:late", "tm:dupe-a", "tm:fest"],
              "soonest first, by time within a day, past and bad dates dropped, same night once (got \(shows.map(\.id)))")
        if let fest = shows.last {
            check(fest.concert.artist == "Muse" && fest.artists == ["Muse", "Phoebe Bridgers", "Bleachers"],
                  "one card per event, best-ranked artist leads")
            check(fest.artistLine == "Muse + 2 more", "artist line for three")
        }
        let pair = ConcertListing.Show(concert: show("x", "Muse", "2027-01-01"), artists: ["Muse", "Bleachers"])
        check(pair.artistLine == "Muse + Bleachers", "artist line for two")

        print("near")
        let oakland = (37.80, -122.27)
        let placed = ConcertListing.shows([
            show("tm:sf", "Muse", "2027-01-10", lat: 37.7841, lon: -122.4330),
            show("tm:la", "Muse", "2027-01-11", venue: "Hollywood Bowl", lat: 34.1122, lon: -118.3391),
            show("tm:unknown", "Muse", "2027-01-12", venue: "Somewhere"),
        ], artistOrder: order, today: "2026-12-16")
        let ticketmasterNear = ConcertListing.near(placed, latitude: oakland.0, longitude: oakland.1, miles: 150, keepUnplaced: true)
        check(ticketmasterNear.near.map(\.id) == ["tm:sf", "tm:unknown"] && ticketmasterNear.elsewhere == 1,
              "Ticketmaster: far shows drop, unplaced ones stay")
        let brainzNear = ConcertListing.near(placed, latitude: oakland.0, longitude: oakland.1, miles: 150, keepUnplaced: false)
        check(brainzNear.near.map(\.id) == ["tm:sf"] && brainzNear.elsewhere == 2,
              "MusicBrainz: unplaced shows count as elsewhere")

        print("months")
        let spread = ConcertListing.shows([
            show("a", "Muse", "2026-12-20"),
            show("b", "Muse", "2026-12-28"),
            show("c", "Muse", "2027-01-05"),
            show("d", "Muse", "2027-03-01"),
        ], artistOrder: order, today: "2026-12-16")
        let months = ConcertListing.months(spread, currentYear: 2026, locale: en)
        check(months.map(\.title) == ["December", "January 2027", "March 2027"],
              "month titles, year shown outside this one (got \(months.map(\.title)))")
        check(months.map(\.id) == ["2026-12", "2027-01", "2027-03"] && months.first?.shows.count == 2, "grouped by month")
    }

    // MARK: Dates

    static func dates() {
        print("dates")
        check(ConcertDates.isDay("2027-03-14") && !ConcertDates.isDay("2027-03") && !ConcertDates.isDay("2027-3-14")
              && !ConcertDates.isDay("2027-13-01") && !ConcertDates.isDay("tomorrow"), "full yyyy-MM-dd only")
        let block = ConcertDates.block("2027-03-14", locale: en)
        check(block == ConcertDates.Block(day: "14", month: "MAR", weekday: "SUN"), "date block (got \(String(describing: block)))")
        check(ConcertDates.block("2027-01-01", locale: en)?.weekday == "FRI", "no slide to the day before")
        let time = ConcertDates.timeLabel("19:30:00", locale: en) ?? ""
        check(time.hasPrefix("7:30") && time.uppercased().contains("PM"), "7:30 PM on the venue's clock (got \(time))")
        check(ConcertDates.timeLabel(nil) == nil && ConcertDates.timeLabel("soon") == nil, "no time, no label")
        let span = ConcertDates.spanLabel(day: "2027-06-18", endDay: "2027-06-20", locale: en) ?? ""
        check(span.contains("Jun") && span.contains("18") && span.contains("20"), "festival span (got \(span))")
        check(ConcertDates.spanLabel(day: "2027-06-18", endDay: nil) == nil
              && ConcertDates.spanLabel(day: "2027-06-18", endDay: "2027-06-18") == nil, "one day: no span")

        let utc = TimeZone(identifier: "UTC")!
        check(ConcertDates.today(Date(timeIntervalSince1970: 1_797_465_600), in: utc) == "2026-12-17", "today as yyyy-MM-dd")
        let chicago = Concert(id: "x", artist: "Muse", title: "Muse", day: "2027-04-10", time: "20:00:00",
                              timeZone: "America/Chicago", source: .ticketmaster)
        let timed = ConcertDates.calendarSpan(chicago)
        let expected = ISO8601DateFormatter().date(from: "2027-04-11T01:00:00Z")
        check(timed?.start == expected && timed?.isAllDay == false, "8 PM in Chicago is 01:00 UTC the next day")
        check(timed.map { $0.end.timeIntervalSince($0.start) } == 3 * 60 * 60, "a show runs three hours")
        check(timed?.timeZone?.identifier == "America/Chicago", "entry in the venue's zone")
        let fest = Concert(id: "y", artist: "Muse", title: "Fest", day: "2027-06-18", endDay: "2027-06-20",
                           source: .musicBrainz, isFestival: true)
        let allDay = ConcertDates.calendarSpan(fest, deviceZone: utc)
        check(allDay?.isAllDay == true && allDay.map { $0.end.timeIntervalSince($0.start) } == 2 * 24 * 60 * 60,
              "festival: all-day across its days")
    }

    // MARK: Geo

    static func geo() {
        print("distance")
        let sfToOakland = ConcertGeo.miles(37.7749, -122.4194, 37.8044, -122.2712)
        check(sfToOakland > 7 && sfToOakland < 10, "SF to Oakland ~8 miles (got \(Int(sfToOakland)))")
        let sfToLA = ConcertGeo.miles(37.7749, -122.4194, 34.0522, -118.2437)
        check(sfToLA > 330 && sfToLA < 360, "SF to LA ~347 miles (got \(Int(sfToLA)))")
        check(ConcertGeo.geohash(latitude: 57.64911, longitude: 10.40744, precision: 11) == "u4pruydqqvj",
              "geohash matches the reference value")
        check(ConcertGeo.geohash(latitude: 37.8, longitude: -122.27).count == 7, "seven characters by default")
        check(ConcertGeo.isWithin(show("x", "Muse", "2027-01-01"), latitude: 0, longitude: 0, miles: 10) == nil,
              "no coordinates: unknown, not far")
    }

    // MARK: Cache

    static func cache() {
        print("cache")
        check(ConcertCacheKey.fileName(source: "tm", latitude: 37.8044, longitude: -122.2712)
              == "concerts-tm-37.8_-122.3.json", "rounded to a tenth of a degree")
        check(ConcertCacheKey.fileName(source: "tm", latitude: 37.76, longitude: -122.31)
              == ConcertCacheKey.fileName(source: "tm", latitude: 37.84, longitude: -122.25),
              "across town: same file")
        check(ConcertCacheKey.fileName(source: "tm", latitude: -0.04, longitude: 0.01) == "concerts-tm-0.0_0.0.json",
              "no -0.0")
        check(ConcertCacheKey.fileName(source: "mb", latitude: nil, longitude: nil) == "concerts-mb-anywhere.json",
              "MusicBrainz searches everywhere: one file")
        check(ConcertCacheKey.fileName(source: "tm", latitude: 37.8, longitude: -122.3)
              != ConcertCacheKey.fileName(source: "companion", latitude: 37.8, longitude: -122.3), "keyed by source")
        check(ConcertCacheKey.artistKey("The Beatles") == ConcertCacheKey.artistKey("beatles")
              && ConcertCacheKey.artistKey("!!!") == "!!!", "artist keys")

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var file = ConcertCacheFile()
        file.store([show("tm:1", "Muse", "2027-01-01"), show("tm:2", "Bleachers", "2027-01-02")],
                   for: "Muse", at: now.addingTimeInterval(-60))
        file.store([], for: "Bleachers", at: now.addingTimeInterval(-13 * 60 * 60))
        check(file.concerts(for: ["Muse", "Bleachers", "Phoebe Bridgers"]).map(\.id) == ["tm:1"],
              "an artist's entry only holds their shows")
        check(file.stale(["Muse", "Bleachers", "Phoebe Bridgers", "muse"], now: now) == ["Bleachers", "Phoebe Bridgers"],
              "older than 12 hours or missing is stale; repeats asked once")
        check(file.hasAny(["Phoebe Bridgers", "Muse"]) && !file.hasAny(["Phoebe Bridgers"]), "hasAny")
        check(file.checkedAt(["Muse", "Bleachers"]) == now.addingTimeInterval(-13 * 60 * 60), "oldest check")
        let encoded = try? JSONEncoder().encode(file)
        let decoded = encoded.flatMap { try? JSONDecoder().decode(ConcertCacheFile.self, from: $0) }
        check(decoded?.concerts(for: ["Muse"]).map(\.id) == ["tm:1"], "the cache file round-trips")
        check(Set(file.concerts(for: ["Bleachers", "Muse"]).map(\.id)) == Set(file.concerts(for: ["Muse", "Bleachers"]).map(\.id)),
              "artist order doesn't change what's cached")
    }
}
