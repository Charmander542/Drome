// iOS only: the tvOS target compiles new files by default and has no Radio
// page. macOS too, so ios/scripts/run-radio-directory-tests.sh can compile
// this file with swiftc.
#if os(iOS) || os(macOS)
import Foundation

/// A station as the Radio page shows it: one from the Navidrome server, one
/// saved on this phone, or a Radio Browser result. Stations saved on the
/// phone are stored in this shape (`RadioLibrary`), so new fields must
/// decode as optional.
struct RadioStationInfo: Codable, Hashable, Identifiable, Sendable {
    enum Source: String, Codable, Sendable {
        /// Navidrome's station list, shared with everyone on the server.
        case server
        /// Saved on this phone only.
        case phone
        /// A directory result that isn't saved anywhere yet.
        case directory
    }

    var id: String
    var source: Source
    var name: String
    var streamUrl: String
    var homePageUrl: String?
    var favicon: String?
    /// Lowercased Radio Browser tags: "indie", "public radio".
    var tags: [String]
    /// ISO 3166-1 alpha-2: "US".
    var countryCode: String?
    /// State or province as Radio Browser spells it: "Washington".
    var state: String?
    /// Lowercased language names as Radio Browser spells them: "english".
    var languages: [String]
    /// Radio Browser's stationuuid, when known.
    var directoryID: String?
    /// Radio Browser's play count, for "most played first".
    var clickCount: Int?
    /// Hand-written subtitle for curated picks: "Seattle · Indie".
    var blurb: String?
    var addedAt: Date?

    init(
        id: String, source: Source, name: String, streamUrl: String,
        homePageUrl: String? = nil, favicon: String? = nil, tags: [String] = [],
        countryCode: String? = nil, state: String? = nil, languages: [String] = [],
        directoryID: String? = nil, clickCount: Int? = nil, blurb: String? = nil,
        addedAt: Date? = nil
    ) {
        self.id = id
        self.source = source
        self.name = name
        self.streamUrl = streamUrl
        self.homePageUrl = homePageUrl
        self.favicon = favicon
        self.tags = tags
        self.countryCode = countryCode
        self.state = state
        self.languages = languages
        self.directoryID = directoryID
        self.clickCount = clickCount
        self.blurb = blurb
        self.addedAt = addedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, source, name, streamUrl, homePageUrl, favicon, tags, countryCode, state
        case languages, directoryID, clickCount, blurb, addedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        source = (try? c.decode(Source.self, forKey: .source)) ?? .phone
        name = try c.decode(String.self, forKey: .name)
        streamUrl = try c.decode(String.self, forKey: .streamUrl)
        homePageUrl = try? c.decodeIfPresent(String.self, forKey: .homePageUrl)
        favicon = try? c.decodeIfPresent(String.self, forKey: .favicon)
        tags = (try? c.decodeIfPresent([String].self, forKey: .tags)) ?? []
        countryCode = try? c.decodeIfPresent(String.self, forKey: .countryCode)
        state = try? c.decodeIfPresent(String.self, forKey: .state)
        languages = (try? c.decodeIfPresent([String].self, forKey: .languages)) ?? []
        directoryID = try? c.decodeIfPresent(String.self, forKey: .directoryID)
        clickCount = try? c.decodeIfPresent(Int.self, forKey: .clickCount)
        blurb = try? c.decodeIfPresent(String.self, forKey: .blurb)
        addedAt = try? c.decodeIfPresent(Date.self, forKey: .addedAt)
    }

    /// Takes logo, tags and links from another copy of the same stream
    /// where this one has none.
    mutating func fillGaps(from other: RadioStationInfo) {
        func blank(_ s: String?) -> Bool { (s ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
        if blank(homePageUrl) { homePageUrl = other.homePageUrl }
        if blank(favicon) { favicon = other.favicon }
        if tags.isEmpty { tags = other.tags }
        if blank(countryCode) { countryCode = other.countryCode }
        if blank(state) { state = other.state }
        if languages.isEmpty { languages = other.languages }
        if blank(directoryID) { directoryID = other.directoryID }
        if clickCount == nil { clickCount = other.clickCount }
        if blank(blurb) { blurb = other.blurb }
    }
}

/// Rules for the Radio page that don't need the network or UIKit: matching
/// the same stream, merging the server's stations with the phone's, shelf
/// order, subtitles, and the curated Easy add list.
enum RadioCatalog {
    /// Ids of stations played straight from the directory. Same as
    /// `RadioDirectory.previewIDPrefix`.
    static let directoryPrefix = "rb:"
    /// Ids of stations saved on this phone.
    static let phonePrefix = "phone:"

    // MARK: - Matching

    /// One key per stream, however it's spelled: http or https, letter case,
    /// default ports, trailing slashes and listener-tracking parameters
    /// don't make it a different station.
    static func streamKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let rawHost = components.host, !rawHost.isEmpty
        else { return trimmed.lowercased() }
        var key = rawHost.lowercased()
        if key.hasPrefix("www.") { key.removeFirst(4) }
        if let port = components.port, port != 80, port != 443 { key += ":\(port)" }
        var path = components.path.lowercased()
        // Shoutcast's "/;" and a trailing "/" are the same stream.
        while let last = path.last, last == "/" || last == ";" { path.removeLast() }
        key += path
        let kept = (components.queryItems ?? [])
            .filter { !isTrackingParameter($0.name) }
            .map { "\($0.name.lowercased())=\($0.value ?? "")" }
            .sorted()
        if !kept.isEmpty { key += "?" + kept.joined(separator: "&") }
        return key
    }

    private static let trackingParameters: Set<String> = [
        "listenerid", "awparams", "playerid", "ref", "source", "uuid", "nyprbrowserid",
        "dist", "partnertok", "lsid", "cb", "ck", "ts", "nocache", "_",
    ]

    static func isTrackingParameter(_ name: String) -> Bool {
        let lower = name.lowercased()
        return trackingParameters.contains(lower) || lower.hasPrefix("aw_") || lower.hasPrefix("utm_")
    }

    /// "KEXP 90.3" and "kexp 90.3!" are the same name.
    static func nameKey(_ name: String) -> String {
        let folded = name.lowercased().folding(options: .diacriticInsensitive, locale: nil)
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// The station's own website ("kexp.org"), for spotting one station
    /// listed five times. Nil for the front page of shared hosts (TuneIn,
    /// iHeart, Facebook), where one site covers many stations.
    static func siteKey(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let components = URLComponents(string: raw),
              var host = components.host?.lowercased(), !host.isEmpty
        else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        var path = components.path.lowercased()
        while path.hasSuffix("/") { path.removeLast() }
        if path.isEmpty, sharedSites.contains(host) { return nil }
        return host + path
    }

    private static let sharedSites: Set<String> = [
        "iheart.com", "tunein.com", "radio.net", "radio.de", "facebook.com", "instagram.com",
        "twitter.com", "x.com", "youtube.com", "streema.com", "mytuner-radio.com", "zeno.fm",
        "live365.com", "audacy.com", "radio.garden", "onlineradiobox.com", "radio-browser.info",
        "streamtheworld.com", "shoutcast.com", "radioking.com", "google.com",
    ]

    /// An http(s) address, trimmed; nil for anything else.
    static func webAddress(_ raw: String?) -> String? {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false
        else { return nil }
        return text
    }

    // MARK: - Your stations

    /// The server's stations plus the ones saved on this phone, one per
    /// stream, A to Z. When both have a stream the server copy is shown
    /// (it's the one everyone sees), with the phone copy's logo, tags and
    /// directory link filled in.
    static func yourStations(server: [RadioStationInfo], saved: [RadioStationInfo]) -> [RadioStationInfo] {
        var merged: [RadioStationInfo] = []
        var slot: [String: Int] = [:]
        for station in server + saved {
            let key = streamKey(station.streamUrl)
            if let index = slot[key] {
                merged[index].fillGaps(from: station)
                continue
            }
            slot[key] = merged.count
            merged.append(station)
        }
        return merged.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Quick "is this one of yours?" lookups while drawing long lists.
    struct Index {
        private var byDirectoryID: [String: RadioStationInfo] = [:]
        private var byStream: [String: RadioStationInfo] = [:]

        init(_ stations: [RadioStationInfo]) {
            for station in stations {
                if let id = station.directoryID, !id.isEmpty, byDirectoryID[id] == nil {
                    byDirectoryID[id] = station
                }
                let key = RadioCatalog.streamKey(station.streamUrl)
                if byStream[key] == nil { byStream[key] = station }
            }
        }

        /// Your copy of this station: the same directory station, or the
        /// same stream.
        func entry(for station: RadioStationInfo) -> RadioStationInfo? {
            if let id = station.directoryID, let hit = byDirectoryID[id] { return hit }
            return byStream[RadioCatalog.streamKey(station.streamUrl)]
        }

        func contains(_ station: RadioStationInfo) -> Bool { entry(for: station) != nil }
    }

    /// Recently played, newest first: your copy when you have one (so the
    /// logo and Remove work), one per stream.
    static func recents(_ played: [RadioStationInfo], yours: Index, limit: Int = 8) -> [RadioStationInfo] {
        var seen = Set<String>()
        var out: [RadioStationInfo] = []
        for station in played {
            let shown = yours.entry(for: station) ?? station
            guard seen.insert(streamKey(shown.streamUrl)).inserted else { continue }
            out.append(shown)
            if out.count == limit { break }
        }
        return out
    }

    // MARK: - Shelf order

    /// Drops repeats: the same stream, or the same name in the same
    /// country; with `brands`, also the same website (one KEXP, not five).
    static func dedupe(_ stations: [RadioStationInfo], brands: Bool = false) -> [RadioStationInfo] {
        var streams = Set<String>()
        var names = Set<String>()
        var sites = Set<String>()
        var out: [RadioStationInfo] = []
        for station in stations {
            let stream = streamKey(station.streamUrl)
            let nameBase = nameKey(station.name)
            let name = nameBase.isEmpty ? nil : nameBase + "|" + (station.countryCode ?? "").uppercased()
            let site = brands ? siteKey(station.homePageUrl) : nil
            if streams.contains(stream) { continue }
            if let name, names.contains(name) { continue }
            if let site, sites.contains(site) { continue }
            streams.insert(stream)
            if let name { names.insert(name) }
            if let site { sites.insert(site) }
            out.append(station)
        }
        return out
    }

    /// `stations` minus anything already shown above them (a genre's
    /// "Everywhere" list under its local one).
    static func withoutRepeats(of shown: [RadioStationInfo], in stations: [RadioStationInfo]) -> [RadioStationInfo] {
        let shownKeys = Set(shown.map { streamKey($0.streamUrl) })
        let shownIDs = Set(shown.compactMap(\.directoryID))
        return stations.filter { station in
            !shownKeys.contains(streamKey(station.streamUrl))
                && !(station.directoryID.map(shownIDs.contains) ?? false)
        }
    }

    /// Most played first; ties keep their order.
    static func byPopularity(_ stations: [RadioStationInfo]) -> [RadioStationInfo] {
        stations.enumerated()
            .sorted { a, b in
                let ca = a.element.clickCount ?? 0, cb = b.element.clickCount ?? 0
                return ca != cb ? ca > cb : a.offset < b.offset
            }
            .map(\.element)
    }

    /// Stations in the listener's language (or that don't say) first,
    /// keeping each group's order.
    static func preferring(language: String?, _ stations: [RadioStationInfo]) -> [RadioStationInfo] {
        guard let language = language?.lowercased(), !language.isEmpty else { return stations }
        func speaks(_ station: RadioStationInfo) -> Bool {
            station.languages.isEmpty || station.languages.contains { $0.lowercased().contains(language) }
        }
        return stations.filter(speaks) + stations.filter { !speaks($0) }
    }

    /// Near you: closest search first (each step is already most-played
    /// first), wider searches after, one per station.
    static func nearbyShelf(_ steps: [[RadioStationInfo]], total: Int = 24) -> [RadioStationInfo] {
        Array(dedupe(steps.flatMap { $0 }, brands: true).prefix(total))
    }

    /// News & talk: the listener's country first, then the world, each in
    /// their language first and most played first, one per station.
    static func newsShelf(
        local: [RadioStationInfo], world: [RadioStationInfo], language: String?,
        localLimit: Int = 10, total: Int = 18
    ) -> [RadioStationInfo] {
        let localNews = preferring(language: language, byPopularity(local.filter(isNewsOrTalk)))
        let worldNews = preferring(language: language, byPopularity(world.filter(isNewsOrTalk)))
        let localPart = Array(dedupe(localNews, brands: true).prefix(localLimit))
        return Array(dedupe(localPart + worldNews, brands: true).prefix(total))
    }

    /// A genre list: most played first, skipping stations that tag every
    /// genre under the sun (unless that leaves too few to browse).
    static func genreShelf(_ stations: [RadioStationInfo], total: Int = 40) -> [RadioStationInfo] {
        let ranked = dedupe(byPopularity(stations))
        let focused = ranked.filter { isFocused($0) }
        return Array((focused.count >= 5 ? focused : ranked).prefix(total))
    }

    /// Radio Browser tags are a free-for-all; a station listing a dozen
    /// genres isn't really any one of them.
    static func isFocused(_ station: RadioStationInfo, maxTags: Int = 12) -> Bool {
        station.tags.count <= maxTags
    }

    /// Splits text into lowercased words without accents.
    static func words(_ text: String) -> [String] {
        text.lowercased()
            .folding(options: .diacriticInsensitive, locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    private static let newsWords: Set<String> = [
        "news", "talk", "newscast", "newsradio", "politics", "journalism", "information",
        "info", "infos", "noticias", "nachrichten", "actualites",
    ]
    private static let publicWords: Set<String> = ["npr", "bbc", "cbc", "pbs", "public"]
    private static let musicWords: Set<String> = [
        "music", "rock", "pop", "jazz", "classical", "indie", "alternative", "electronic",
        "hits", "eclectic", "variety", "dance", "country", "blues", "soul", "folk", "hip",
        "hop", "rap", "metal", "ambient", "chillout", "oldies", "reggae", "latin", "freeform",
    ]

    /// News, talk and public-affairs stations. Public broadcasters run
    /// music stations too (KEXP is tagged "public radio"), so those tags
    /// count only when nothing says music.
    static func isNewsOrTalk(_ station: RadioStationInfo) -> Bool {
        let tagWords = Set(station.tags.flatMap(words))
        if !tagWords.isDisjoint(with: newsWords) { return true }
        let nameWords = Set(words(station.name))
        if !nameWords.isDisjoint(with: ["news", "talk", "npr"]) { return true }
        if station.name.lowercased().contains("world service") { return true }
        return !tagWords.isDisjoint(with: publicWords) && tagWords.isDisjoint(with: musicWords)
    }

    // MARK: - Labels

    /// Genres a subtitle can name, most telling first, with the tags that
    /// mean each one.
    private static let genreTags: [(label: String, tags: Set<String>)] = [
        ("News", ["news", "news talk", "local news", "world news", "business news", "newscast",
                  "noticias", "nachrichten", "information", "info"]),
        ("Talk", ["talk", "talk radio", "talk & speech", "spoken word", "speech"]),
        ("Sports", ["sports", "sport", "sports talk", "sports news"]),
        ("Public radio", ["public radio", "npr", "public broadcasting", "public service"]),
        ("Comedy", ["comedy"]),
        ("Holiday", ["christmas", "christmas music", "holiday", "holiday music", "xmas"]),
        ("Classical", ["classical", "classical music", "opera", "baroque", "orchestral", "symphony"]),
        ("Jazz", ["jazz", "smooth jazz", "vocal jazz", "jazz fusion", "acid jazz", "bebop", "swing"]),
        ("Ambient", ["ambient", "drone", "atmospheric", "dark ambient"]),
        ("Lo-fi", ["lofi", "lo-fi", "lo fi", "lofi hip hop", "chillhop"]),
        ("Chill", ["chillout", "chill", "chill out", "downtempo", "lounge", "easy listening", "relaxing"]),
        ("Electronic", ["electronic", "electronica", "edm", "electro", "techno", "house", "deep house",
                        "trance", "drum and bass", "dnb", "dubstep", "synthwave"]),
        ("Hip-hop", ["hip hop", "hiphop", "hip-hop", "rap", "trap"]),
        ("Soul", ["soul", "r&b", "rnb", "funk", "motown", "neo soul"]),
        ("Blues", ["blues"]),
        ("Country", ["country", "classic country", "americana", "bluegrass"]),
        ("Folk", ["folk", "singer-songwriter", "acoustic"]),
        ("Latin", ["latin", "latino", "salsa", "reggaeton", "bachata", "cumbia", "musica latina"]),
        ("Reggae", ["reggae", "dub", "ska", "dancehall"]),
        ("Metal", ["metal", "heavy metal"]),
        ("Indie", ["indie", "indie rock", "indie pop"]),
        ("Alternative", ["alternative", "alternative rock", "alt rock", "punk", "grunge", "new wave"]),
        ("Rock", ["rock", "classic rock", "hard rock", "pop rock", "soft rock"]),
        ("Pop", ["pop", "top 40", "hits", "charts", "adult contemporary", "dance pop"]),
        ("Dance", ["dance", "disco", "club"]),
        ("Oldies", ["oldies", "50s", "60s", "70s", "80s", "90s", "classic hits"]),
        ("Christian", ["christian", "gospel", "worship", "christian music"]),
        ("World", ["world", "world music", "afrobeats", "afrobeat", "african", "bossa nova",
                   "k-pop", "kpop", "j-pop", "bollywood"]),
        ("Eclectic", ["eclectic", "freeform", "variety", "college radio"]),
    ]
    private static let speechGenres: Set<String> = ["News", "Talk", "Sports", "Public radio", "Comedy"]

    /// Genres a station's tags name, most telling first. Radio Browser
    /// lists tags A to Z, so the first tag says little; a station tagging
    /// five or more music genres reads as "Eclectic".
    static func genres(for tags: [String]) -> [String] {
        let lowered = Set(tags.map { $0.lowercased().trimmingCharacters(in: .whitespaces) })
        let found = genreTags.filter { !$0.tags.isDisjoint(with: lowered) }.map(\.label)
        let music = found.filter { !speechGenres.contains($0) }
        guard music.count >= 5 else { return found }
        return found.filter { speechGenres.contains($0) } + ["Eclectic"]
    }

    private static let junkTags: Set<String> = [
        "radio", "fm", "am", "music", "internet", "internet radio", "online", "online radio",
        "web", "webradio", "web radio", "24/7", "live", "hd", "stereo", "free", "non-commercial",
        "noncommercial", "commercial", "local", "local music", "community", "station", "aac",
        "mp3", "hls", "m3u8", "usa", "united states", "uk", "english", "various",
    ]

    /// A tag worth showing when no known genre matches: short, not filler,
    /// not a bitrate or a hashtag, not the station's own place.
    static func fallbackTag(_ tags: [String], excluding places: [String?] = []) -> String? {
        let skip = Set(places.compactMap { $0?.lowercased() })
        for raw in tags {
            let tag = raw.trimmingCharacters(in: .whitespaces).lowercased()
            guard !tag.isEmpty, tag.count <= 20, !junkTags.contains(tag), !skip.contains(tag),
                  !tag.hasPrefix("#"), !tag.contains("kbps"),
                  tag.rangeOfCharacter(from: .letters) != nil
            else { continue }
            return tag.prefix(1).uppercased() + tag.dropFirst()
        }
        return nil
    }

    private static let shortCountryNames = ["US": "US", "GB": "UK", "AE": "UAE"]

    /// Where a station is, as briefly as possible: its state when it's in
    /// the listener's country, else the country.
    static func placeName(
        for station: RadioStationInfo, homeCountry: String?,
        countryName: (String) -> String? = { _ in nil }
    ) -> String? {
        let code = (station.countryCode ?? "").uppercased()
        let state = (station.state ?? "").trimmingCharacters(in: .whitespaces)
        if !state.isEmpty, code.isEmpty || code == homeCountry?.uppercased() { return state }
        guard !code.isEmpty else { return nil }
        return shortCountryNames[code] ?? countryName(code) ?? code
    }

    /// "New York · News", "France · Jazz". With `showsPlace: false` (Near
    /// you, where the place is the heading) up to two genres:
    /// "Indie · Rock". Never a web address.
    static func subtitle(
        for station: RadioStationInfo, homeCountry: String?, showsPlace: Bool = true,
        countryName: (String) -> String? = { _ in nil }
    ) -> String? {
        if let blurb = station.blurb?.trimmingCharacters(in: .whitespaces), !blurb.isEmpty { return blurb }
        let place = showsPlace ? placeName(for: station, homeCountry: homeCountry, countryName: countryName) : nil
        var named = genres(for: station.tags)
        if named.isEmpty, let tag = fallbackTag(station.tags, excluding: [place, station.state]) {
            named = [tag]
        }
        let parts = [place].compactMap { $0 } + named.prefix(showsPlace ? 1 : 2)
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// "Near Oakland, CA"
    static func nearLabel(_ place: String?) -> String {
        guard let place = place?.trimmingCharacters(in: .whitespaces), !place.isEmpty else { return "Near you" }
        return "Near \(place)"
    }

    private static let countriesWithThe = [
        "US": "the US", "GB": "the UK", "AE": "the UAE", "NL": "the Netherlands",
        "PH": "the Philippines", "BS": "the Bahamas", "DO": "the Dominican Republic",
        "GM": "the Gambia", "MV": "the Maldives",
    ]

    /// "In the US", "In France".
    static func countryLabel(code: String?, name: String?) -> String {
        guard let code = code?.uppercased(), !code.isEmpty else { return "Popular now" }
        if let special = countriesWithThe[code] { return "In \(special)" }
        if let name = name?.trimmingCharacters(in: .whitespaces), !name.isEmpty { return "In \(name)" }
        return "In \(code)"
    }

    /// Radio Browser spells states out ("California"); the phone's
    /// geocoder often abbreviates them ("CA").
    static func regionName(_ region: String?, countryCode: String?) -> String? {
        guard let region = region?.trimmingCharacters(in: .whitespaces), !region.isEmpty else { return nil }
        let code = region.uppercased()
        switch countryCode?.uppercased() {
        case "US": return usStates[code] ?? region
        case "CA": return canadianProvinces[code] ?? region
        case "AU": return australianStates[code] ?? region
        default: return region
        }
    }

    /// Radio Browser's name for a language ("english") from an ISO code ("en").
    static func directoryLanguage(forCode code: String?) -> String? {
        guard let code = code?.trimmingCharacters(in: .whitespaces), !code.isEmpty,
              let name = Locale(identifier: "en_US").localizedString(forLanguageCode: code),
              name.lowercased() != code.lowercased()
        else { return nil }
        return name.lowercased()
    }

    private static let usStates = [
        "AL": "Alabama", "AK": "Alaska", "AZ": "Arizona", "AR": "Arkansas", "CA": "California",
        "CO": "Colorado", "CT": "Connecticut", "DE": "Delaware", "DC": "District of Columbia",
        "FL": "Florida", "GA": "Georgia", "HI": "Hawaii", "ID": "Idaho", "IL": "Illinois",
        "IN": "Indiana", "IA": "Iowa", "KS": "Kansas", "KY": "Kentucky", "LA": "Louisiana",
        "ME": "Maine", "MD": "Maryland", "MA": "Massachusetts", "MI": "Michigan", "MN": "Minnesota",
        "MS": "Mississippi", "MO": "Missouri", "MT": "Montana", "NE": "Nebraska", "NV": "Nevada",
        "NH": "New Hampshire", "NJ": "New Jersey", "NM": "New Mexico", "NY": "New York",
        "NC": "North Carolina", "ND": "North Dakota", "OH": "Ohio", "OK": "Oklahoma", "OR": "Oregon",
        "PA": "Pennsylvania", "RI": "Rhode Island", "SC": "South Carolina", "SD": "South Dakota",
        "TN": "Tennessee", "TX": "Texas", "UT": "Utah", "VT": "Vermont", "VA": "Virginia",
        "WA": "Washington", "WV": "West Virginia", "WI": "Wisconsin", "WY": "Wyoming",
        "PR": "Puerto Rico",
    ]

    private static let canadianProvinces = [
        "AB": "Alberta", "BC": "British Columbia", "MB": "Manitoba", "NB": "New Brunswick",
        "NL": "Newfoundland and Labrador", "NS": "Nova Scotia", "NT": "Northwest Territories",
        "NU": "Nunavut", "ON": "Ontario", "PE": "Prince Edward Island", "QC": "Quebec",
        "SK": "Saskatchewan", "YT": "Yukon",
    ]

    private static let australianStates = [
        "NSW": "New South Wales", "VIC": "Victoria", "QLD": "Queensland", "WA": "Western Australia",
        "SA": "South Australia", "TAS": "Tasmania", "ACT": "Australian Capital Territory",
        "NT": "Northern Territory",
    ]

    // MARK: - Easy add

    enum Flavour: String, CaseIterable, Sendable {
        case news, eclectic, jazz, classical, electronic, world

        var title: String {
            switch self {
            case .news: return "News & talk"
            case .eclectic: return "Eclectic"
            case .jazz: return "Jazz"
            case .classical: return "Classical"
            case .electronic: return "Electronic & chill"
            case .world: return "World"
            }
        }
    }

    /// A well-known station, found in Radio Browser by its stationuuid
    /// (stable across renames). `stream` plays when the directory can't be
    /// reached.
    struct Pick: Hashable, Sendable {
        let uuid: String
        let name: String
        let blurb: String
        let flavour: Flavour
        let stream: String
        let homepage: String
    }

    /// Checked against Radio Browser and each stream in December 2026.
    static let picks: [Pick] = [
        Pick(uuid: "7ba4c184-fc2b-11e9-bbf2-52543be04c81", name: "NPR", blurb: "US · News",
             flavour: .news, stream: "https://npr-ice.streamguys1.com/live.mp3",
             homepage: "https://www.npr.org/"),
        Pick(uuid: "598c4d0e-6b06-43fb-bff4-717c591213a9", name: "BBC World Service", blurb: "London · News",
             flavour: .news, stream: "https://stream.live.vc.bbcmedia.co.uk/bbc_world_service",
             homepage: "https://www.bbc.co.uk/worldserviceradio"),
        Pick(uuid: "19621204-3051-48ea-ba58-1de4e02d034f", name: "BBC Radio 4", blurb: "London · Talk",
             flavour: .news,
             stream: "https://as-hls-ww-live.akamaized.net/pool_55057080/live/ww/bbc_radio_fourfm/bbc_radio_fourfm.isml/bbc_radio_fourfm-audio=320000.norewind.m3u8",
             homepage: "https://www.bbc.co.uk/radio4"),
        Pick(uuid: "f34ae431-42cd-4ef1-8a24-f4eca8a70cc1", name: "WNYC", blurb: "New York · News",
             flavour: .news, stream: "https://fm939.wnyc.org/wnycfm.aac",
             homepage: "https://www.wnyc.org/"),
        Pick(uuid: "56032d64-d678-49e0-bb2b-457a96317dd9", name: "KQED", blurb: "San Francisco · News",
             flavour: .news, stream: "https://hls.kqed.org/hls/kqed_app/playlist.m3u8",
             homepage: "https://www.kqed.org/radio"),
        Pick(uuid: "4bb85759-d22b-433b-b256-29ad8a6e9ecd", name: "CBC Radio One", blurb: "Toronto · News",
             flavour: .news, stream: "https://26183.live.streamtheworld.com/CBLAFM_CBC_SC",
             homepage: "https://www.cbc.ca/listen"),
        Pick(uuid: "42c0308b-908d-4243-92e5-05d658ecb781", name: "KEXP", blurb: "Seattle · Indie",
             flavour: .eclectic, stream: "https://kexp.streamguys1.com/kexp160.aac",
             homepage: "https://www.kexp.org/"),
        Pick(uuid: "d61e880e-e8f0-11e9-a96c-52543be04c81", name: "Radio Paradise", blurb: "California · Eclectic",
             flavour: .eclectic, stream: "https://stream.radioparadise.com/aac-128",
             homepage: "https://radioparadise.com/"),
        Pick(uuid: "61d90ec1-615e-489b-a175-110076596a3b", name: "WFMU", blurb: "New Jersey · Freeform",
             flavour: .eclectic, stream: "https://stream0.wfmu.org/freeform-high.aac",
             homepage: "https://wfmu.org/"),
        Pick(uuid: "961e6cac-0601-11e8-ae97-52543be04c81", name: "NTS Radio 1", blurb: "London · Eclectic",
             flavour: .eclectic, stream: "https://stream-relay-geo.ntslive.net/stream",
             homepage: "https://www.nts.live/"),
        Pick(uuid: "18e31f25-53c8-4213-a1ec-dccc0443a788", name: "KCRW Eclectic 24", blurb: "Los Angeles · Eclectic",
             flavour: .eclectic, stream: "https://streams.kcrw.com/e24_mp3",
             homepage: "https://www.kcrw.com/music/shows/eclectic24"),
        Pick(uuid: "1c6dcd6f-88c6-4fd4-8191-078435168e85", name: "BBC Radio 6 Music", blurb: "London · Alternative",
             flavour: .eclectic,
             stream: "https://as-hls-ww-live.akamaized.net/pool_81827798/live/ww/bbc_6music/bbc_6music.isml/bbc_6music-audio%3d320000.norewind.m3u8",
             homepage: "https://www.bbc.co.uk/6music"),
        Pick(uuid: "1d730b8a-49e2-403d-870c-07b1e27be7fd", name: "Jazz24", blurb: "Seattle · Jazz",
             flavour: .jazz, stream: "https://knkx-live-a.edge.audiocdn.com/6285_256k",
             homepage: "https://www.jazz24.org/"),
        Pick(uuid: "3487079b-91b1-4fb8-b315-c4150e705b7a", name: "WBGO", blurb: "Newark · Jazz",
             flavour: .jazz, stream: "https://ais-sa8.cdnstream1.com/3629_128.mp3",
             homepage: "https://www.wbgo.org/"),
        Pick(uuid: "1b4afcc2-6630-4557-b6f1-23efa84880c3", name: "TSF Jazz", blurb: "Paris · Jazz",
             flavour: .jazz, stream: "https://tsfjazz.ice.infomaniak.ch/tsfjazz-high.mp3",
             homepage: "https://www.tsfjazz.com/"),
        Pick(uuid: "a2bd7f10-4831-416a-939c-729be46ec76a", name: "WQXR", blurb: "New York · Classical",
             flavour: .classical, stream: "https://stream.wqxr.org/wqxr",
             homepage: "https://www.wqxr.org/"),
        Pick(uuid: "8e026737-4219-4681-aba8-77db205024da", name: "Radio Swiss Classic", blurb: "Switzerland · Classical",
             flavour: .classical, stream: "https://stream.srg-ssr.ch/srgssr/rsc_de/aac/192",
             homepage: "https://www.radioswissclassic.ch/"),
        Pick(uuid: "03e68f6d-1ca3-459f-891a-c55d84711646", name: "BBC Radio 3", blurb: "London · Classical",
             flavour: .classical,
             stream: "https://as-hls-ww-live.akamaized.net/pool_23461179/live/ww/bbc_radio_three/bbc_radio_three.isml/bbc_radio_three-audio%3d128000.norewind.m3u8",
             homepage: "https://www.bbc.co.uk/radio3"),
        Pick(uuid: "960cf833-0601-11e8-ae97-52543be04c81", name: "Groove Salad", blurb: "SomaFM · Downtempo",
             flavour: .electronic, stream: "https://ice6.somafm.com/groovesalad-128-mp3",
             homepage: "https://somafm.com/groovesalad/"),
        Pick(uuid: "960eb2e9-0601-11e8-ae97-52543be04c81", name: "Drone Zone", blurb: "SomaFM · Ambient",
             flavour: .electronic, stream: "https://ice4.somafm.com/dronezone-128-mp3",
             homepage: "https://somafm.com/dronezone/"),
        Pick(uuid: "960a0f41-0601-11e8-ae97-52543be04c81", name: "Radio Meuh", blurb: "French Alps · Electronic",
             flavour: .electronic, stream: "https://radiomeuh.ice.infomaniak.ch/radiomeuh-128.mp3",
             homepage: "https://www.radiomeuh.com/"),
        Pick(uuid: "7b6aca3d-dfa3-47dd-9f57-820b04c3f339", name: "FIP", blurb: "Paris · Eclectic",
             flavour: .world, stream: "https://stream.radiofrance.fr/fip/fip.m3u8",
             homepage: "https://www.radiofrance.fr/fip"),
        Pick(uuid: "121cc91e-1f4d-41d5-b7f3-5d09c688fc2f", name: "Radio Nova", blurb: "Paris · World & soul",
             flavour: .world, stream: "https://novazz.ice.infomaniak.ch/novazz-128.mp3",
             homepage: "https://www.nova.fr/"),
        Pick(uuid: "f3046015-246d-4175-ad7f-718a0cc8a393", name: "triple j", blurb: "Sydney · New music",
             flavour: .world,
             stream: "https://mediaserviceslive.akamaized.net/hls/live/2038308/triplejnsw/master.m3u8",
             homepage: "https://www.abc.net.au/triplej"),
    ]

    /// The picks as stations, in curated order. The directory's copy
    /// brings the current stream, logo and tags; our name and blurb always
    /// win (directory names run long: "KEXP: The greatest radio station in
    /// the galaxy"). Without a directory copy the built-in stream plays.
    static func resolve(_ picks: [Pick], found: [RadioStationInfo]) -> [RadioStationInfo] {
        var byID: [String: RadioStationInfo] = [:]
        for station in found {
            if let id = station.directoryID, byID[id] == nil { byID[id] = station }
        }
        return picks.map { pick in
            let hit = byID[pick.uuid]
            return RadioStationInfo(
                id: directoryPrefix + pick.uuid,
                source: .directory,
                name: pick.name,
                streamUrl: webAddress(hit?.streamUrl) ?? pick.stream,
                homePageUrl: webAddress(hit?.homePageUrl) ?? pick.homepage,
                favicon: webAddress(hit?.favicon),
                tags: hit?.tags ?? [],
                countryCode: hit?.countryCode,
                state: hit?.state,
                languages: hit?.languages ?? [],
                directoryID: pick.uuid,
                clickCount: hit?.clickCount,
                blurb: pick.blurb)
        }
    }

    struct Page: Identifiable, Hashable, Sendable {
        let id: String
        /// Small label over the page (Easy add's flavour), if any.
        let title: String?
        let stations: [RadioStationInfo]
    }

    /// Pages of up to `rows` stations for a sideways shelf.
    static func pages(_ stations: [RadioStationInfo], rows: Int) -> [Page] {
        let size = max(1, rows)
        return stride(from: 0, to: stations.count, by: size).map { start in
            let slice = Array(stations[start..<min(start + size, stations.count)])
            return Page(id: slice.first?.id ?? "\(start)", title: nil, stations: slice)
        }
    }

    /// Easy add pages: never mixing flavours, each labelled with its flavour.
    static func pickPages(_ stations: [RadioStationInfo], rows: Int, picks: [Pick] = picks) -> [Page] {
        var flavourByID: [String: Flavour] = [:]
        for pick in picks { flavourByID[pick.uuid] = pick.flavour }
        var groups: [(flavour: Flavour?, stations: [RadioStationInfo])] = []
        for station in stations {
            let flavour = station.directoryID.flatMap { flavourByID[$0] }
            if let last = groups.last, last.flavour == flavour {
                groups[groups.count - 1].stations.append(station)
            } else {
                groups.append((flavour, [station]))
            }
        }
        return groups.flatMap { group in
            pages(group.stations, rows: rows).map {
                Page(id: $0.id, title: group.flavour?.title, stations: $0.stations)
            }
        }
    }

    // MARK: - Browse by genre

    struct Genre: Identifiable, Hashable, Sendable {
        let id: String
        let title: String
        /// Radio Browser tags to search. Each matches as part of a tag, so
        /// "jazz" also finds "smooth jazz".
        let tags: [String]
    }

    static let genres: [Genre] = [
        Genre(id: "jazz", title: "Jazz", tags: ["jazz"]),
        Genre(id: "classical", title: "Classical", tags: ["classical"]),
        Genre(id: "electronic", title: "Electronic", tags: ["electronic"]),
        Genre(id: "indie", title: "Indie", tags: ["indie"]),
        Genre(id: "hiphop", title: "Hip-hop", tags: ["hip hop", "hiphop", "hip-hop"]),
        Genre(id: "lofi", title: "Lo-fi", tags: ["lofi", "lo-fi"]),
        Genre(id: "ambient", title: "Ambient", tags: ["ambient"]),
        Genre(id: "chill", title: "Chill", tags: ["chill", "downtempo"]),
        Genre(id: "rock", title: "Rock", tags: ["rock"]),
        Genre(id: "soul", title: "Soul", tags: ["soul", "funk"]),
        Genre(id: "country", title: "Country", tags: ["country"]),
        Genre(id: "latin", title: "Latin", tags: ["latin"]),
        Genre(id: "reggae", title: "Reggae", tags: ["reggae"]),
        Genre(id: "blues", title: "Blues", tags: ["blues"]),
        Genre(id: "folk", title: "Folk", tags: ["folk"]),
        Genre(id: "metal", title: "Metal", tags: ["metal"]),
    ]

    static let holiday = Genre(id: "holiday", title: "Holiday", tags: ["christmas"])

    /// The genre chips. Holiday leads from mid-November through December.
    static func genres(on date: Date, calendar: Calendar = .current) -> [Genre] {
        let parts = calendar.dateComponents([.month, .day], from: date)
        let festive = parts.month == 12 || (parts.month == 11 && (parts.day ?? 0) >= 15)
        return festive ? [holiday] + genres : genres
    }
}
#endif
