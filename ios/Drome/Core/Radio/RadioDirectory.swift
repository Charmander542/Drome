import Foundation

/// A station from the Radio Browser directory (radio-browser.info), the
/// free community database of internet radio streams.
struct DirectoryStation: Decodable, Identifiable, Hashable {
    let stationuuid: String
    let name: String
    let url: String
    let urlResolved: String?
    let homepage: String?
    let tags: String?
    let country: String?
    let countrycode: String?
    /// State or province: "Washington".
    let state: String?
    /// Comma-separated language names: "english,spanish".
    let language: String?
    let codec: String?
    let bitrate: Int?
    let clickcount: Int?
    let favicon: String?

    var id: String { stationuuid }

    private enum CodingKeys: String, CodingKey {
        case stationuuid, name, url, homepage, tags, country, countrycode, state, language
        case codec, bitrate, clickcount, favicon
        case urlResolved = "url_resolved"
    }

    /// Lowercased tags, in the directory's (A to Z) order.
    var tagList: [String] {
        Self.list(tags)
    }

    /// Lowercased language names.
    var languageList: [String] {
        Self.list(language)
    }

    /// The logo address when it's a web address.
    var faviconString: String? {
        guard let raw = favicon?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              URL(string: raw)?.scheme?.hasPrefix("http") == true else { return nil }
        return raw
    }

    private static func list(_ raw: String?) -> [String] {
        (raw ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
    }

    /// The address to play and to save: the resolved stream when the
    /// directory has one, else what the station submitted.
    var streamURLString: String {
        let resolved = urlResolved?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return resolved.isEmpty ? url.trimmingCharacters(in: .whitespacesAndNewlines) : resolved
    }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Station" : trimmed
    }

    var homePageString: String? {
        guard let homepage, URL(string: homepage)?.scheme?.hasPrefix("http") == true else { return nil }
        return homepage
    }
}

/// Radio Browser search. The API runs on a few mirrors; try them in order.
enum RadioDirectory {
    /// Ids of stations played straight from the directory (not saved).
    static let previewIDPrefix = "rb:"

    private static let hosts = [
        "de1.api.radio-browser.info",
        "de2.api.radio-browser.info",
        "all.api.radio-browser.info",
    ]

    /// Stations whose name or genre tag matches, most played first.
    static func search(_ query: String, limit: Int = 40) async throws -> [DirectoryStation] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let common = [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "hidebroken", value: "true"),
            URLQueryItem(name: "order", value: "clickcount"),
            URLQueryItem(name: "reverse", value: "true"),
        ]
        async let byName = fetch("/json/stations/search", query: [URLQueryItem(name: "name", value: q)] + common)
        async let byTag = try? fetch("/json/stations/search", query: [URLQueryItem(name: "tag", value: q.lowercased())] + common)
        let names = try await byName
        let tags = await byTag ?? []
        var seen = Set<String>()
        var merged: [DirectoryStation] = []
        for station in names + tags where seen.insert(station.id).inserted {
            merged.append(station)
        }
        // Name matches first, then tag matches, each by popularity — but
        // an exact name hit always leads.
        let lower = q.lowercased()
        if let exact = merged.firstIndex(where: { $0.displayName.lowercased() == lower }), exact > 0 {
            merged.insert(merged.remove(at: exact), at: 0)
        }
        return Array(merged.prefix(limit))
    }

    /// The most played stations right now.
    static func popular(limit: Int = 40) async throws -> [DirectoryStation] {
        try await fetch("/json/stations/topclick/\(limit)",
                        query: [URLQueryItem(name: "hidebroken", value: "true")])
    }

    /// Stations by stationuuid (stable across renames), in one request.
    static func stations(uuids: [String]) async throws -> [DirectoryStation] {
        guard !uuids.isEmpty else { return [] }
        return try await fetch("/json/stations/byuuid",
                               query: [URLQueryItem(name: "uuids", value: uuids.joined(separator: ","))])
    }

    /// Stations within `radiusMeters` of a point, most played first. Only
    /// stations that list a location can match.
    static func nearby(latitude: Double, longitude: Double, radiusMeters: Int,
                       limit: Int = 40) async throws -> [DirectoryStation] {
        try await fetch("/json/stations/search", query: [
            URLQueryItem(name: "geo_lat", value: String(format: "%.2f", latitude)),
            URLQueryItem(name: "geo_long", value: String(format: "%.2f", longitude)),
            URLQueryItem(name: "geo_distance", value: String(radiusMeters)),
            URLQueryItem(name: "has_geo_info", value: "true"),
        ] + ranked(limit: limit))
    }

    /// The most played stations in a country, or in one state of it.
    static func popular(countryCode: String, state: String? = nil,
                        limit: Int = 40) async throws -> [DirectoryStation] {
        var query = [URLQueryItem(name: "countrycode", value: countryCode.uppercased())]
        if let state, !state.isEmpty {
            query += [URLQueryItem(name: "state", value: state), URLQueryItem(name: "stateExact", value: "true")]
        }
        return try await fetch("/json/stations/search", query: query + ranked(limit: limit))
    }

    /// Stations with a tag (matched as part of a tag: "jazz" finds "smooth
    /// jazz"), optionally only in one country or language.
    static func tagged(_ tag: String, countryCode: String? = nil, language: String? = nil,
                       limit: Int = 40) async throws -> [DirectoryStation] {
        var query = [URLQueryItem(name: "tag", value: tag.lowercased())]
        if let countryCode, !countryCode.isEmpty {
            query.append(URLQueryItem(name: "countrycode", value: countryCode.uppercased()))
        }
        if let language, !language.isEmpty {
            query.append(URLQueryItem(name: "language", value: language))
        }
        return try await fetch("/json/stations/search", query: query + ranked(limit: limit))
    }

    private static func ranked(limit: Int) -> [URLQueryItem] {
        [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "hidebroken", value: "true"),
            URLQueryItem(name: "order", value: "clickcount"),
            URLQueryItem(name: "reverse", value: "true"),
        ]
    }

    /// Radio Browser asks apps to report a play so its popularity ranking
    /// stays useful. Fire and forget.
    static func notePlayed(_ station: DirectoryStation) {
        notePlayed(uuid: station.stationuuid)
    }

    static func notePlayed(uuid: String) {
        guard !uuid.isEmpty else { return }
        Task.detached {
            _ = try? await fetchData("/json/url/\(uuid)", query: [])
        }
    }

    private static func fetch(_ path: String, query: [URLQueryItem]) async throws -> [DirectoryStation] {
        let data = try await fetchData(path, query: query)
        return try JSONDecoder().decode([DirectoryStation].self, from: data)
            .filter { URL(string: $0.streamURLString)?.scheme?.hasPrefix("http") == true }
    }

    private static func fetchData(_ path: String, query: [URLQueryItem]) async throws -> Data {
        var lastError: Error = URLError(.cannotFindHost)
        for host in hosts {
            var components = URLComponents()
            components.scheme = "https"
            components.host = host
            components.path = path
            if !query.isEmpty { components.queryItems = query }
            guard let url = components.url else { continue }
            var request = URLRequest(url: url, timeoutInterval: 8)
            request.setValue("Boop/1.0", forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    lastError = URLError(.badServerResponse)
                    continue
                }
                return data
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if (error as? URLError)?.code == .cancelled { throw error }
                lastError = error
            }
        }
        throw lastError
    }
}
