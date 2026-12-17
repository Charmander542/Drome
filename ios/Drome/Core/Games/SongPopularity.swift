import Foundation

// How big a song is worldwide, for Bigger Hit. Deezer's public catalog (no
// key, no account) gives every track a `rank`: its popularity from Deezer's
// listening around the world, close to 1,000,000 for the biggest hits and a
// few hundred thousand for a well-known album track. Pure Foundation so the
// swiftc test runner checks the matching the app ships.

enum SongPopularity {
    /// One search result.
    struct Hit: Equatable, Sendable {
        var title: String
        var titleShort: String?
        var artist: String
        var rank: Int
    }

    enum Lookup: Equatable, Sendable {
        case rank(Int)
        /// Deezer has no copy of this song (only covers, or nothing).
        case missing
        /// Couldn't ask: offline, or Deezer down or busy. Never cached.
        case failed
    }

    enum Response: Equatable, Sendable {
        case hits([Hit])
        /// Deezer's rate limit ("Quota limit exceeded"): wait, then ask again.
        case busy
        case failed
    }

    // MARK: Matching

    /// The song's score: its best-ranked copy by the same artist. The album
    /// cut, the single, a remaster and a live take are all the song, and the
    /// one most people play is how big it is. Nil when every result is a
    /// cover or a different song.
    static func bestRank(in hits: [Hit], title: String, artist: String) -> Int? {
        let want = titleKey(title)
        let artists = artistKeys(artist)
        guard !want.isEmpty, !artists.isEmpty else { return nil }
        return hits
            .filter { hit in
                hit.rank > 0
                    && (titleKey(hit.title) == want || hit.titleShort.map(titleKey) == want)
                    && !artistKeys(hit.artist).isDisjoint(with: artists)
            }
            .map(\.rank)
            .max()
    }

    /// A title with version notes dropped ("(Live)", " - 2011 Remaster",
    /// "feat. …"), "&" read as "and".
    static func titleKey(_ title: String) -> String {
        PopularTracks.titleKey(title.replacingOccurrences(of: "&", with: " and "))
    }

    /// Every name a credit answers to: the whole credit and each artist in
    /// it, so "Bon Iver & St. Vincent" also matches Deezer's "Bon Iver".
    static func artistKeys(_ credit: String) -> Set<String> {
        var keys = Set<String>()
        for name in [credit] + splitCredit(credit) {
            let key = GameDeck.artistKey(name)
            if !key.isEmpty { keys.insert(key) }
        }
        return keys
    }

    /// The artists in a credit, lowercased.
    static func splitCredit(_ credit: String) -> [String] {
        let separators = [",", ";", "/", " & ", " + ", " and ", " x ", " × ", " feat. ", " feat ",
                          " ft. ", " ft ", " featuring ", " with ", " vs. ", " vs "]
        var parts = [credit.lowercased()]
        for separator in separators {
            parts = parts.flatMap { $0.components(separatedBy: separator) }
        }
        return parts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// One key per song for the cache: same title and artist, same song.
    static func cacheKey(title: String, artist: String) -> String {
        let title = titleKey(title)
        let artist = GameDeck.artistKey(artist)
        guard !title.isEmpty, !artist.isEmpty else { return "" }
        return title + "|" + artist
    }

    // MARK: Requests

    /// A plain search first, then a fielded one (`artist:"…" track:"…"`).
    /// Each misses songs the other finds: the fielded search has no "Nantes"
    /// by Beirut, and covers can crowd an old hit out of a plain search.
    static func searchURLs(title: String, artist: String) -> [URL] {
        let base = baseTitle(title)
        let credit = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, !credit.isEmpty else { return [] }
        let lead = leadArtist(credit)
        let queries = [
            "\(credit) \(base)",
            "artist:\"\(lead.replacingOccurrences(of: "\"", with: ""))\" track:\"\(base.replacingOccurrences(of: "\"", with: ""))\"",
        ]
        return queries.compactMap { query in
            guard var components = URLComponents(string: "https://api.deezer.com/search/track") else { return nil }
            components.queryItems = [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "limit", value: "25"),
            ]
            // A bare "+" reads as a space on the server ("Florence + the Machine").
            let encoded = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            components.percentEncodedQuery = encoded
            return components.url
        }
    }

    /// The credit without featured guests. Band names stay whole ("Florence
    /// + the Machine", "Earth, Wind & Fire"): Deezer's artist field is
    /// forgiving about duets, not about half a band name.
    static func leadArtist(_ credit: String) -> String {
        var lead = credit
        for marker in [" feat. ", " feat ", " ft. ", " ft ", " featuring ", " (feat", " (ft"] {
            if let range = lead.range(of: marker, options: .caseInsensitive) {
                lead = String(lead[..<range.lowerBound])
            }
        }
        let trimmed = lead.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? credit : trimmed
    }

    /// The title as people search it: no "(Remastered)", " - Live", "feat. …".
    static func baseTitle(_ raw: String) -> String {
        var depth = 0
        var kept = ""
        for character in raw {
            switch character {
            case "(", "[", "{": depth += 1
            case ")", "]", "}": depth = max(0, depth - 1)
            default: if depth == 0 { kept.append(character) }
            }
        }
        for separator in [" - ", " – ", " — "] {
            if let range = kept.range(of: separator) { kept = String(kept[..<range.lowerBound]) }
        }
        for marker in [" feat. ", " feat ", " ft. ", " ft ", " featuring "] {
            if let range = kept.range(of: marker, options: .caseInsensitive) {
                kept = String(kept[..<range.lowerBound])
            }
        }
        let trimmed = kept.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
    }

    private struct Payload: Decodable {
        struct Track: Decodable {
            struct Artist: Decodable { var name: String? }
            var title: String?
            var title_short: String?
            var rank: Int?
            var artist: Artist?
        }

        struct Failure: Decodable { var code: Int? }

        var data: [Track]?
        var error: Failure?
    }

    /// Deezer answers errors with a 200 and an `error` object; code 4 is the
    /// rate limit.
    static func parse(_ data: Data) -> Response {
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return .failed }
        if let error = payload.error {
            return error.code == 4 ? .busy : .failed
        }
        let hits = (payload.data ?? []).compactMap { track -> Hit? in
            guard let title = track.title, let name = track.artist?.name else { return nil }
            return Hit(title: title, titleShort: track.title_short, artist: name, rank: track.rank ?? 0)
        }
        return .hits(hits)
    }
}

/// Looks songs up on Deezer and keeps the answers on the phone: a found
/// score for a month, "Deezer doesn't have it" for a week. Requests go out
/// a little apart (Deezer allows 50 every 5 seconds), and two asks for the
/// same song share one request.
actor SongPopularityService {
    typealias Fetch = @Sendable (URL) async throws -> Data

    static let shared = SongPopularityService()

    struct Entry: Codable, Equatable, Sendable {
        /// Nil when Deezer doesn't have the song.
        var rank: Int?
        var checked: Date
    }

    static let foundLife: TimeInterval = 30 * 86_400
    static let missingLife: TimeInterval = 7 * 86_400
    static let maxEntries = 5_000

    private let fetch: Fetch
    private let fileURL: URL?
    private let spacing: TimeInterval
    /// How long everyone waits after Deezer says it's busy.
    private let busyWait: TimeInterval
    private let now: @Sendable () -> Date
    private var entries: [String: Entry] = [:]
    private var loaded = false
    private var saving: Task<Void, Never>?
    private var inFlight: [String: Task<SongPopularity.Lookup, Never>] = [:]
    private var nextSlot = Date.distantPast
    /// Requests sent, for tests.
    private(set) var requests = 0

    init(fetch: Fetch? = nil,
         fileURL: URL? = SongPopularityService.defaultFile,
         spacing: TimeInterval = 0.15,
         busyWait: TimeInterval = 5.5,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.fetch = fetch ?? SongPopularityService.download
        self.fileURL = fileURL
        self.spacing = spacing
        self.busyWait = busyWait
        self.now = now
    }

    static var defaultFile: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("drome-song-popularity.json")
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 8
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    private static let download: Fetch = { url in
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    // MARK: Lookups

    func lookup(title: String, artist: String) async -> SongPopularity.Lookup {
        load()
        let key = SongPopularity.cacheKey(title: title, artist: artist)
        guard !key.isEmpty else { return .missing }
        if let entry = entries[key], isFresh(entry) {
            return entry.rank.map(SongPopularity.Lookup.rank) ?? .missing
        }
        if let running = inFlight[key] { return await running.value }
        let task = Task { await self.ask(title: title, artist: artist) }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        switch result {
        case .rank(let rank): remember(key, Entry(rank: rank, checked: now()))
        case .missing: remember(key, Entry(rank: nil, checked: now()))
        case .failed: break
        }
        return result
    }

    /// The cached answer, if there's a fresh one (no network).
    func cached(title: String, artist: String) -> SongPopularity.Lookup? {
        load()
        let key = SongPopularity.cacheKey(title: title, artist: artist)
        guard let entry = entries[key], isFresh(entry) else { return nil }
        return entry.rank.map(SongPopularity.Lookup.rank) ?? .missing
    }

    private func ask(title: String, artist: String) async -> SongPopularity.Lookup {
        var failed = false
        for url in SongPopularity.searchURLs(title: title, artist: artist) {
            switch await request(url) {
            case .hits(let hits):
                if let rank = SongPopularity.bestRank(in: hits, title: title, artist: artist) {
                    return .rank(rank)
                }
            case .busy, .failed:
                failed = true
            }
        }
        return failed ? .failed : .missing
    }

    private func request(_ url: URL) async -> SongPopularity.Response {
        for attempt in 0..<2 {
            await waitForSlot()
            guard !Task.isCancelled else { return .failed }
            requests += 1
            guard let data = try? await fetch(url) else { return .failed }
            let response = SongPopularity.parse(data)
            if response == .busy, attempt == 0 {
                // Over the limit: everyone waits out Deezer's 5 second window.
                nextSlot = max(nextSlot, now().addingTimeInterval(busyWait))
                continue
            }
            return response
        }
        return .busy
    }

    /// Takes the next send time before sleeping, so concurrent asks queue up.
    private func waitForSlot() async {
        let current = now()
        let slot = max(current, nextSlot)
        nextSlot = slot.addingTimeInterval(spacing)
        let wait = slot.timeIntervalSince(current)
        if wait > 0 {
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
    }

    private func isFresh(_ entry: Entry) -> Bool {
        now().timeIntervalSince(entry.checked) < (entry.rank == nil ? Self.missingLife : Self.foundLife)
    }

    // MARK: Storage

    private func remember(_ key: String, _ entry: Entry) {
        entries[key] = entry
        if entries.count > Self.maxEntries {
            let oldest = entries.sorted { $0.value.checked < $1.value.checked }
                .prefix(entries.count - Self.maxEntries)
            for (key, _) in oldest { entries[key] = nil }
        }
        scheduleSave()
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        guard let fileURL, let data = try? Data(contentsOf: fileURL),
              let saved = try? JSONDecoder().decode([String: Entry].self, from: data) else { return }
        // Answers from this run win over the file.
        entries = saved.merging(entries) { _, mine in mine }
    }

    private func scheduleSave() {
        saving?.cancel()
        saving = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self.flush()
        }
    }

    /// Writes the cache now.
    func flush() {
        saving?.cancel()
        saving = nil
        guard let fileURL, let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
