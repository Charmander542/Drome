#if os(iOS) || os(macOS)
import Foundation

/// The Radio page's directory shelves (Easy add, Near you, News & talk) and
/// genre lists, kept for the session so switching Listen sections doesn't
/// fetch them again. Location is used only once the listener has allowed
/// it; asking happens from the "Use my location" tap, never on load.
@MainActor
final class RadioDiscovery: ObservableObject {
    static let shared = RadioDiscovery()

    struct Shelf: Equatable {
        var stations: [RadioStationInfo] = []
        var isLoading = false
        var failed = false
        fileprivate var loadedAt: Date?
        fileprivate var context = ""
    }

    struct GenreResult: Equatable {
        /// The listener's country, most played first.
        var local: [RadioStationInfo]
        /// Everywhere else, without the local ones.
        var world: [RadioStationInfo]
    }

    /// Curated stations: the built-in list until the directory answers.
    @Published private(set) var picks = RadioCatalog.resolve(RadioCatalog.picks, found: [])
    @Published private(set) var nearby = Shelf()
    /// "Near Oakland, CA" or "In the US".
    @Published private(set) var nearbyLabel = ""
    /// True when Near you used the listener's location.
    @Published private(set) var nearbyUsesLocation = false
    @Published private(set) var news = Shelf()

    private var picksResolved = false
    private var genreCache: [String: (result: GenreResult, at: Date)] = [:]
    /// Directory stations played from a list, by stream, so On Air can save
    /// one with its logo and tags.
    private var played: [String: RadioStationInfo] = [:]
    private static let freshFor: TimeInterval = 30 * 60

    private init() {}

    // MARK: Context

    /// The listener's country: from the last known place, else the phone's
    /// region setting.
    static var homeCountry: String? {
        ApproxLocation.shared.countryCode?.uppercased()
    }

    /// The phone's language as Radio Browser names it ("english").
    static var language: String? {
        RadioCatalog.directoryLanguage(forCode: Locale.current.language.languageCode?.identifier)
    }

    static func countryName(_ code: String) -> String? {
        Locale.current.localizedString(forRegionCode: code)
    }

    /// "New York · News"; see `RadioCatalog.subtitle`.
    static func subtitle(for station: RadioStationInfo, showsPlace: Bool = true) -> String? {
        RadioCatalog.subtitle(for: station, homeCountry: homeCountry, showsPlace: showsPlace,
                              countryName: countryName)
    }

    // MARK: Loading

    func loadIfNeeded() async {
        async let picks: Void = loadPicks(force: false)
        async let nearby: Void = loadNearby(force: false)
        async let news: Void = loadNews(force: false)
        _ = await (picks, nearby, news)
    }

    func refresh() async {
        async let picks: Void = loadPicks(force: true)
        async let nearby: Void = loadNearby(force: true)
        async let news: Void = loadNews(force: true)
        _ = await (picks, nearby, news)
    }

    func retryNearby() async { await loadNearby(force: true) }
    func retryNews() async { await loadNews(force: true) }

    /// From the "Use my location" tap: shows the system prompt if it hasn't
    /// been answered, then looks again either way.
    func useMyLocation() async {
        _ = await ApproxLocation.shared.requestAccess()
        await loadNearby(force: true)
    }

    /// Remembers a directory station that's being played and reports the
    /// play to Radio Browser (it asks apps to, for its rankings).
    func notePlayed(_ station: RadioStationInfo) {
        played[RadioCatalog.streamKey(station.streamUrl)] = station
        if station.source == .directory, let uuid = station.directoryID {
            RadioDirectory.notePlayed(uuid: uuid)
        }
    }

    /// The fullest copy seen of a stream (logo, tags), for saving the
    /// station that's on air.
    func known(streamUrl: String) -> RadioStationInfo? {
        let key = RadioCatalog.streamKey(streamUrl)
        if let hit = played[key] { return hit }
        return (picks + nearby.stations + news.stations).first { RadioCatalog.streamKey($0.streamUrl) == key }
    }

    private func isFresh(_ shelf: Shelf, context: String) -> Bool {
        guard let at = shelf.loadedAt, shelf.context == context, !shelf.stations.isEmpty else { return false }
        return -at.timeIntervalSinceNow < Self.freshFor
    }

    private func loadPicks(force: Bool) async {
        guard force || !picksResolved else { return }
        // Unreachable: keep the built-in streams; they play without the directory.
        guard let found = try? await RadioDirectory.stations(uuids: RadioCatalog.picks.map(\.uuid)) else { return }
        picks = RadioCatalog.resolve(RadioCatalog.picks, found: found.map(\.info))
        picksResolved = true
    }

    private func loadNearby(force: Bool) async {
        let location = ApproxLocation.shared
        let place = location.isAllowed ? await location.place() : nil
        let country = (place?.countryCode ?? location.countryCode)?.uppercased()
        let context = place.map { String(format: "geo:%.2f,%.2f", $0.latitude, $0.longitude) }
            ?? "country:\(country ?? "")"
        guard force || !isFresh(nearby, context: context) else { return }
        guard force || !nearby.isLoading else { return }
        nearby.isLoading = true
        defer { nearby.isLoading = false }

        // Closest first; widen until there's a shelf's worth.
        var steps: [[RadioStationInfo]] = []
        var reached = false
        func add(_ found: [DirectoryStation]?) {
            guard let found else { return }
            reached = true
            steps.append(found.map(\.info))
        }
        func enough() -> Bool { RadioCatalog.nearbyShelf(steps).count >= 8 }
        if let place {
            add(try? await RadioDirectory.nearby(latitude: place.latitude, longitude: place.longitude,
                                                 radiusMeters: 50_000))
            if !enough() {
                add(try? await RadioDirectory.nearby(latitude: place.latitude, longitude: place.longitude,
                                                     radiusMeters: 200_000))
            }
            if !enough(), let country, let state = RadioCatalog.regionName(place.region, countryCode: country) {
                add(try? await RadioDirectory.popular(countryCode: country, state: state))
            }
        }
        if !enough() {
            if let country {
                add(try? await RadioDirectory.popular(countryCode: country))
            } else {
                add(try? await RadioDirectory.popular())
            }
        }
        guard !Task.isCancelled else { return }
        guard reached else {
            nearby.failed = true
            return
        }
        let city = [place?.city, place?.region].compactMap { $0 }.filter { !$0.isEmpty }
        if place != nil, !city.isEmpty {
            nearbyLabel = RadioCatalog.nearLabel(city.joined(separator: ", "))
            nearbyUsesLocation = true
        } else {
            nearbyLabel = RadioCatalog.countryLabel(code: country, name: country.flatMap(Self.countryName))
            nearbyUsesLocation = false
        }
        nearby.stations = RadioCatalog.nearbyShelf(steps)
        nearby.failed = false
        nearby.loadedAt = Date()
        nearby.context = context
    }

    private func loadNews(force: Bool) async {
        let country = Self.homeCountry
        let language = Self.language
        let context = "\(country ?? "")|\(language ?? "")"
        guard force || !isFresh(news, context: context) else { return }
        guard force || !news.isLoading else { return }
        news.isLoading = true
        defer { news.isLoading = false }

        async let localFound = Self.localTagged(["news", "talk", "public radio"], countryCode: country)
        async let worldFound = Self.tagged(["news"], language: language)
        let (local, world) = await (localFound, worldFound)
        guard !Task.isCancelled else { return }
        guard local != nil || world != nil else {
            news.failed = true
            return
        }
        news.stations = RadioCatalog.newsShelf(local: local ?? [], world: world ?? [], language: language)
        news.failed = news.stations.isEmpty
        news.loadedAt = Date()
        news.context = context
    }

    /// A genre's stations: the listener's country first (searched by the
    /// genre's main tag), then everywhere. Nil when the directory can't be
    /// reached.
    func genre(_ genre: RadioCatalog.Genre, force: Bool = false) async -> GenreResult? {
        if !force, let cached = genreCache[genre.id], -cached.at.timeIntervalSinceNow < Self.freshFor {
            return cached.result
        }
        let country = Self.homeCountry
        async let localFound = Self.localTagged(Array(genre.tags.prefix(1)), countryCode: country, limit: 30)
        async let worldFound = Self.tagged(genre.tags, limit: 60)
        let (local, world) = await (localFound, worldFound)
        guard local != nil || world != nil else { return nil }
        let localShelf = RadioCatalog.genreShelf(local ?? [], total: 10)
        let worldShelf = RadioCatalog.genreShelf(world ?? [], total: 60)
        let result = GenreResult(local: localShelf,
                                 world: RadioCatalog.withoutRepeats(of: localShelf, in: worldShelf))
        genreCache[genre.id] = (result, Date())
        return result
    }

    // MARK: Directory helpers

    /// Several tag searches at once; nil when none got through.
    nonisolated private static func tagged(
        _ tags: [String], countryCode: String? = nil, language: String? = nil, limit: Int = 30
    ) async -> [RadioStationInfo]? {
        await withTaskGroup(of: [DirectoryStation]?.self) { group in
            for tag in tags {
                group.addTask {
                    try? await RadioDirectory.tagged(tag, countryCode: countryCode, language: language, limit: limit)
                }
            }
            var stations: [RadioStationInfo] = []
            var reached = false
            for await found in group {
                guard let found else { continue }
                reached = true
                stations += found.map(\.info)
            }
            return reached ? stations : nil
        }
    }

    /// Tag searches in the listener's country; none without a country.
    nonisolated private static func localTagged(
        _ tags: [String], countryCode: String?, limit: Int = 30
    ) async -> [RadioStationInfo]? {
        guard let countryCode, !countryCode.isEmpty else { return [] }
        return await tagged(tags, countryCode: countryCode, limit: limit)
    }
}
#endif
