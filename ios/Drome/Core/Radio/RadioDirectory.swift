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
    let codec: String?
    let bitrate: Int?
    let clickcount: Int?
    let favicon: String?

    var id: String { stationuuid }

    private enum CodingKeys: String, CodingKey {
        case stationuuid, name, url, homepage, tags, country, countrycode, codec, bitrate, clickcount, favicon
        case urlResolved = "url_resolved"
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

    /// "United States · AAC 160k"
    var detailLine: String {
        var parts: [String] = []
        if let country, !country.isEmpty {
            parts.append(country == "The United States Of America" ? "United States" : country)
        }
        var format = (codec ?? "").uppercased()
        if format == "UNKNOWN" { format = "" }
        if let bitrate, bitrate > 0 {
            format += format.isEmpty ? "\(bitrate)k" : " \(bitrate)k"
        }
        if !format.isEmpty { parts.append(format) }
        return parts.joined(separator: " · ")
    }

    /// The first few genre tags, for the row's second line.
    var tagLine: String? {
        let list = (tags ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !list.isEmpty else { return nil }
        return list.prefix(3).joined(separator: ", ")
    }

    /// A playable stand-in so RadioPlayer can preview it before it's saved.
    var previewStation: InternetRadioStation {
        InternetRadioStation(id: RadioDirectory.previewIDPrefix + stationuuid,
                             name: displayName,
                             streamUrl: streamURLString,
                             homePageUrl: homePageString)
    }
}

/// Radio Browser search. The API runs on a few mirrors; try them in order.
enum RadioDirectory {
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

    /// Radio Browser asks apps to report a play so its popularity ranking
    /// stays useful. Fire and forget.
    static func notePlayed(_ station: DirectoryStation) {
        Task.detached {
            _ = try? await fetchData("/json/url/\(station.stationuuid)", query: [])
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
            request.setValue("Drome/1.0", forHTTPHeaderField: "User-Agent")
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
