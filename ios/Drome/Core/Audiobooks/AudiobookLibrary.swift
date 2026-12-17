import AVFoundation
import Foundation

/// Finds audiobooks on the Navidrome server and keeps resume points in sync.
///
/// Books are found one of two ways:
/// 1. **A separate Navidrome library** whose name says "Audiobooks" / "Books"
///    (Navidrome 0.58+). Recommended: music calls are then pinned to the music
///    library so books never leak into Home, shuffle or search.
/// 2. **A genre** such as "Audiobook" inside the normal music library.
@MainActor
final class AudiobookLibrary: ObservableObject {
    enum Source: Equatable {
        case unknown
        case library(name: String)
        case genre(name: String)
        case none
    }

    @Published private(set) var books: [Audiobook] = []
    @Published private(set) var source: Source = .unknown
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastError: String?
    /// Bumped when progress changes so shelves redraw.
    @Published private(set) var revision = 0

    let store: AudiobookStore
    /// Downloaded parts of a book (set by the session), so a saved book opens
    /// and plays without the server.
    var downloadedSongs: ((String) -> [Song])?
    /// Local file for a downloaded part (chapter markers without the network).
    var localFileURL: ((String) -> URL?)?
    private let client: SubsonicClient
    private let scopeDefaultsKey: String
    /// Shared with MeditationLibrary, which applies the same scope.
    static func scopeDefaultsKey(serverKey: String) -> String { "audiobooks.musicScope.\(serverKey)" }
    private var lastRefresh: Date?
    private var serverResumes: [String: (position: TimeInterval, date: Date)] = [:]

    init(client: SubsonicClient, serverKey: String) {
        self.client = client
        store = AudiobookStore(serverKey: serverKey)
        scopeDefaultsKey = "audiobooks.musicScope.\(serverKey)"
        books = store.cachedBooks
        // Apply last known music scope before Home fires its first requests.
        if let scope = UserDefaults.standard.string(forKey: scopeDefaultsKey), !scope.isEmpty {
            client.musicScopeFolderIDs = Self.decodeScope(scope)
        }
        publishToCatalog()
    }

    // MARK: Listing

    func refreshIfNeeded() {
        if let lastRefresh, Date().timeIntervalSince(lastRefresh) < 300, source != .unknown { return }
        Task { await refresh() }
    }

    /// See MeditationLibrary.refreshAgain.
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
            let found = try await discoverBooks()
            books = found.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            store.cacheBooks(books)
            publishToCatalog()
            lastError = nil
            lastRefresh = Date()
        } catch {
            lastError = error.localizedDescription
            DromeDiagnostics.log("audiobooks refresh failed: \(error.localizedDescription)")
        }
        await syncServerResumes()
    }

    private func discoverBooks() async throws -> [Audiobook] {
        #if DEBUG && os(iOS)
        if let book = ReadAlongUITestFixture.book {
            source = .genre(name: "Audiobook")
            return [book]
        }
        #endif
        // Unreachable server: throw so the saved shelf stays (see MeditationLibrary).
        let folders: [MusicFolder]
        do {
            folders = try await client.musicFolders()
        } catch where SubsonicClient.isUnreachable(error) {
            throw error
        } catch {
            folders = []
        }
        if let bookFolder = folders.first(where: { $0.looksLikeAudiobooks && !$0.looksLikeMeditation }) {
            source = .library(name: bookFolder.name)
            applyMusicScope(folders: folders, bookFolder: bookFolder)
            var all: [Album] = []
            var offset = 0
            while offset < 5000 {
                let page = try await client.albums(inFolder: bookFolder.id, size: 200, offset: offset)
                all += page
                if page.count < 200 { break }
                offset += 200
            }
            return all.map(Audiobook.init(album:))
        }

        applyMusicScope(folders: folders, bookFolder: nil)
        let genres: [Genre]
        do {
            genres = try await client.genres()
        } catch where SubsonicClient.isUnreachable(error) {
            throw error
        } catch {
            genres = []
        }
        let bookGenres = genres.map(\.value).filter(NonMusicCatalog.isBookGenre)
        guard !bookGenres.isEmpty else {
            source = .none
            return []
        }
        source = .genre(name: bookGenres[0])
        var seen = Set<String>()
        var all: [Audiobook] = []
        for genre in bookGenres {
            let albums = try await client.albumList(type: .byGenre, size: 500, genre: genre, includeListen: true)
            for album in albums where seen.insert(album.id).inserted {
                all.append(Audiobook(album: album))
            }
        }
        return all
    }

    /// Music plus book / meditation libraries: pin music calls to the music ones.
    private func applyMusicScope(folders: [MusicFolder], bookFolder: MusicFolder?) {
        Self.applyMusicScope(folders: folders, client: client, defaultsKey: scopeDefaultsKey)
    }

    /// Shared with MeditationLibrary. A failed folder lookup keeps the old scope.
    static func applyMusicScope(folders: [MusicFolder], client: SubsonicClient, defaultsKey: String) {
        guard !folders.isEmpty else { return }
        let scope = MusicFolder.musicScope(in: folders)
        if client.musicScopeFolderIDs != scope {
            client.musicScopeFolderIDs = scope
            DromeDiagnostics.log("music scope → \(scope.isEmpty ? "all libraries" : scope.joined(separator: ","))")
        }
        UserDefaults.standard.set(scope.joined(separator: ","), forKey: defaultsKey)
    }

    static func decodeScope(_ stored: String) -> [String] {
        stored.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Books stay out of music (Home, mixes, shuffle, search).
    private func publishToCatalog() {
        NonMusicCatalog.shared.replace(.audiobooks, with: books.map {
            NonMusicCatalog.Entry(albumID: $0.id, artist: $0.author)
        })
    }

    // MARK: Progress

    /// Best known resume point: whichever of local / server is newer.
    func resumePosition(for bookID: String) -> TimeInterval {
        let local = store.progress(for: bookID)
        if let server = serverResumes[bookID] {
            if let local, local.updatedAt >= server.date.addingTimeInterval(-5) {
                return local.finished ? 0 : local.position
            }
            return server.position
        }
        guard let local, !local.finished else { return 0 }
        return local.position
    }

    func progress(for book: Audiobook) -> AudiobookProgress? {
        let local = store.progress(for: book.id)
        if let server = serverResumes[book.id],
           local == nil || local!.updatedAt < server.date.addingTimeInterval(-5) {
            let total = local?.duration ?? TimeInterval(book.duration ?? 0)
            return AudiobookProgress(position: server.position, duration: total,
                                     updatedAt: server.date, finished: false)
        }
        return local
    }

    /// In-progress books, most recent first.
    var continueListening: [Audiobook] {
        _ = revision
        let byID = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return books
            .compactMap { book -> (Audiobook, Date)? in
                guard let progress = progress(for: book),
                      !progress.finished, progress.position > 30 else { return nil }
                return (byID[book.id] ?? book, progress.updatedAt)
            }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
    }

    var finishedBooks: Set<String> {
        _ = revision
        return Set(store.allProgress.filter(\.value.finished).keys)
    }

    func noteProgressChanged() {
        revision &+= 1
    }

    func markFinished(_ book: Audiobook, finished: Bool) {
        let total = TimeInterval(book.duration ?? 0)
        if finished {
            store.setProgress(
                AudiobookProgress(position: total, duration: total, updatedAt: Date(), finished: true),
                for: book.id, markPlayed: false)
        } else {
            store.clearProgress(for: book.id)
        }
        serverResumes[book.id] = nil
        revision &+= 1
        Task { [client] in
            // A finished (or reset) book shouldn't offer a resume point elsewhere.
            if let loaded = try? await client.album(id: book.id) {
                for song in loaded.song ?? [] {
                    try? await client.deleteBookmark(songID: song.id)
                }
            }
        }
    }

    /// Pull resume points saved by other devices.
    func syncServerResumes() async {
        guard let marks = try? await client.bookmarks() else { return }
        let bookIDs = Set(books.map(\.id))
        var next: [String: (TimeInterval, Date)] = [:]
        // Server positions are per file; convert to book time using durations
        // of earlier files (needs the track list → cheap estimate from track
        // order, refined when the book is opened).
        for mark in marks {
            guard let albumID = mark.entry.albumId, bookIDs.contains(albumID) else { continue }
            let date = mark.changedDate ?? .distantPast
            let bookTime = await bookTime(albumID: albumID, songID: mark.entry.id, offset: mark.positionSeconds)
            if let existing = next[albumID], existing.1 >= date { continue }
            next[albumID] = (bookTime, date)
        }
        serverResumes = next.mapValues { (position: $0.0, date: $0.1) }
        revision &+= 1
    }

    private var trackListCache: [String: [Song]] = [:]

    func songs(for bookID: String, timeout: TimeInterval? = nil) async throws -> [Song] {
        if let cached = trackListCache[bookID] { return cached }
        let album = try await client.album(id: bookID, timeout: timeout)
        let songs = Self.partOrder(album.song ?? [])
        trackListCache[bookID] = songs
        return songs
    }

    /// Disc, then track, then file path.
    static func partOrder(_ songs: [Song]) -> [Song] {
        songs.sorted { lhs, rhs in
            let ld = lhs.discNumber ?? 0, rd = rhs.discNumber ?? 0
            if ld != rd { return ld < rd }
            let lt = lhs.track ?? 0, rt = rhs.track ?? 0
            if lt != rt { return lt < rt }
            return (lhs.path ?? lhs.title).localizedStandardCompare(rhs.path ?? rhs.title) == .orderedAscending
        }
    }

    /// The parts to play: the downloaded copy when the whole book is on the
    /// phone (no server needed), else the server's list, falling back to
    /// whatever is downloaded when the server can't be reached.
    private func playableSongs(for book: Audiobook) async throws -> [Song] {
        let local = Self.partOrder(downloadedSongs?(book.id) ?? [])
        if let parts = book.partCount, parts > 0, local.count >= parts {
            return local
        }
        guard !local.isEmpty else { return try await songs(for: book.id) }
        do {
            // Don't sit on a long timeout when the saved parts can play now.
            return try await songs(for: book.id, timeout: 8)
        } catch {
            DromeDiagnostics.log("audiobook «\(book.title)» offline: \(local.count) saved parts")
            return local
        }
    }

    private func bookTime(albumID: String, songID: String, offset: TimeInterval) async -> TimeInterval {
        guard let songs = try? await songs(for: albumID) else { return offset }
        var start: TimeInterval = 0
        for song in songs {
            if song.id == songID { return start + offset }
            start += TimeInterval(song.duration ?? 0)
        }
        return offset
    }

    // MARK: Loading a book

    func load(_ book: Audiobook) async throws -> LoadedAudiobook {
        let songs = try await playableSongs(for: book)
        guard !songs.isEmpty else { throw AudiobookError.empty }
        // Cached markers are keyed by part number, so they only fit the full
        // part list (not an offline subset of it).
        let fullBook = book.partCount == nil || book.partCount == songs.count
        var embedded = fullBook ? (store.cachedChapters(for: book.id) ?? [:]) : [:]
        if embedded.isEmpty {
            embedded = await readEmbeddedChapters(songs: songs)
            if fullBook, !embedded.isEmpty { store.cacheChapters(embedded, for: book.id) }
        }
        var info = book
        if info.duration == nil || info.duration == 0 {
            info.duration = songs.reduce(0) { $0 + ($1.duration ?? 0) }
        }
        return LoadedAudiobook(book: info, songs: songs, embeddedChapters: embedded)
    }

    /// Chapter markers inside .m4b / .m4a files (or a single-file book).
    private func readEmbeddedChapters(songs: [Song]) async -> [Int: [AudiobookChapter]] {
        let candidates = songs.enumerated().filter { _, song in
            let suffix = (song.suffix ?? "").lowercased()
            return songs.count == 1 || suffix == "m4b" || suffix == "m4a" || suffix == "mp4"
        }
        guard !candidates.isEmpty, candidates.count <= 60 else { return [:] }
        var result: [Int: [AudiobookChapter]] = [:]
        for (index, song) in candidates {
            guard let url = localFileURL?(song.id)
                    ?? client.streamURL(songId: song.id, format: "raw", maxBitRate: nil,
                                        estimateContentLength: true) else { continue }
            let markers = await Self.chapterMarkers(url: url)
            if markers.count >= 2 { result[index] = markers }
        }
        return result
    }

    nonisolated static func chapterMarkers(url: URL) async -> [AudiobookChapter] {
        let asset = AVURLAsset(url: url)
        let languages = Locale.preferredLanguages
        guard let groups = try? await asset.loadChapterMetadataGroups(
            bestMatchingPreferredLanguages: languages), !groups.isEmpty else { return [] }
        var chapters: [AudiobookChapter] = []
        for (index, group) in groups.enumerated() {
            let range = group.timeRange
            let start = CMTimeGetSeconds(range.start)
            let length = CMTimeGetSeconds(range.duration)
            guard start.isFinite, length.isFinite else { continue }
            var title = "Chapter \(index + 1)"
            for item in group.items where item.commonKey == .commonKeyTitle {
                if let value = try? await item.load(.stringValue), !value.isEmpty {
                    title = value
                }
            }
            chapters.append(AudiobookChapter(index: index, title: title, start: start, end: start + length))
        }
        return chapters
    }
}

enum AudiobookError: LocalizedError {
    case empty

    var errorDescription: String? {
        switch self {
        case .empty: return "This book has no audio files."
        }
    }
}
