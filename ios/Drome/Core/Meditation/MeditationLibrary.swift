import Foundation

/// Finds meditations on the Navidrome server, the same two ways as books:
/// 1. **A separate library** named like "Meditation", "Mindfulness",
///    "Sleep" or "Relaxation" (recommended — it stays out of your music).
/// 2. **A genre** such as "Meditation" or "Sleep" in the music library.
///
/// Each album is a pack; its tracks become sessions (see `MeditationPairing`).
@MainActor
final class MeditationLibrary: ObservableObject {
    enum Source: Equatable {
        case unknown
        case library(name: String)
        case genre(name: String)
        case none
    }

    @Published private(set) var packs: [MeditationPack] = []
    /// Sessions per pack ID, filled in the background after the pack list.
    @Published private(set) var sessionsByPack: [String: [MeditationSession]] = [:]
    @Published private(set) var source: Source = .unknown
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastError: String?
    /// Bumped when progress or stats change so views redraw.
    @Published private(set) var revision = 0

    let store: MeditationStore
    private let client: SubsonicClient
    private let scopeKey: String
    private var lastRefresh: Date?
    private var sessionsTask: Task<Void, Never>?

    static let genreWords = ["meditat", "mindful", "sleep", "relax", "breath", "yoga nidra", "hypno", "guided"]

    init(client: SubsonicClient, serverKey: String) {
        self.client = client
        store = MeditationStore(serverKey: serverKey)
        scopeKey = AudiobookLibrary.scopeDefaultsKey(serverKey: serverKey)
        packs = store.cachedPacks
        sessionsByPack = store.cachedSessions
        publishToCatalog()
    }

    /// Meditations live on the Listen tab only: keep them out of Home,
    /// mixes, shuffle, radio and music search.
    private func publishToCatalog() {
        NonMusicCatalog.shared.replace(.meditation, with: packs.map {
            NonMusicCatalog.Entry(albumID: $0.id, artist: $0.teacher)
        })
    }

    // MARK: Listing

    func refreshIfNeeded() {
        if let lastRefresh, Date().timeIntervalSince(lastRefresh) < 300, source != .unknown { return }
        Task { await refresh() }
    }

    /// Asked for while a refresh was running (e.g. the server address just
    /// switched): run once more when it finishes.
    private var refreshAgain = false

    func refresh() async {
        guard !isRefreshing else {
            refreshAgain = true
            return
        }
        isRefreshing = true
        defer {
            isRefreshing = false
            if refreshAgain {
                refreshAgain = false
                Task { await refresh() }
            }
        }
        do {
            let found = try await discoverPacks()
            packs = found.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            store.cachePacks(packs)
            publishToCatalog()
            let ids = Set(packs.map(\.id))
            sessionsByPack = sessionsByPack.filter { ids.contains($0.key) }
            lastError = nil
            lastRefresh = Date()
            loadAllSessions()
        } catch {
            lastError = error.localizedDescription
            DromeDiagnostics.log("meditation refresh failed: \(error.localizedDescription)")
        }
    }

    private func discoverPacks() async throws -> [MeditationPack] {
        // Unreachable server: throw so the saved packs stay (an empty lookup
        // would read as "no meditations" and wipe them).
        let folders: [MusicFolder]
        do {
            folders = try await client.musicFolders()
        } catch where SubsonicClient.isUnreachable(error) {
            throw error
        } catch {
            folders = []
        }
        applyMusicScope(folders: folders)
        if let folder = folders.first(where: \.looksLikeMeditation) {
            source = .library(name: folder.name)
            var all: [Album] = []
            var offset = 0
            while offset < 5000 {
                let page = try await client.albums(inFolder: folder.id, size: 200, offset: offset)
                all += page
                if page.count < 200 { break }
                offset += 200
            }
            return all.map(MeditationPack.init(album:))
        }

        let genres: [Genre]
        do {
            genres = try await client.genres()
        } catch where SubsonicClient.isUnreachable(error) {
            throw error
        } catch {
            genres = []
        }
        let matching = genres.map(\.value).filter { name in
            let lower = name.lowercased()
            return Self.genreWords.contains { lower.contains($0) }
        }
        guard !matching.isEmpty else {
            source = .none
            return []
        }
        source = .genre(name: matching[0])
        var seen = Set<String>()
        var all: [MeditationPack] = []
        for genre in matching {
            let albums = try await client.albumList(type: .byGenre, size: 500, genre: genre, includeListen: true)
            for album in albums where seen.insert(album.id).inserted {
                all.append(MeditationPack(album: album))
            }
        }
        return all
    }

    /// Same rule as AudiobookLibrary: keep music calls out of the other libraries.
    private func applyMusicScope(folders: [MusicFolder]) {
        AudiobookLibrary.applyMusicScope(folders: folders, client: client, defaultsKey: scopeKey)
    }

    // MARK: Sessions

    func sessions(for pack: MeditationPack) async throws -> [MeditationSession] {
        if let cached = sessionsByPack[pack.id], !cached.isEmpty { return cached }
        return try await loadSessions(for: pack)
    }

    @discardableResult
    func loadSessions(for pack: MeditationPack) async throws -> [MeditationSession] {
        let album = try await client.album(id: pack.id)
        let sessions = MeditationSession.sessions(for: pack, songs: album.song ?? [])
        sessionsByPack[pack.id] = sessions
        store.cacheSessions(sessionsByPack)
        return sessions
    }

    /// Fill every pack's sessions so search and the rails can see them.
    private func loadAllSessions() {
        sessionsTask?.cancel()
        let missing = packs.filter { sessionsByPack[$0.id] == nil }
        guard !missing.isEmpty else { return }
        sessionsTask = Task { [weak self] in
            for chunk in stride(from: 0, to: missing.count, by: 4).map({ Array(missing[$0..<min($0 + 4, missing.count)]) }) {
                guard !Task.isCancelled else { return }
                await withTaskGroup(of: Void.self) { group in
                    for pack in chunk {
                        group.addTask { @MainActor [weak self] in
                            _ = try? await self?.loadSessions(for: pack)
                        }
                    }
                }
            }
        }
    }

    var allSessions: [MeditationSession] {
        packs.flatMap { sessionsByPack[$0.id] ?? [] }
    }

    func pack(id: String) -> MeditationPack? {
        packs.first { $0.id == id }
    }

    // MARK: Artwork

    /// How many tracks a pack tile tries when the album has no cover.
    static let trackArtTries = 3

    /// Covers to try for a pack, best first: the album's, then the first
    /// few tracks' own art.
    func artCandidates(for pack: MeditationPack) -> [String] {
        let tracks = (sessionsByPack[pack.id] ?? []).flatMap { [$0.voice?.coverArt, $0.background?.coverArt] }
        return Self.uniqueCovers([pack.coverArt] + Array(Self.uniqueCovers(tracks).prefix(Self.trackArtTries)))
    }

    /// Covers to try for a session, best first: its own track's art, then
    /// the album's.
    func artCandidates(for session: MeditationSession) -> [String] {
        Self.uniqueCovers([session.voice?.coverArt, session.background?.coverArt,
                           session.coverArt, pack(id: session.packID)?.coverArt])
    }

    nonisolated static func uniqueCovers(_ ids: [String?]) -> [String] {
        var seen = Set<String>()
        return ids.compactMap { id in
            guard let id = id?.trimmingCharacters(in: .whitespaces), !id.isEmpty,
                  seen.insert(id).inserted else { return nil }
            return id
        }
    }

    // MARK: Search

    struct SearchResults {
        var packs: [MeditationPack]
        var sessions: [MeditationSession]
        var isEmpty: Bool { packs.isEmpty && sessions.isEmpty }
    }

    /// Every word must appear in the title, pack, teacher or genre.
    func search(_ query: String) -> SearchResults {
        let words = query.lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map { String($0).folding(options: .diacriticInsensitive, locale: nil) }
        guard !words.isEmpty else { return SearchResults(packs: [], sessions: []) }
        func matches(_ fields: [String?]) -> Bool {
            let haystack = fields.compactMap { $0 }.joined(separator: " ")
                .lowercased().folding(options: .diacriticInsensitive, locale: nil)
            return words.allSatisfy { haystack.contains($0) }
        }
        // A bare "sleep" also finds sleep packs that don't say it in the title.
        let sleepOnly = words == ["sleep"]
        let packHits = packs.filter {
            matches([$0.title, $0.teacher, $0.genre]) || (sleepOnly && $0.isSleep)
        }
        let packIDs = Set(packHits.map(\.id))
        let sessionHits = allSessions.filter { session in
            if matches([session.title]) { return true }
            // A pack that matched already shows; don't list all its sessions.
            if packIDs.contains(session.packID) { return false }
            return matches([session.title, session.packTitle, session.teacher, session.genre])
                || (sleepOnly && session.isSleep)
        }
        return SearchResults(packs: packHits, sessions: Array(sessionHits.prefix(80)))
    }

    // MARK: Progress & stats

    /// For a session with several lengths, the most recently played one's.
    func progress(for session: MeditationSession) -> MeditationProgress? {
        _ = revision
        return session.allLengths
            .compactMap { store.progress(for: $0.id) }
            .max { $0.updatedAt < $1.updatedAt }
    }

    func isFinished(_ session: MeditationSession) -> Bool {
        _ = revision
        return session.allLengths.contains { store.progress(for: $0.id)?.finished == true }
    }

    /// Which length to start when a multi-length row is tapped: one you're
    /// partway through, else the length you picked last time, else the shortest.
    func preferredLength(of session: MeditationSession) -> MeditationSession {
        let lengths = session.allLengths
        guard lengths.count > 1 else { return session }
        let started = lengths
            .compactMap { length in store.progress(for: length.id).map { (length, $0) } }
            .filter { !$0.1.finished && $0.1.position > 30 }
            .max { $0.1.updatedAt < $1.1.updatedAt }
        if let started { return started.0 }
        if let key = session.groupKey,
           let picked = UserDefaults.standard.string(forKey: "meditation.length." + key),
           let match = lengths.first(where: { $0.id == picked }) {
            return match
        }
        return lengths[0]
    }

    func rememberLength(_ session: MeditationSession) {
        guard let key = session.groupKey else { return }
        UserDefaults.standard.set(session.id, forKey: "meditation.length." + key)
    }

    /// Started but not finished, most recent first.
    var continueSessions: [MeditationSession] {
        _ = revision
        // Index every length, but list each session once.
        let byID = Dictionary(
            allSessions.flatMap { session in session.allLengths.map { ($0.id, session) } },
            uniquingKeysWith: { a, _ in a })
        var seen = Set<String>()
        return store.progress
            .filter { !$0.value.finished && $0.value.position > 30 }
            .sorted { $0.value.updatedAt > $1.value.updatedAt }
            .compactMap { byID[$0.key] }
            .filter { seen.insert($0.id).inserted }
    }

    var stats: MeditationStats {
        _ = revision
        return store.stats
    }

    func noteChanged() {
        revision &+= 1
    }

    func resetProgress(_ session: MeditationSession) {
        for length in session.allLengths { store.clearProgress(for: length.id) }
        revision &+= 1
    }
}
