// Listen ▸ Concerts' store: which artists to follow, where their shows come
// from (the companion server's Ticketmaster key, else a key pasted on this
// phone, else MusicBrainz), a 12-hour cache on disk, and the cards a month
// at a time. Reading the services' JSON, matching artists and folding
// duplicates live in ConcertMatching.swift, which
// ios/scripts/run-concerts-tests.sh checks.
//
// The tvOS app compiles this folder too and has no Concerts page.
#if os(iOS) || os(macOS)
import Combine
import CryptoKit
import Foundation

/// Where a near-me search is centred: the listener's approximate place
/// rounded to a tenth of a degree (about seven miles). That's the cache
/// files' grid, and all a 150-mile search needs to know.
struct ConcertSpot: Equatable, Sendable {
    var latitude: Double
    var longitude: Double

    init(_ place: ApproxLocation.Place) {
        latitude = (place.latitude * 10).rounded() / 10
        longitude = (place.longitude * 10).rounded() / 10
    }
}

/// What Ticketmaster made of a pasted key.
enum ConcertKeyCheck: Equatable, Sendable {
    case works
    case rejected
    /// Couldn't ask (offline, Ticketmaster down).
    case unreachable
}

@MainActor
final class ConcertFinder: ObservableObject {
    static let shared = ConcertFinder()

    enum Scope: String {
        case nearMe
        case anywhere
    }

    /// Who answered.
    enum Source: Equatable {
        /// Ticketmaster through the companion server's key.
        case companion
        /// Ticketmaster with the key pasted in Settings.
        case ticketmaster
        /// MusicBrainz: no key, but mostly festivals and big tours.
        case musicBrainz
    }

    struct Progress: Equatable {
        var checked: Int
        var total: Int
    }

    /// Miles around the listener that count as near.
    nonisolated static let radiusMiles = 150
    /// The most played artists followed, plus starred ones up to `maxArtists`.
    static let topPlayed = 25
    static let maxArtists = 30

    // MARK: State for the page

    /// The artists followed, best first.
    @Published private(set) var artists: [FavoriteArtist] = []
    @Published private(set) var months: [ConcertListing.Month] = []
    @Published private(set) var showCount = 0
    /// Shows too far away for near me (MusicBrainz searches the whole world).
    @Published private(set) var elsewhere = 0
    @Published private(set) var source: Source?
    @Published private(set) var progress: Progress?
    @Published private(set) var isLoading = false
    /// This login has had an answer or a failure, so the page can tell
    /// "nothing yet" from "nothing".
    @Published private(set) var hasLoaded = false
    /// When the longest-unchecked artist on the list was last checked.
    @Published private(set) var updatedAt: Date?
    /// A note for the bottom of the list (some artists couldn't be checked).
    @Published private(set) var problem: String?
    /// Nothing could be checked and nothing was cached.
    @Published private(set) var couldNotCheck = false
    /// Where the list was searched around; nil when it's from anywhere.
    @Published private(set) var searchedNear: ApproxLocation.Place?
    /// The listener's choice. Near me only applies once location is allowed.
    @Published private(set) var scope: Scope
    /// A Ticketmaster key is saved on this phone.
    @Published private(set) var hasDeviceKey = false
    /// Ticketmaster refused the key pasted in Settings.
    @Published private(set) var keyRejected = false
    /// Whether the companion server has a Ticketmaster key; nil until asked
    /// (or without a companion).
    @Published private(set) var companionHasKey: Bool?

    // MARK: Private state

    private var userKey: String?
    private weak var lastSession: AppSession?
    private var loadTask: Task<Void, Never>?
    private var lastRunAt: Date?
    /// Scope and location permission of the last load started, so a
    /// permission change that's already been acted on doesn't load twice.
    private var lastPlan: String?
    private var needsReload = false
    private var artistByKey: [String: FavoriteArtist] = [:]
    private var lastTicketmasterCall: Date?
    private var lastMusicBrainzCall: Date?
    /// Cache files read this launch, by file name (the newest copy: writes
    /// land on disk a moment later).
    private var files: [String: ConcertCacheFile] = [:]
    private var places: [String: MusicBrainzEvents.Place]?
    private var writeChain: Task<Void, Never>?
    private var swept = false

    /// What one load is looking for.
    private struct Run {
        let names: [String]
        let spot: ConcertSpot?
        let maxAge: TimeInterval
    }

    /// Coming back to the page sooner than this shows what's there.
    private static let revisitAfter: TimeInterval = 15 * 60
    /// Pull to refresh re-checks artists last checked longer ago than this.
    private static let refreshAge: TimeInterval = 10 * 60
    /// The followed artists are re-ranked this often.
    private static let artistsTTL: TimeInterval = 6 * 60 * 60
    /// A companion that said it has no key is asked again after this long.
    private static let companionRecheck: TimeInterval = 6 * 60 * 60
    /// Venues looked up per load (one MusicBrainz request each).
    private static let placeLookupsPerLoad = 30
    /// The near-me search is centred on a rounded spot: a venue just past
    /// 150 miles from the listener can be inside it.
    private static let radiusSlack = 10.0

    private init() {
        scope = Self.storedScope ?? .nearMe
    }

    // MARK: Asking

    /// The page appeared: paint what's cached, then check what's stale.
    func load(_ session: AppSession) async {
        switchUser(session)
        if let running = loadTask, !running.isCancelled {
            await running.value
            return
        }
        if !needsReload, let lastRunAt, Date().timeIntervalSince(lastRunAt) < Self.revisitAfter { return }
        await start(session, maxAge: ConcertCacheKey.maxAge, rerank: false)
    }

    /// Pull to refresh: re-rank the artists and re-check anyone not checked
    /// in the last few minutes.
    func refresh(_ session: AppSession) async {
        switchUser(session)
        await start(session, maxAge: Self.refreshAge, rerank: true)
    }

    func setScope(_ newScope: Scope, session: AppSession) async {
        switchUser(session)
        Self.storedScope = newScope
        guard newScope != scope else { return }
        scope = newScope
        clearList()
        await start(session, maxAge: ConcertCacheKey.maxAge, rerank: false)
    }

    /// "Show concerts near me": the system prompt the first time, then near
    /// me. False when location stays off.
    func useLocation(_ session: AppSession) async -> Bool {
        guard await ApproxLocation.shared.requestAccess() else { return false }
        switchUser(session)
        Self.storedScope = .nearMe
        if scope == .nearMe, plan() == lastPlan, let running = loadTask, !running.isCancelled {
            // The permission change already started the near-me load.
            await running.value
            return true
        }
        scope = .nearMe
        clearList()
        await start(session, maxAge: ConcertCacheKey.maxAge, rerank: false)
        return true
    }

    /// Location was allowed or turned off (here or in the Settings app).
    func locationChanged(_ session: AppSession) async {
        guard lastRunAt != nil || loadTask != nil, plan() != lastPlan else { return }
        switchUser(session)
        clearList()
        await start(session, maxAge: ConcertCacheKey.maxAge, rerank: false)
    }

    /// A Ticketmaster key was saved or removed in Settings: look again, so
    /// the page behind the Settings sheet is right when it closes.
    func keyChanged() {
        keyRejected = false
        hasDeviceKey = Self.deviceKey != nil
        needsReload = true
        guard let session = lastSession, lastRunAt != nil || loadTask != nil else { return }
        Task { await start(session, maxAge: ConcertCacheKey.maxAge, rerank: false) }
    }

    /// The followed artist for a card's photo and link.
    func artist(named name: String) -> FavoriteArtist {
        artistByKey[ConcertCacheKey.artistKey(name)]
            ?? FavoriteArtist(id: "", name: name, plays: 0, photoChecked: true)
    }

    // MARK: Ticketmaster key (Settings)

    nonisolated static let keychainKey = "concerts.ticketmaster.apiKey"

    static var deviceKey: String? {
        guard let key = Keychain.get(keychainKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty
        else { return nil }
        return key
    }

    static func saveKey(_ key: String) {
        Keychain.set(key, for: keychainKey)
        UserDefaults.standard.removeObject(forKey: rejectedKeyDefaults)
    }

    static func removeKey() {
        Keychain.delete(keychainKey)
        UserDefaults.standard.removeObject(forKey: rejectedKeyDefaults)
    }

    /// One small search, to tell a working key from a mistyped one.
    func check(key: String) async -> ConcertKeyCheck {
        do {
            try await waitTurn(ticketmaster: true)
        } catch {
            return .unreachable
        }
        return await ConcertFetch.checkKey(key)
    }

    // MARK: Loading

    private func plan() -> String {
        "\(scope.rawValue)|\(ApproxLocation.shared.isAllowed)"
    }

    /// One load at a time: a new one cancels the last and waits for it to
    /// wind down, so the services' request pacing holds across both.
    private func start(_ session: AppSession, maxAge: TimeInterval, rerank: Bool) async {
        lastPlan = plan()
        // Up front, so a list just cleared shows as loading, not as empty.
        isLoading = true
        let previous = loadTask
        previous?.cancel()
        let task = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            await self.run(session, maxAge: maxAge, rerank: rerank)
        }
        loadTask = task
        await task.value
        if loadTask == task { loadTask = nil }
    }

    private func switchUser(_ session: AppSession) {
        lastSession = session
        let key = session.account.userKey
        guard userKey != key else { return }
        loadTask?.cancel()
        userKey = key
        lastRunAt = nil
        lastPlan = nil
        hasLoaded = false
        companionHasKey = nil
        clearList()
        setArtists(Self.savedArtists(userKey: key)?.artists ?? [])
    }

    private func clearList() {
        months = []
        showCount = 0
        elsewhere = 0
        source = nil
        updatedAt = nil
        problem = nil
        couldNotCheck = false
        searchedNear = nil
    }

    private func run(_ session: AppSession, maxAge: TimeInterval, rerank: Bool) async {
        let userKey = session.account.userKey
        guard self.userKey == userKey else { return }
        isLoading = true
        progress = nil
        problem = nil
        couldNotCheck = false
        defer {
            // A cancelled load is followed by another: leave the spinner up.
            if !Task.isCancelled, self.userKey == userKey {
                isLoading = false
                progress = nil
                hasLoaded = true
                lastRunAt = Date()
                needsReload = false
            }
        }
        sweepOnce()

        let (followed, reachedServer) = await followedArtists(session, rerank: rerank)
        guard !Task.isCancelled, self.userKey == userKey else { return }
        setArtists(followed)
        guard !followed.isEmpty else {
            clearList()
            couldNotCheck = !reachedServer
            DromeDiagnostics.logNetwork("concerts: no artists to follow\(reachedServer ? "" : " (server unreachable)")")
            return
        }
        let spot = await searchSpot()
        guard !Task.isCancelled, self.userKey == userKey else { return }
        let run = Run(names: followed.map(\.name), spot: spot, maxAge: maxAge)
        let deviceKey = Self.deviceKey
        hasDeviceKey = deviceKey != nil

        if await fromCompanion(session, run) { return }
        guard !Task.isCancelled, self.userKey == userKey else { return }
        if let deviceKey, await fromTicketmaster(run, key: deviceKey) { return }
        guard !Task.isCancelled, self.userKey == userKey else { return }
        await fromMusicBrainz(run)
    }

    private func searchSpot() async -> ConcertSpot? {
        let location = ApproxLocation.shared
        guard scope == .nearMe, location.isAllowed else {
            searchedNear = nil
            return nil
        }
        let found = await location.place()
        guard !Task.isCancelled else { return nil }
        guard let place = found else {
            searchedNear = nil
            problem = "Couldn't tell where you are, so these are from anywhere."
            return nil
        }
        searchedNear = place
        return ConcertSpot(place)
    }

    // MARK: Sources

    /// Ticketmaster through the companion's key. False when there's no
    /// companion, it has no key, or it can't be reached and nothing is cached.
    private func fromCompanion(_ session: AppSession, _ run: Run) async -> Bool {
        guard let wishlist = session.wishlist, let base = session.account.wishlistURL?.absoluteString else {
            companionHasKey = nil
            return false
        }
        if Self.companionLacksKey(base) {
            companionHasKey = false
            return false
        }
        let name = ConcertCacheKey.fileName(
            source: "companion", latitude: run.spot?.latitude, longitude: run.spot?.longitude)
        var file = await cacheFile(name)
        guard !Task.isCancelled else { return true }
        let stale = file.stale(run.names, now: Date(), maxAge: run.maxAge)
        if file.hasAny(run.names) || stale.isEmpty {
            publish(file.concerts(for: run.names), source: .companion, run, checkedAt: file.checkedAt(run.names))
        }
        guard !stale.isEmpty else { return true }

        progress = Progress(checked: 0, total: stale.count)
        let answer = await ConcertFetch.companion(
            wishlist, artists: stale, spot: run.spot, radius: Self.radiusMiles)
        switch answer {
        case .page(let page) where page.enabled:
            let now = Date()
            for artist in page.checked {
                file.store(page.concerts, for: artist, at: now)
            }
            // Kept even when this load was replaced: the answer is good.
            save(file, as: name)
            guard !Task.isCancelled else { return true }
            companionHasKey = true
            Self.setCompanionLacksKey(base, false)
            publish(file.concerts(for: run.names), source: .companion, run, checkedAt: file.checkedAt(run.names))
            if !page.failed.isEmpty {
                problem = Self.partialFailure(page.failed.count)
            }
            DromeDiagnostics.logNetwork(
                "concerts: companion checked \(page.checked.count), failed \(page.failed.count), \(page.concerts.count) shows")
            return true
        case .page, .unsupported:
            // No key there (or a server from before concerts): this phone's
            // key or MusicBrainz, and ask the server again in a few hours.
            companionHasKey = false
            Self.setCompanionLacksKey(base, true)
            DromeDiagnostics.logNetwork("concerts: companion has no Ticketmaster key")
            return false
        case .failed(let message):
            guard !Task.isCancelled else { return true }
            DromeDiagnostics.logNetwork("concerts: companion failed (\(message))")
            guard file.hasAny(run.names) else {
                problem = "Couldn't reach your companion server."
                return false
            }
            problem = "Couldn't reach your companion server, so this list may be out of date."
            return true
        }
    }

    /// Ticketmaster with the key pasted in Settings, one artist at a time.
    private func fromTicketmaster(_ run: Run, key: String) async -> Bool {
        if Self.isRejected(key) {
            keyRejected = true
            return false
        }
        keyRejected = false
        let name = ConcertCacheKey.fileName(
            source: "tm", latitude: run.spot?.latitude, longitude: run.spot?.longitude)
        var file = await cacheFile(name)
        guard !Task.isCancelled else { return true }
        let stale = file.stale(run.names, now: Date(), maxAge: run.maxAge)
        if file.hasAny(run.names) || stale.isEmpty {
            publish(file.concerts(for: run.names), source: .ticketmaster, run, checkedAt: file.checkedAt(run.names))
        }
        guard !stale.isEmpty else { return true }

        // Anywhere means the whole world: room for more of a long tour.
        let size = run.spot == nil ? 50 : TicketmasterEvents.pageSize
        var checked = 0
        var failed = 0
        progress = Progress(checked: 0, total: stale.count)
        for artist in stale {
            if Task.isCancelled { break }
            var answer = await askTicketmaster(key: key, artist: artist, spot: run.spot, size: size)
            if case .busy = answer, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                answer = await askTicketmaster(key: key, artist: artist, spot: run.spot, size: size)
            }
            switch answer {
            case .found(let concerts):
                file.store(concerts, for: artist, at: Date())
                checked += 1
            case .rejected:
                Self.markRejected(key)
                keyRejected = true
                DromeDiagnostics.logNetwork("concerts: Ticketmaster rejected the key")
                return false
            case .busy, .failed:
                failed += 1
            }
            if Task.isCancelled { break }
            progress = Progress(checked: checked + failed, total: stale.count)
            publish(file.concerts(for: run.names), source: .ticketmaster, run, checkedAt: file.checkedAt(run.names))
            // Nothing's getting through (offline?): stop asking.
            if checked == 0 && failed >= 3 { break }
        }
        save(file, as: name)
        if Task.isCancelled { return true }
        let missed = stale.count - checked
        DromeDiagnostics.logNetwork("concerts: Ticketmaster checked \(checked) of \(stale.count)")
        if checked == 0 && !file.hasAny(run.names) { return false }
        if missed > 0 { problem = Self.partialFailure(missed) }
        return true
    }

    /// MusicBrainz: no key, one request a second, then each venue looked up
    /// once for its town and coordinates.
    private func fromMusicBrainz(_ run: Run) async {
        let name = ConcertCacheKey.fileName(source: "mb", latitude: nil, longitude: nil)
        var file = await cacheFile(name)
        if places == nil {
            places = await Task.detached(priority: .utility) {
                ConcertDisk.read([String: MusicBrainzEvents.Place].self, ConcertDisk.placesFile) ?? [:]
            }.value
        }
        guard !Task.isCancelled else { return }
        let stale = file.stale(run.names, now: Date(), maxAge: run.maxAge)
        publishMusicBrainz(file, run)

        let today = ConcertDates.today()
        var checked = 0
        var failed = 0
        if !stale.isEmpty { progress = Progress(checked: 0, total: stale.count) }
        for artist in stale {
            if Task.isCancelled { break }
            var answer = await askMusicBrainz(artist: artist, from: today)
            if case .busy = answer, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                answer = await askMusicBrainz(artist: artist, from: today)
            }
            switch answer {
            case .found(let concerts):
                file.store(concerts, for: artist, at: Date())
                checked += 1
            case .rejected, .busy, .failed:
                failed += 1
            }
            if Task.isCancelled { break }
            progress = Progress(checked: checked + failed, total: stale.count)
            publishMusicBrainz(file, run)
            if checked == 0 && failed >= 3 { break }
        }
        if !stale.isEmpty { save(file, as: name) }
        guard !Task.isCancelled else { return }

        await lookUpPlaces(file, run, today: today)
        guard !Task.isCancelled else { return }
        publishMusicBrainz(file, run)
        let missed = stale.count - checked
        if !stale.isEmpty {
            DromeDiagnostics.logNetwork("concerts: MusicBrainz checked \(checked) of \(stale.count)")
        }
        if checked == 0 && missed > 0 && !file.hasAny(run.names) {
            couldNotCheck = true
        } else if missed > 0 {
            problem = Self.partialFailure(missed)
        }
    }

    /// Venues of upcoming shows that haven't been looked up, soonest first.
    private func lookUpPlaces(_ file: ConcertCacheFile, _ run: Run, today: String) async {
        var known = places ?? [:]
        var seen = Set<String>()
        let wanted = file.concerts(for: run.names)
            .filter { ($0.endDay ?? $0.day) >= today }
            .sorted { $0.day < $1.day }
            .compactMap(\.placeID)
            .filter { known[$0] == nil && seen.insert($0).inserted }
            .prefix(Self.placeLookupsPerLoad)
        guard !wanted.isEmpty else { return }
        progress = nil
        var added = 0
        for id in wanted {
            if Task.isCancelled { break }
            do {
                try await waitTurn(ticketmaster: false)
            } catch {
                break
            }
            switch await ConcertFetch.musicBrainzPlace(id: id) {
            case .found(let place):
                known[id] = place
            case .gone:
                // Merged or deleted: remember, so it isn't asked again.
                known[id] = MusicBrainzEvents.Place()
            case .failed:
                continue
            }
            added += 1
            places = known
            if added % 4 == 0 { publishMusicBrainz(file, run) }
        }
        places = known
        if added > 0, let data = try? JSONEncoder().encode(known) {
            persist(data, as: ConcertDisk.placesFile)
        }
    }

    private func askTicketmaster(key: String, artist: String, spot: ConcertSpot?, size: Int) async -> ConcertFetch.Answer {
        do {
            try await waitTurn(ticketmaster: true)
        } catch {
            return .failed("cancelled")
        }
        return await ConcertFetch.ticketmaster(
            key: key, artist: artist, spot: spot, radius: Self.radiusMiles, size: size)
    }

    private func askMusicBrainz(artist: String, from day: String) async -> ConcertFetch.Answer {
        do {
            try await waitTurn(ticketmaster: false)
        } catch {
            return .failed("cancelled")
        }
        return await ConcertFetch.musicBrainz(artist: artist, from: day)
    }

    /// Ticketmaster allows five requests a second; MusicBrainz asks for one.
    private func waitTurn(ticketmaster: Bool) async throws {
        let gap = ticketmaster ? TicketmasterEvents.minimumInterval : MusicBrainzEvents.minimumInterval
        if let last = ticketmaster ? lastTicketmasterCall : lastMusicBrainzCall {
            let wait = gap - Date().timeIntervalSince(last)
            if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        }
        if ticketmaster {
            lastTicketmasterCall = Date()
        } else {
            lastMusicBrainzCall = Date()
        }
    }

    // MARK: Publishing

    private func publishMusicBrainz(_ file: ConcertCacheFile, _ run: Run) {
        let concerts = MusicBrainzEvents.apply(places ?? [:], to: file.concerts(for: run.names))
        publish(concerts, source: .musicBrainz, run, checkedAt: file.checkedAt(run.names))
    }

    private func publish(_ concerts: [Concert], source: Source, _ run: Run, checkedAt: Date?) {
        // A replaced load (scope switched) mustn't paint its list over the new one.
        guard !Task.isCancelled else { return }
        let all = ConcertListing.shows(concerts, artistOrder: run.names, today: ConcertDates.today())
        var shown = all
        var further = 0
        if let spot = run.spot {
            // Ticketmaster already searched around the listener, so a show
            // without coordinates is near; MusicBrainz searched the world.
            let split = ConcertListing.near(
                all, latitude: spot.latitude, longitude: spot.longitude,
                miles: Double(Self.radiusMiles) + Self.radiusSlack,
                keepUnplaced: source != .musicBrainz)
            shown = split.near
            further = split.elsewhere
        }
        let grouped = ConcertListing.months(shown, currentYear: Calendar.current.component(.year, from: Date()))
        if grouped != months { months = grouped }
        showCount = shown.count
        elsewhere = further
        self.source = source
        updatedAt = checkedAt
    }

    private static func partialFailure(_ count: Int) -> String {
        count == 1
            ? "Couldn't check one of your artists this time."
            : "Couldn't check \(count) of your artists this time."
    }

    // MARK: Artists

    private func setArtists(_ list: [FavoriteArtist]) {
        if list != artists { artists = list }
        artistByKey = Dictionary(
            list.map { (ConcertCacheKey.artistKey($0.name), $0) },
            uniquingKeysWith: { first, _ in first })
    }

    /// The most played artists (Home's ranking: this phone's history and the
    /// server's play counts), then starred artists that aren't among them.
    /// `reachedServer` is false when the server couldn't be asked and there
    /// was no earlier list to fall back on.
    private func followedArtists(
        _ session: AppSession, rerank: Bool
    ) async -> (artists: [FavoriteArtist], reachedServer: Bool) {
        let userKey = session.account.userKey
        let listen = NonMusicCatalog.shared
        let saved = Self.savedArtists(userKey: userKey)
        let savedArtists = (saved?.artists ?? []).filter { !listen.isListenArtistName($0.name) }
        if !rerank, let saved, !savedArtists.isEmpty, Date().timeIntervalSince(saved.at) < Self.artistsTTL {
            return (savedArtists, true)
        }

        let db = session.database
        let client = session.client
        async let frequentFetch = Self.mostPlayedAlbums(client)
        async let starredFetch = Self.starredArtists(client)
        let local = await Task.detached(priority: .utility) {
            (try? db.playHistoryArtistAlbums(userKey: userKey)) ?? []
        }.value
        let frequent = await frequentFetch
        let starred = await starredFetch
        // Without the server's counts, this phone's plays alone would push
        // out what's played everywhere else: keep the last list (as Home does).
        if frequent == nil, !savedArtists.isEmpty {
            return (savedArtists, true)
        }
        let server = (frequent ?? []).map {
            FavoriteArtists.Plays(
                artistId: $0.artistId, artist: $0.artist, albumId: $0.id, album: $0.name,
                genre: $0.genre, cover: $0.coverArt, count: $0.playCount ?? 0)
        }
        var picked: [FavoriteArtist] = []
        var seenIDs = Set<String>()
        var seenNames = Set<String>()
        func add(_ artist: FavoriteArtist) {
            let key = ConcertCacheKey.artistKey(artist.name)
            guard !key.isEmpty, seenIDs.insert(artist.id).inserted, seenNames.insert(key).inserted else { return }
            picked.append(artist)
        }
        FavoriteArtists.rank(local: local, server: server, listen: listen, limit: Self.topPlayed).forEach(add)
        for artist in starred ?? [] where picked.count < Self.maxArtists {
            let name = artist.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !FavoriteArtists.isPlaceholder(name), !listen.isListenArtistName(name) else { continue }
            add(FavoriteArtist(
                id: artist.id, name: name, plays: 0,
                photo: artist.coverArt?.isEmpty == false ? artist.coverArt : nil, photoChecked: true))
        }
        let finished = await withPhotos(picked, known: savedArtists + artists, session: session)
        // A list ranked without the server's counts is for now only: the
        // next visit ranks again.
        if frequent != nil {
            Self.saveArtists(finished, userKey: userKey)
        }
        return (finished, frequent != nil || starred != nil || !local.isEmpty)
    }

    private static func mostPlayedAlbums(_ client: SubsonicClient) async -> [Album]? {
        try? await client.albumList(type: .frequent, size: 100, timeout: 12)
    }

    private static func starredArtists(_ client: SubsonicClient) async -> [Artist]? {
        await PlaybackResilience.withDeadline(seconds: 12) {
            try? await client.starred().artists
        } ?? nil
    }

    /// Each artist's photo id on the server: from what's already known, the
    /// phone's library index, else the server. Once asked, an artist without
    /// one gets a catalogue photo or their cover in `FavoriteArtistPhoto`.
    private func withPhotos(
        _ picked: [FavoriteArtist], known: [FavoriteArtist], session: AppSession
    ) async -> [FavoriteArtist] {
        var checked: [String: FavoriteArtist] = [:]
        for artist in known where artist.photoChecked {
            checked[artist.id] = artist
        }
        var out = picked.map { artist -> FavoriteArtist in
            guard !artist.photoChecked, let old = checked[artist.id] else { return artist }
            var artist = artist
            artist.photo = old.photo
            artist.photoChecked = true
            return artist
        }
        let wanted = out.filter { !$0.photoChecked }.map(\.id)
        guard !wanted.isEmpty else { return out }

        let library = session.library
        let serverKey = session.account.serverKey
        let client = session.client
        let found = await withTaskGroup(of: (String, String?)?.self) { group in
            for id in wanted {
                group.addTask {
                    if let indexed = try? library.artist(serverKey: serverKey, id: id) {
                        return (id, indexed.coverArt)
                    }
                    let fetched = await PlaybackResilience.withDeadline(seconds: 8) {
                        try? await client.artist(id: id, timeout: 8)
                    } ?? nil
                    // Their page then opens with its albums already drawn.
                    if let fetched { LibraryDetailCache.seed(artist: fetched) }
                    return fetched.map { (id, $0.coverArt) }
                }
            }
            var found: [String: String] = [:]
            for await answer in group {
                if let (id, photo) = answer, let photo, !photo.isEmpty { found[id] = photo }
            }
            return found
        }
        for index in out.indices where !out[index].photoChecked {
            out[index].photo = found[out[index].id]
            out[index].photoChecked = true
        }
        return out
    }

    private struct SavedArtists: Codable {
        var at: Date
        var artists: [FavoriteArtist]
    }

    private static func artistsDefaultsKey(_ userKey: String) -> String {
        "concerts.artists.v1.\(userKey)"
    }

    private static func savedArtists(userKey: String) -> SavedArtists? {
        guard let data = UserDefaults.standard.data(forKey: artistsDefaultsKey(userKey)) else { return nil }
        return try? JSONDecoder().decode(SavedArtists.self, from: data)
    }

    private static func saveArtists(_ artists: [FavoriteArtist], userKey: String) {
        guard let data = try? JSONEncoder().encode(SavedArtists(at: Date(), artists: artists)) else { return }
        UserDefaults.standard.set(data, forKey: artistsDefaultsKey(userKey))
    }

    // MARK: Cache files

    private func cacheFile(_ name: String) async -> ConcertCacheFile {
        if let file = files[name] { return file }
        let file = await Task.detached(priority: .utility) {
            ConcertDisk.read(ConcertCacheFile.self, name) ?? ConcertCacheFile()
        }.value
        // Another load may have filled it meanwhile; keep the newer copy.
        if let newer = files[name] { return newer }
        files[name] = file
        return file
    }

    private func save(_ file: ConcertCacheFile, as name: String) {
        files[name] = file
        guard let data = try? JSONEncoder().encode(file) else { return }
        persist(data, as: name)
    }

    /// Writes land in the order they were made, off the main thread.
    private func persist(_ data: Data, as name: String) {
        let previous = writeChain
        writeChain = Task.detached(priority: .utility) {
            await previous?.value
            ConcertDisk.write(data, name)
        }
    }

    private func sweepOnce() {
        guard !swept else { return }
        swept = true
        Task.detached(priority: .background) {
            ConcertDisk.sweep()
        }
    }

    // MARK: Remembered answers

    private static let scopeDefaults = "concerts.scope"
    private static let rejectedKeyDefaults = "concerts.rejectedKey.v1"
    private static let companionDefaults = "concerts.companionWithoutKey.v1"

    private static var storedScope: Scope? {
        get { UserDefaults.standard.string(forKey: scopeDefaults).flatMap(Scope.init(rawValue:)) }
        set { UserDefaults.standard.set(newValue?.rawValue, forKey: scopeDefaults) }
    }

    /// A digest, so the key itself only ever lives in the Keychain.
    private static func fingerprint(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func isRejected(_ key: String) -> Bool {
        UserDefaults.standard.string(forKey: rejectedKeyDefaults) == fingerprint(key)
    }

    private static func markRejected(_ key: String) {
        UserDefaults.standard.set(fingerprint(key), forKey: rejectedKeyDefaults)
    }

    private static func companionLacksKey(_ base: String) -> Bool {
        let marks = UserDefaults.standard.dictionary(forKey: companionDefaults) as? [String: Double] ?? [:]
        guard let at = marks[base] else { return false }
        return Date().timeIntervalSince1970 - at < companionRecheck
    }

    private static func setCompanionLacksKey(_ base: String, _ lacks: Bool) {
        var marks = UserDefaults.standard.dictionary(forKey: companionDefaults) as? [String: Double] ?? [:]
        let had = marks[base] != nil
        guard lacks || had else { return }
        marks[base] = lacks ? Date().timeIntervalSince1970 : nil
        UserDefaults.standard.set(marks, forKey: companionDefaults)
    }
}

// MARK: - Network

/// Requests and JSON parsing, off the main thread. Error text never
/// includes a URL, so a key in the query can't end up in the logs.
private enum ConcertFetch {
    enum Answer: Sendable {
        case found([Concert])
        /// Ticketmaster refused the key.
        case rejected
        /// Too many requests: slow down.
        case busy
        case failed(String)
    }

    enum PlaceAnswer: Sendable {
        case found(MusicBrainzEvents.Place)
        /// No such place any more.
        case gone
        case failed
    }

    enum CompanionAnswer: Sendable {
        case page(CompanionConcerts.Page)
        /// A companion from before concerts.
        case unsupported
        case failed(String)
    }

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 45
        config.urlCache = nil
        config.httpAdditionalHeaders = ["Accept": "application/json"]
        return URLSession(configuration: config)
    }()

    static func ticketmaster(key: String, artist: String, spot: ConcertSpot?, radius: Int, size: Int) async -> Answer {
        guard let url = TicketmasterEvents.url(
            apiKey: key, artist: artist, latitude: spot?.latitude, longitude: spot?.longitude,
            radiusMiles: radius, size: size)
        else { return .failed("bad request") }
        do {
            let (data, response) = try await session.data(from: url)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if TicketmasterEvents.rejectsKey(status: status) { return .rejected }
            if status == 429 { return .busy }
            guard (200..<300).contains(status) else { return .failed("HTTP \(status)") }
            return .found(try TicketmasterEvents.parse(data, artist: artist))
        } catch {
            return .failed(describe(error))
        }
    }

    static func checkKey(_ key: String) async -> ConcertKeyCheck {
        guard let url = ConcertURL.make(TicketmasterEvents.endpoint, [
            ("apikey", key), ("classificationName", "music"), ("size", "1"),
        ]) else { return .rejected }
        do {
            let (_, response) = try await session.data(from: url)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if TicketmasterEvents.rejectsKey(status: status) { return .rejected }
            return (200..<300).contains(status) ? .works : .unreachable
        } catch {
            return .unreachable
        }
    }

    static func musicBrainz(artist: String, from day: String) async -> Answer {
        guard let url = MusicBrainzEvents.searchURL(artist: artist, from: day) else { return .failed("bad request") }
        do {
            let (data, status) = try await musicBrainzGet(url)
            // MusicBrainz answers 503 when asked too often.
            if status == 503 || status == 429 { return .busy }
            guard (200..<300).contains(status) else { return .failed("HTTP \(status)") }
            return .found(try MusicBrainzEvents.parse(data, artist: artist))
        } catch {
            return .failed(describe(error))
        }
    }

    static func musicBrainzPlace(id: String) async -> PlaceAnswer {
        guard let url = MusicBrainzEvents.placeURL(id: id) else { return .gone }
        do {
            let (data, status) = try await musicBrainzGet(url)
            if status == 404 || status == 400 { return .gone }
            guard (200..<300).contains(status) else { return .failed }
            return .found(try MusicBrainzEvents.parsePlace(data))
        } catch {
            return .failed
        }
    }

    static func companion(
        _ client: DromeWishlistClient, artists: [String], spot: ConcertSpot?, radius: Int
    ) async -> CompanionAnswer {
        do {
            let data = try await client.concerts(
                artists: artists, latitude: spot?.latitude, longitude: spot?.longitude, radiusMiles: radius)
            return .page(try CompanionConcerts.parse(data))
        } catch is DromeWishlistClient.ConcertsUnsupported {
            return .unsupported
        } catch {
            return .failed(describe(error))
        }
    }

    private static func musicBrainzGet(_ url: URL) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        // MusicBrainz asks every app to say who it is.
        request.setValue(MusicBrainzEvents.userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private static func describe(_ error: Error) -> String {
        if let urlError = error as? URLError { return "URLError \(urlError.code.rawValue)" }
        if error is DecodingError { return "unreadable answer" }
        return error.localizedDescription
    }
}

// MARK: - Disk

/// Caches/Concerts: one file per source (and rounded place), plus the
/// MusicBrainz venues looked up so far.
private enum ConcertDisk {
    static let placesFile = "concerts-mb-places.json"

    static let directory: URL? = FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("Concerts", isDirectory: true)

    static func read<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
        guard let url = directory?.appendingPathComponent(name),
              let data = try? Data(contentsOf: url)
        else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    static func write(_ data: Data, _ name: String) {
        guard let directory else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: directory.appendingPathComponent(name), options: .atomic)
    }

    /// Places visited once and old formats: a week untouched and they go.
    /// Venues keep for two months; they rarely move.
    static func sweep() {
        guard let directory,
              let urls = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        let now = Date()
        for url in urls {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            let keep: TimeInterval = url.lastPathComponent == placesFile ? 60 * 24 * 60 * 60 : 7 * 24 * 60 * 60
            if now.timeIntervalSince(modified) > keep {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}
#endif
