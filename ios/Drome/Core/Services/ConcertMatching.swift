// Listen ▸ Concerts, the parts that need no network or UI: is a Ticketmaster
// or MusicBrainz event really one of the listener's artists, reading both
// services' JSON, folding duplicates into cards, months, distance and the
// cache's file names. Foundation only, so the swiftc test runner
// (ios/scripts/run-concerts-tests.sh) checks the same file the app ships.
//
// macOS is in the guard for that test runner. The tvOS app compiles this
// folder too and has no Concerts page.
#if os(iOS) || os(macOS)
import Foundation

/// One show by one of the listener's artists. A festival with two of their
/// artists on the bill is two of these sharing an `id`; `ConcertListing`
/// folds them into one card.
struct Concert: Codable, Hashable, Identifiable, Sendable {
    enum Source: String, Codable, Sendable {
        case ticketmaster
        case musicBrainz
    }

    /// "tm:<event id>" or "mb:<event MBID>".
    var id: String
    /// The listener's artist, spelled the way their library spells it.
    var artist: String
    /// The event's own name: a tour, a festival, or just the artist.
    var title: String
    /// First day, yyyy-MM-dd, on the venue's calendar.
    var day: String
    /// Last day of a festival that runs longer than one.
    var endDay: String?
    /// Start time on the venue's clock ("19:30:00"), once announced.
    var time: String?
    /// The venue's time zone ("America/Los_Angeles").
    var timeZone: String?
    var venue: String?
    var city: String?
    /// State or province ("CA").
    var region: String?
    var countryCode: String?
    var latitude: Double?
    var longitude: Double?
    /// The ticket page (Ticketmaster).
    var ticketsURL: String?
    /// The event's page when there are no tickets to link (MusicBrainz).
    var infoURL: String?
    var imageURL: String?
    /// MusicBrainz place, looked up once for its town and coordinates.
    var placeID: String?
    var source: Source
    var isFestival: Bool

    enum CodingKeys: String, CodingKey {
        case id, artist, title, day, endDay, time, timeZone, venue, city, region, countryCode
        case latitude, longitude, ticketsURL, infoURL, imageURL, placeID, source, isFestival
    }

    init(
        id: String, artist: String, title: String, day: String,
        endDay: String? = nil, time: String? = nil, timeZone: String? = nil,
        venue: String? = nil, city: String? = nil, region: String? = nil,
        countryCode: String? = nil, latitude: Double? = nil, longitude: Double? = nil,
        ticketsURL: String? = nil, infoURL: String? = nil, imageURL: String? = nil,
        placeID: String? = nil, source: Source, isFestival: Bool = false
    ) {
        self.id = id
        self.artist = artist
        self.title = title
        self.day = day
        self.endDay = endDay
        self.time = time
        self.timeZone = timeZone
        self.venue = venue
        self.city = city
        self.region = region
        self.countryCode = countryCode
        self.latitude = latitude
        self.longitude = longitude
        self.ticketsURL = ticketsURL
        self.infoURL = infoURL
        self.imageURL = imageURL
        self.placeID = placeID
        self.source = source
        self.isFestival = isFestival
    }

    /// Lenient, so a companion server a version ahead or behind still decodes.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        artist = try c.decode(String.self, forKey: .artist)
        day = try c.decode(String.self, forKey: .day)
        let named = (try? c.decodeIfPresent(String.self, forKey: .title))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        title = named?.isEmpty == false ? named! : artist
        endDay = try? c.decodeIfPresent(String.self, forKey: .endDay)
        time = try? c.decodeIfPresent(String.self, forKey: .time)
        timeZone = try? c.decodeIfPresent(String.self, forKey: .timeZone)
        venue = try? c.decodeIfPresent(String.self, forKey: .venue)
        city = try? c.decodeIfPresent(String.self, forKey: .city)
        region = try? c.decodeIfPresent(String.self, forKey: .region)
        countryCode = try? c.decodeIfPresent(String.self, forKey: .countryCode)
        latitude = try? c.decodeIfPresent(Double.self, forKey: .latitude)
        longitude = try? c.decodeIfPresent(Double.self, forKey: .longitude)
        ticketsURL = try? c.decodeIfPresent(String.self, forKey: .ticketsURL)
        infoURL = try? c.decodeIfPresent(String.self, forKey: .infoURL)
        imageURL = try? c.decodeIfPresent(String.self, forKey: .imageURL)
        placeID = try? c.decodeIfPresent(String.self, forKey: .placeID)
        source = (try? c.decodeIfPresent(Source.self, forKey: .source)) ?? .ticketmaster
        isFestival = (try? c.decodeIfPresent(Bool.self, forKey: .isFestival)) ?? false
    }

    /// "The Fillmore · San Francisco, CA" (what's known of it).
    var placeLine: String {
        let town = [city, region].compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
        return [venue?.trimmingCharacters(in: .whitespaces), town]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    /// The event has a name of its own worth showing under the artist (a tour
    /// or festival), rather than just repeating them.
    var hasOwnTitle: Bool {
        !ConcertMatching.isSameArtist(title, artist)
            && !title.trimmingCharacters(in: .whitespaces).isEmpty
    }
}

// MARK: - Matching

enum ConcertMatching {
    private static let posix = Locale(identifier: "en_US_POSIX")

    /// Lowercased, accents and full-width letters folded, "&" and "+" read as
    /// "and", split into words of letters and digits.
    static func words(_ text: String) -> [String] {
        let folded = text
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: posix)
            .lowercased()
            .replacingOccurrences(of: "&", with: " and ")
            .replacingOccurrences(of: "+", with: " and ")
        return folded
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) })
            .map(String.init)
    }

    /// Who an artist is, for comparing names from different catalogues:
    /// "The Beatles", "Beatles" and "Beatles, The" → "beatles"; "AC/DC" →
    /// "acdc"; "Sigur Rós" → "sigurros".
    static func key(_ name: String) -> String {
        var parts = words(name)
        // "The The" stays itself.
        if parts.count > 1, parts.first == "the", parts.dropFirst().elementsEqual(["the"]) == false {
            parts.removeFirst()
        }
        // Library sort spellings: "Beatles, The".
        if parts.count > 1, parts.last == "the", parts.dropLast().elementsEqual(["the"]) == false {
            parts.removeLast()
        }
        return parts.joined()
    }

    /// The same artist, by whole name only. Matching part of a name would let
    /// tribute acts ("Taylor Swift Tribute") and festivals with the name in
    /// them ("Swiftfest") through.
    static func isSameArtist(_ a: String, _ b: String) -> Bool {
        let left = key(a)
        let right = key(b)
        if left.isEmpty || right.isEmpty {
            // "!!!" has no letters to compare: fall back to the spelling.
            let rawLeft = a.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let rawRight = b.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !rawLeft.isEmpty && rawLeft == rawRight
        }
        return left == right
    }

    /// Ticket add-ons sold as events of their own.
    private static let addOnPhrases: [[String]] = [
        "parking", "vip package", "vip packages", "vip upgrade", "ticket upgrade", "seat upgrade",
        "upgrade package", "shuttle", "hotel package", "hotel packages", "travel package",
        "travel packages", "lot pass", "camping pass", "camping passes", "car camping",
        "rv camping", "tent camping", "add on", "merch bundle", "gift card", "gift certificate",
        "souvenir", "early entry", "fast lane", "locker rental", "lockers",
    ].map(words)

    /// "<phrase> <artist>": somebody else's night built on the artist's songs.
    private static let aboutPhrases: [[String]] = [
        "tribute to", "music of", "songs of", "sounds of", "hits of", "best of", "legacy of",
        "spirit of", "story of", "magic of", "life of", "celebrating", "celebration of",
        "salute to", "in the style of", "inspired by", "homage to", "honoring", "remembering",
        "night of", "evening of", "candlelight", "vs", "versus",
    ].map(words)

    /// "<artist> <phrase>": a tribute act, a themed party, a karaoke night.
    private static let afterPhrases: [[String]] = [
        "tribute", "experience", "karaoke", "brunch", "reimagined", "re imagined", "by candlelight",
        "vs", "versus", "impersonator", "impersonators", "cover band", "covers band", "dance party",
        "party", "singalong", "sing along", "drag show", "musical",
    ].map(words)

    /// Words that mark a tribute wherever they are, unless the artist is
    /// named before them (then the artist is the one playing it).
    private static let tributeWords: [[String]] = [
        "tribute", "tributes", "tributo", "homage", "hommage", "homenaje", "karaoke", "candlelight",
        "impersonator", "impersonators", "in the style of", "cover band", "covers band",
    ].map(words)

    private static let numberWords: Set<String> = [
        "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "first", "second", "third", "fourth", "fifth", "1st", "2nd", "3rd", "4th", "5th",
    ]

    /// Events that carry the artist's name without being the artist: tribute
    /// acts, "The Music of …" nights, candlelight concerts, karaoke, and
    /// ticket add-ons (parking, VIP packages, shuttles).
    static func isTributeOrAddOn(eventName: String, artist: String) -> Bool {
        let title = words(eventName)
        guard !title.isEmpty else { return false }
        let name = words(artist)
        let nameSpans = name.isEmpty ? [] : occurrences(of: name, in: title)

        // The artist's own name can hold a marker word ("The Jimi Hendrix
        // Experience", a band called Karaoke Kalk): markers are read around
        // it, never inside it.
        func firstMarker(_ phrases: [[String]]) -> Int? {
            var first: Int?
            for phrase in phrases {
                for span in occurrences(of: phrase, in: title)
                where !nameSpans.contains(where: { $0.overlaps(span) }) {
                    first = min(first ?? span.lowerBound, span.lowerBound)
                    break
                }
            }
            return first
        }

        if firstMarker(addOnPhrases) != nil { return true }
        if !name.isEmpty {
            if aboutPhrases.contains(where: { !occurrences(of: $0 + name, in: title).isEmpty }) {
                return true
            }
            if afterPhrases.contains(where: { !occurrences(of: name + $0, in: title).isEmpty }) {
                return true
            }
            // "Taylor Swift Night" is a party; "Billy Strings Night 2" is the
            // second show of a run.
            for span in nameSpans where span.upperBound < title.count {
                let next = title[span.upperBound]
                guard next == "night" || next == "nite" else { continue }
                let after = span.upperBound + 1 < title.count ? title[span.upperBound + 1] : ""
                if Int(after) == nil, !numberWords.contains(after) { return true }
            }
        }
        if let marker = firstMarker(tributeWords) {
            guard let named = nameSpans.first?.lowerBound, named < marker else { return true }
        }
        return false
    }

    /// Where `needle` appears in `haystack`, as word ranges, first first.
    static func occurrences(of needle: [String], in haystack: [String]) -> [Range<Int>] {
        guard !needle.isEmpty, needle.count <= haystack.count else { return [] }
        var out: [Range<Int>] = []
        for start in 0...(haystack.count - needle.count)
        where haystack[start..<(start + needle.count)].elementsEqual(needle) {
            out.append(start..<(start + needle.count))
        }
        return out
    }
}

// MARK: - Lenient decoding

/// One element that doesn't decode is skipped instead of failing the page.
private struct Lenient<T: Decodable>: Decodable {
    let value: T?

    init(from decoder: Decoder) throws {
        value = try? T(from: decoder)
    }
}

/// A number that arrives as 37.78 or "37.78".
private struct LenientNumber: Decodable {
    let value: Double?

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let number = try? c.decode(Double.self) {
            value = number
        } else if let text = try? c.decode(String.self) {
            value = Double(text.trimmingCharacters(in: .whitespaces))
        } else {
            value = nil
        }
    }
}

/// Text where the schema allows other shapes (Ticketmaster's `localTime`).
private struct LenientText: Decodable {
    let value: String?

    init(from decoder: Decoder) throws {
        value = try? decoder.singleValueContainer().decode(String.self)
    }
}

// MARK: - URLs

enum ConcertURL {
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// Everything but unreserved characters is percent-encoded, so the "+" in
    /// "Florence + the Machine" and the "&" in "Simon & Garfunkel" arrive as
    /// typed. (URLComponents leaves "+" alone, and servers read it as a space.)
    static func escape(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? text
    }

    static func make(_ base: String, _ items: [(String, String)]) -> URL? {
        let query = items.map { "\(escape($0.0))=\(escape($0.1))" }.joined(separator: "&")
        return URL(string: query.isEmpty ? base : "\(base)?\(query)")
    }
}

// MARK: - Ticketmaster

/// Ticketmaster's Discovery API: one keyword search per artist, then only
/// events whose line-up names that artist exactly.
enum TicketmasterEvents {
    static let endpoint = "https://app.ticketmaster.com/discovery/v2/events.json"
    /// The default key allows 5 requests a second.
    static let minimumInterval: TimeInterval = 0.21
    static let pageSize = 30

    /// `latitude`/`longitude` narrow it to `radiusMiles` around a place
    /// (as a geohash: Ticketmaster's `latlong` filter is deprecated).
    static func url(
        apiKey: String, artist: String,
        latitude: Double? = nil, longitude: Double? = nil, radiusMiles: Int = 150,
        size: Int = pageSize
    ) -> URL? {
        var items: [(String, String)] = [
            ("apikey", apiKey),
            ("keyword", artist),
            ("classificationName", "music"),
            ("sort", "date,asc"),
            ("size", String(size)),
            // Every market, not only English-language listings.
            ("locale", "*"),
        ]
        if let latitude, let longitude {
            items.append(("geoPoint", ConcertGeo.geohash(latitude: latitude, longitude: longitude, precision: 7)))
            items.append(("radius", String(radiusMiles)))
            items.append(("unit", "miles"))
        }
        return ConcertURL.make(endpoint, items)
    }

    /// A wrong or switched-off key: asking again won't help.
    static func rejectsKey(status: Int) -> Bool {
        status == 401 || status == 403
    }

    fileprivate struct Response: Decodable {
        struct Embedded: Decodable {
            var events: [Lenient<Event>]?
        }
        var _embedded: Embedded?
    }

    fileprivate struct Event: Decodable {
        struct Dates: Decodable {
            struct Start: Decodable {
                var localDate: String?
                var localTime: LenientText?
                var dateTBD: Bool?
                var dateTBA: Bool?
                var timeTBA: Bool?
                var noSpecificTime: Bool?
            }
            struct Status: Decodable {
                var code: String?
            }
            var start: Start?
            var timezone: String?
            var status: Status?
        }
        struct Image: Decodable {
            var url: String?
            var ratio: String?
            var width: LenientNumber?
            var fallback: Bool?
        }
        struct Venue: Decodable {
            struct Named: Decodable {
                var name: String?
            }
            struct State: Decodable {
                var name: String?
                var stateCode: String?
            }
            struct Country: Decodable {
                var name: String?
                var countryCode: String?
            }
            struct Location: Decodable {
                var latitude: LenientNumber?
                var longitude: LenientNumber?
            }
            var name: String?
            var city: Named?
            var state: State?
            var country: Country?
            var location: Location?
            var timezone: String?
        }
        struct Attraction: Decodable {
            var id: String?
            var name: String?
        }
        struct Embedded: Decodable {
            var venues: [Lenient<Venue>]?
            var attractions: [Lenient<Attraction>]?
        }
        var id: String
        var name: String?
        var url: String?
        var images: [Lenient<Image>]?
        var dates: Dates?
        var _embedded: Embedded?
    }

    /// The upcoming shows in one keyword search that are really `artist`'s.
    static func parse(_ data: Data, artist: String) throws -> [Concert] {
        let response = try JSONDecoder().decode(Response.self, from: data)
        var seen = Set<String>()
        return (response._embedded?.events ?? [])
            .compactMap { $0.value }
            .compactMap { concert(from: $0, artist: artist) }
            .filter { seen.insert($0.id).inserted }
    }

    private static let droppedStatuses: Set<String> = ["canceled", "cancelled", "postponed"]

    private static func concert(from event: Event, artist: String) -> Concert? {
        let lineup = (event._embedded?.attractions ?? []).compactMap { $0.value?.name }
        guard lineup.contains(where: { ConcertMatching.isSameArtist($0, artist) }) else { return nil }
        let name = event.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !ConcertMatching.isTributeOrAddOn(eventName: name, artist: artist) else { return nil }
        if let code = event.dates?.status?.code?.lowercased(), droppedStatuses.contains(code) {
            return nil
        }
        guard let start = event.dates?.start,
              start.dateTBA != true, start.dateTBD != true,
              let day = start.localDate, ConcertDates.isDay(day)
        else { return nil }
        let venue = event._embedded?.venues?.lazy.compactMap { $0.value }.first
        var time: String?
        if start.timeTBA != true, start.noSpecificTime != true,
           let clock = start.localTime?.value, ConcertDates.clock(clock) != nil {
            time = clock
        }
        let lowered = name.lowercased()
        let festival = lowered.contains("festival") || ConcertMatching.words(name).contains("fest")
            || lineup.count >= 6
        return Concert(
            id: "tm:\(event.id)",
            artist: artist,
            title: name.isEmpty ? artist : name,
            day: day,
            time: time,
            timeZone: event.dates?.timezone ?? venue?.timezone,
            venue: venue?.name,
            city: venue?.city?.name,
            region: venue?.state?.stateCode ?? venue?.state?.name,
            countryCode: venue?.country?.countryCode,
            latitude: venue?.location?.latitude?.value,
            longitude: venue?.location?.longitude?.value,
            ticketsURL: event.url,
            imageURL: bestImage(event.images?.compactMap { $0.value } ?? []),
            source: .ticketmaster,
            isFestival: festival)
    }

    /// A wide picture that isn't Ticketmaster's generic stand-in.
    private static func bestImage(_ images: [Event.Image]) -> String? {
        let real = images.filter { $0.fallback != true && $0.url?.isEmpty == false }
        let wide = real.filter { $0.ratio == "16_9" }
            .sorted { abs(($0.width?.value ?? 0) - 1024) < abs(($1.width?.value ?? 0) - 1024) }
        return (wide.first ?? real.first)?.url
    }
}

// MARK: - MusicBrainz

/// MusicBrainz events: no key needed, but sparse (mostly festivals, some
/// tours), at most one request a second, and places without coordinates
/// until each is looked up.
enum MusicBrainzEvents {
    static let endpoint = "https://musicbrainz.org/ws/2/event"
    static let userAgent = "Boop/1.0 ( https://musicbrainz.org )"
    static let minimumInterval: TimeInterval = 1.1

    /// A venue, once looked up.
    struct Place: Codable, Hashable, Sendable {
        var name: String?
        var city: String?
        var latitude: Double?
        var longitude: Double?
    }

    static func searchURL(artist: String, from day: String, limit: Int = 25) -> URL? {
        // Inside a quoted Lucene phrase only quotes and backslashes need escaping.
        let phrase = artist
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let query = "artist:\"\(phrase)\" AND begin:[\(day) TO *]"
        return ConcertURL.make(endpoint, [("query", query), ("fmt", "json"), ("limit", String(limit))])
    }

    static func placeURL(id: String) -> URL? {
        guard isMBID(id) else { return nil }
        return ConcertURL.make("https://musicbrainz.org/ws/2/place/\(id.lowercased())", [("fmt", "json")])
    }

    static func eventPage(id: String) -> String {
        "https://musicbrainz.org/event/\(id)"
    }

    static func isMBID(_ id: String) -> Bool {
        id.count == 36 && id.allSatisfy { $0.isHexDigit || $0 == "-" }
    }

    fileprivate struct Response: Decodable {
        var events: [Lenient<Event>]?
    }

    fileprivate struct Event: Decodable {
        struct LifeSpan: Decodable {
            var begin: String?
            var end: String?
        }
        struct Relation: Decodable {
            struct Named: Decodable {
                var id: String?
                var name: String?
            }
            var type: String?
            var artist: Named?
            var place: Named?
            var area: Named?
        }
        var id: String
        var name: String?
        var type: String?
        var cancelled: Bool?
        var time: String?
        var lifeSpan: LifeSpan?
        var relations: [Lenient<Relation>]?

        enum CodingKeys: String, CodingKey {
            case id, name, type, cancelled, time, relations
            case lifeSpan = "life-span"
        }
    }

    fileprivate struct PlaceResponse: Decodable {
        struct Coordinates: Decodable {
            var latitude: LenientNumber?
            var longitude: LenientNumber?
        }
        struct Area: Decodable {
            var name: String?
        }
        var name: String?
        var coordinates: Coordinates?
        var area: Area?
    }

    /// Someone on the bill, not the host or the organiser.
    static func isPerformer(_ relationType: String?) -> Bool {
        let type = (relationType ?? "").lowercased()
        return type.contains("perform") || type.contains("support") || type.contains("headlin")
            || type == "orchestra" || type == "conductor" || type == "soloist"
    }

    /// Events that list `artist` as a performer, with a full date and not called off.
    static func parse(_ data: Data, artist: String) throws -> [Concert] {
        let response = try JSONDecoder().decode(Response.self, from: data)
        var seen = Set<String>()
        return (response.events ?? [])
            .compactMap { $0.value }
            .compactMap { concert(from: $0, artist: artist) }
            .filter { seen.insert($0.id).inserted }
    }

    private static func concert(from event: Event, artist: String) -> Concert? {
        guard event.cancelled != true,
              let day = event.lifeSpan?.begin, ConcertDates.isDay(day)
        else { return nil }
        let relations = (event.relations ?? []).compactMap { $0.value }
        let plays = relations.contains { relation in
            guard let name = relation.artist?.name, isPerformer(relation.type) else { return false }
            return ConcertMatching.isSameArtist(name, artist)
        }
        guard plays else { return nil }
        let name = event.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !ConcertMatching.isTributeOrAddOn(eventName: name, artist: artist) else { return nil }
        let place = relations.lazy.compactMap { $0.place }.first
        let area = relations.lazy.compactMap { $0.area?.name }.first
        let end = event.lifeSpan?.end.flatMap { ConcertDates.isDay($0) && $0 > day ? $0 : nil }
        let time = event.time.flatMap { ConcertDates.clock($0) != nil ? $0 : nil }
        return Concert(
            id: "mb:\(event.id)",
            artist: artist,
            title: name.isEmpty ? artist : name,
            day: day,
            endDay: end,
            time: time,
            venue: place?.name,
            city: area,
            infoURL: eventPage(id: event.id),
            placeID: place?.id,
            source: .musicBrainz,
            isFestival: event.type?.lowercased() == "festival")
    }

    static func parsePlace(_ data: Data) throws -> Place {
        let response = try JSONDecoder().decode(PlaceResponse.self, from: data)
        return Place(
            name: response.name,
            city: response.area?.name,
            latitude: response.coordinates?.latitude?.value,
            longitude: response.coordinates?.longitude?.value)
    }

    /// Fills in town and coordinates from looked-up places.
    static func apply(_ places: [String: Place], to concerts: [Concert]) -> [Concert] {
        concerts.map { concert in
            guard let id = concert.placeID, let place = places[id] else { return concert }
            var concert = concert
            if concert.city?.isEmpty != false { concert.city = place.city }
            if concert.venue?.isEmpty != false { concert.venue = place.name }
            concert.latitude = concert.latitude ?? place.latitude
            concert.longitude = concert.longitude ?? place.longitude
            return concert
        }
    }
}

// MARK: - Companion server

/// `GET /concerts` on the companion: Ticketmaster through the server's key.
enum CompanionConcerts {
    struct Page: Decodable, Sendable {
        /// False when the server has no Ticketmaster key.
        var enabled: Bool
        var concerts: [Concert]
        /// Artists the server could check (none of their shows is an answer too).
        var checked: [String]
        /// Artists it couldn't reach Ticketmaster for this time.
        var failed: [String]
        var note: String?

        enum CodingKeys: String, CodingKey {
            case enabled, concerts, checked, failed, note
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
            concerts = ((try? c.decodeIfPresent([Lenient<Concert>].self, forKey: .concerts)) ?? [])
                .compactMap { $0.value }
            checked = (try? c.decodeIfPresent([String].self, forKey: .checked)) ?? []
            failed = (try? c.decodeIfPresent([String].self, forKey: .failed)) ?? []
            note = try? c.decodeIfPresent(String.self, forKey: .note)
        }
    }

    static func parse(_ data: Data) throws -> Page {
        try JSONDecoder().decode(Page.self, from: data)
    }
}

// MARK: - Dates

enum ConcertDates {
    private static let utc = TimeZone(identifier: "UTC") ?? .current

    private static func calendar(_ zone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }

    static func parts(_ day: String) -> (year: Int, month: Int, day: Int)? {
        let pieces = day.split(separator: "-", omittingEmptySubsequences: false)
        guard pieces.count == 3, pieces[0].count == 4, pieces[1].count == 2, pieces[2].count == 2,
              let year = Int(pieces[0]), let month = Int(pieces[1]), let date = Int(pieces[2]),
              (1...12).contains(month), (1...31).contains(date)
        else { return nil }
        return (year, month, date)
    }

    static func isDay(_ text: String) -> Bool {
        parts(text) != nil
    }

    /// Noon UTC on that calendar day, so formatting it in UTC never slides
    /// it onto the day before.
    static func date(_ day: String) -> Date? {
        guard let p = parts(day) else { return nil }
        return calendar(utc).date(from: DateComponents(year: p.year, month: p.month, day: p.day, hour: 12))
    }

    static func today(_ now: Date = Date(), in zone: TimeZone = .current) -> String {
        let p = calendar(zone).dateComponents([.year, .month, .day], from: now)
        return String(format: "%04d-%02d-%02d", p.year ?? 1970, p.month ?? 1, p.day ?? 1)
    }

    /// "19:30:00" / "19:30" → 19, 30.
    static func clock(_ text: String) -> (hour: Int, minute: Int)? {
        let pieces = text.split(separator: ":")
        guard pieces.count >= 2, let hour = Int(pieces[0]), let minute = Int(pieces[1]),
              (0..<24).contains(hour), (0..<60).contains(minute)
        else { return nil }
        return (hour, minute)
    }

    struct Block: Equatable {
        /// "14"
        var day: String
        /// "MAR"
        var month: String
        /// "SAT"
        var weekday: String
    }

    /// The card's date block.
    static func block(_ day: String, locale: Locale = .current) -> Block? {
        guard let date = date(day) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar(utc)
        formatter.timeZone = utc
        func format(_ template: String) -> String {
            formatter.setLocalizedDateFormatFromTemplate(template)
            return formatter.string(from: date)
        }
        let short: (String) -> String = { text in
            text.replacingOccurrences(of: ".", with: "").uppercased(with: locale)
        }
        return Block(day: format("d"), month: short(format("MMM")), weekday: short(format("EEE")))
    }

    /// "7:30 PM" from "19:30:00", on the venue's clock (a show at 8 in
    /// Chicago is "8:00 PM" wherever the listener is).
    static func timeLabel(_ time: String?, locale: Locale = .current) -> String? {
        guard let time, let clock = clock(time),
              let date = calendar(utc).date(from: DateComponents(
                year: 2000, month: 1, day: 1, hour: clock.hour, minute: clock.minute))
        else { return nil }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = utc
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    /// "Jun 18 – 20" for a festival weekend; nil for one day.
    static func spanLabel(day: String, endDay: String?, locale: Locale = .current) -> String? {
        guard let endDay, endDay > day, let start = date(day), let end = date(endDay) else { return nil }
        let formatter = DateIntervalFormatter()
        formatter.locale = locale
        formatter.calendar = calendar(utc)
        formatter.timeZone = utc
        formatter.dateTemplate = "MMMd"
        return formatter.string(from: start, to: end)
    }

    struct CalendarSpan: Equatable {
        var start: Date
        var end: Date
        var isAllDay: Bool
        /// The venue's zone for a timed show; nil for an all-day entry.
        var timeZone: TimeZone?
    }

    /// When a calendar entry for the show starts and ends. Timed shows run
    /// `length` from their start in the venue's zone; shows without a time
    /// (and festivals) are all-day entries across their days.
    static func calendarSpan(
        _ concert: Concert, length: TimeInterval = 3 * 60 * 60, deviceZone: TimeZone = .current
    ) -> CalendarSpan? {
        guard let p = parts(concert.day) else { return nil }
        if let time = concert.time, let clock = clock(time) {
            let zone = concert.timeZone.flatMap(TimeZone.init(identifier:)) ?? deviceZone
            guard let start = calendar(zone).date(from: DateComponents(
                year: p.year, month: p.month, day: p.day, hour: clock.hour, minute: clock.minute))
            else { return nil }
            return CalendarSpan(start: start, end: start.addingTimeInterval(length), isAllDay: false, timeZone: zone)
        }
        let local = calendar(deviceZone)
        guard let start = local.date(from: DateComponents(year: p.year, month: p.month, day: p.day))
        else { return nil }
        var end = start
        if let last = concert.endDay.flatMap(parts),
           let lastDay = local.date(from: DateComponents(year: last.year, month: last.month, day: last.day)),
           lastDay > start {
            end = lastDay
        }
        return CalendarSpan(start: start, end: end, isAllDay: true, timeZone: nil)
    }
}

// MARK: - Distance

enum ConcertGeo {
    static let earthRadiusMiles = 3958.8

    /// Great-circle distance.
    static func miles(_ lat1: Double, _ lon1: Double, _ lat2: Double, _ lon2: Double) -> Double {
        let rad = Double.pi / 180
        let dLat = (lat2 - lat1) * rad
        let dLon = (lon2 - lon1) * rad
        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1 * rad) * cos(lat2 * rad) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * earthRadiusMiles * asin(min(1, sqrt(a)))
    }

    /// Nil when the show's venue has no coordinates.
    static func isWithin(_ concert: Concert, latitude: Double, longitude: Double, miles limit: Double) -> Bool? {
        guard let lat = concert.latitude, let lon = concert.longitude else { return nil }
        return miles(latitude, longitude, lat, lon) <= limit
    }

    private static let base32 = Array("0123456789bcdefghjkmnpqrstuvwxyz")

    /// Geohash for Ticketmaster's `geoPoint`. Seven characters is a box about
    /// 150 m wide: far finer than a 150-mile radius needs, and still vague.
    static func geohash(latitude: Double, longitude: Double, precision: Int = 7) -> String {
        var lat = (-90.0, 90.0)
        var lon = (-180.0, 180.0)
        var hash = ""
        var bit = 0
        var value = 0
        var evenBit = true
        while hash.count < max(1, precision) {
            if evenBit {
                let mid = (lon.0 + lon.1) / 2
                if longitude >= mid {
                    value |= 1 << (4 - bit)
                    lon.0 = mid
                } else {
                    lon.1 = mid
                }
            } else {
                let mid = (lat.0 + lat.1) / 2
                if latitude >= mid {
                    value |= 1 << (4 - bit)
                    lat.0 = mid
                } else {
                    lat.1 = mid
                }
            }
            evenBit.toggle()
            if bit < 4 {
                bit += 1
            } else {
                hash.append(base32[value])
                bit = 0
                value = 0
            }
        }
        return hash
    }
}

// MARK: - Cards and months

enum ConcertListing {
    /// One card: a show, with every listener's artist on its bill.
    struct Show: Identifiable, Hashable, Sendable {
        /// The best-ranked artist's copy of the event.
        var concert: Concert
        /// The listener's artists on the bill, best-ranked first.
        var artists: [String]

        var id: String { concert.id }

        /// "Muse", "Muse + Phoebe Bridgers", "Muse + 2 more".
        var artistLine: String {
            switch artists.count {
            case 0, 1: return concert.artist
            case 2: return "\(artists[0]) + \(artists[1])"
            default: return "\(artists[0]) + \(artists.count - 1) more"
            }
        }
    }

    struct Month: Identifiable, Hashable, Sendable {
        /// "2027-03"
        var id: String
        /// "March", or "March 2027" outside the current year.
        var title: String
        var shows: [Show]
    }

    /// Upcoming shows as cards, soonest first. The same event found through
    /// two of the listener's artists is one card; the same night listed twice
    /// under different ids (a second "official" listing) is one card too.
    static func shows(_ concerts: [Concert], artistOrder: [String], today: String) -> [Show] {
        var rank: [String: Int] = [:]
        for (index, name) in artistOrder.enumerated() {
            let key = ConcertCacheKey.artistKey(name)
            if rank[key] == nil { rank[key] = index }
        }
        func rankOf(_ name: String) -> Int {
            rank[ConcertCacheKey.artistKey(name)] ?? Int.max
        }

        var groups: [String: [Concert]] = [:]
        var order: [String] = []
        for concert in concerts where ConcertDates.isDay(concert.day) && (concert.endDay ?? concert.day) >= today {
            if groups[concert.id] == nil { order.append(concert.id) }
            groups[concert.id, default: []].append(concert)
        }
        let folded: [Show] = order.compactMap { id in
            guard let group = groups[id]?.sorted(by: { rankOf($0.artist) < rankOf($1.artist) }),
                  let lead = group.first
            else { return nil }
            var names: [String] = []
            for concert in group where !names.contains(where: { ConcertMatching.isSameArtist($0, concert.artist) }) {
                names.append(concert.artist)
            }
            return Show(concert: lead, artists: names)
        }
        let sorted = folded.sorted { a, b in
            if a.concert.day != b.concert.day { return a.concert.day < b.concert.day }
            let timeA = a.concert.time ?? "99", timeB = b.concert.time ?? "99"
            if timeA != timeB { return timeA < timeB }
            let rankA = rankOf(a.concert.artist), rankB = rankOf(b.concert.artist)
            if rankA != rankB { return rankA < rankB }
            return a.id < b.id
        }
        var seen = Set<String>()
        return sorted.filter { show in
            let c = show.concert
            let place = ConcertMatching.key(c.venue ?? "") + "|" + ConcertMatching.key(c.city ?? "")
            let spot = place == "|" ? ConcertMatching.key(c.title) : place
            return seen.insert("\(ConcertCacheKey.artistKey(c.artist))|\(c.day)|\(spot)").inserted
        }
    }

    /// Shows within `miles`. Shows without coordinates count as near when
    /// `keepUnplaced` (Ticketmaster already searched around the listener) and
    /// as elsewhere otherwise (MusicBrainz searches the whole world).
    static func near(
        _ shows: [Show], latitude: Double, longitude: Double, miles: Double, keepUnplaced: Bool
    ) -> (near: [Show], elsewhere: Int) {
        var near: [Show] = []
        var elsewhere = 0
        for show in shows {
            let inside = ConcertGeo.isWithin(show.concert, latitude: latitude, longitude: longitude, miles: miles)
            if inside ?? keepUnplaced {
                near.append(show)
            } else {
                elsewhere += 1
            }
        }
        return (near, elsewhere)
    }

    /// Consecutive months of already-sorted shows.
    static func months(_ shows: [Show], currentYear: Int, locale: Locale = .current) -> [Month] {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.setLocalizedDateFormatFromTemplate("LLLL")
        var out: [Month] = []
        for show in shows {
            let id = String(show.concert.day.prefix(7))
            if out.last?.id == id {
                out[out.count - 1].shows.append(show)
                continue
            }
            var title = id
            if let date = ConcertDates.date(show.concert.day), let year = ConcertDates.parts(show.concert.day)?.year {
                let name = formatter.string(from: date)
                let capitalized = name.prefix(1).uppercased(with: locale) + name.dropFirst()
                title = year == currentYear ? capitalized : "\(capitalized) \(year)"
            }
            out.append(Month(id: id, title: title, shows: [show]))
        }
        return out
    }
}

// MARK: - Cache

/// One file per source, and per rounded place for the sources that search
/// near the listener. Inside, each artist has their own entry, so a new
/// artist in the top 25 costs one lookup instead of all of them.
enum ConcertCacheKey {
    static let maxAge: TimeInterval = 12 * 60 * 60

    static func artistKey(_ name: String) -> String {
        let key = ConcertMatching.key(name)
        return key.isEmpty ? name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() : key
    }

    /// "concerts-tm-37.8_-122.3.json", "concerts-mb-anywhere.json". Places are
    /// rounded to a tenth of a degree (about seven miles), so moving across
    /// town keeps the same file.
    static func fileName(source: String, latitude: Double?, longitude: Double?) -> String {
        guard let latitude, let longitude else { return "concerts-\(source)-anywhere.json" }
        return "concerts-\(source)-\(tenth(latitude))_\(tenth(longitude)).json"
    }

    private static func tenth(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        // No "-0.0".
        return String(format: "%.1f", rounded == 0 ? 0 : rounded)
    }
}

struct ConcertCacheFile: Codable, Sendable {
    struct Entry: Codable, Sendable {
        var fetchedAt: Date
        var concerts: [Concert]
    }

    var entries: [String: Entry] = [:]

    func concerts(for artists: [String]) -> [Concert] {
        var seen = Set<String>()
        return artists.flatMap { name -> [Concert] in
            let key = ConcertCacheKey.artistKey(name)
            guard seen.insert(key).inserted else { return [] }
            return entries[key]?.concerts ?? []
        }
    }

    /// Artists with no entry, or one older than `maxAge`, in the order given.
    func stale(_ artists: [String], now: Date, maxAge: TimeInterval = ConcertCacheKey.maxAge) -> [String] {
        var seen = Set<String>()
        return artists.filter { name in
            let key = ConcertCacheKey.artistKey(name)
            guard seen.insert(key).inserted else { return false }
            guard let entry = entries[key] else { return true }
            return now.timeIntervalSince(entry.fetchedAt) > maxAge
        }
    }

    func hasAny(_ artists: [String]) -> Bool {
        artists.contains { entries[ConcertCacheKey.artistKey($0)] != nil }
    }

    /// When the oldest of these artists was last checked.
    func checkedAt(_ artists: [String]) -> Date? {
        artists.compactMap { entries[ConcertCacheKey.artistKey($0)]?.fetchedAt }.min()
    }

    mutating func store(_ concerts: [Concert], for artist: String, at date: Date) {
        let mine = concerts.filter { ConcertMatching.isSameArtist($0.artist, artist) }
        entries[ConcertCacheKey.artistKey(artist)] = Entry(fetchedAt: date, concerts: mine)
    }
}
#endif
