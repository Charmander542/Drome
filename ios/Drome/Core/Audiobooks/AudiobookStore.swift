import Foundation

/// On-device audiobook state for one server: where you are in each book, your
/// bookmarks, cached chapter markers, and the last library listing (so the
/// Books shelf paints instantly). Resume points also sync to Navidrome as
/// Subsonic bookmarks — this file is the fast local copy.
@MainActor
final class AudiobookStore {
    private struct Snapshot: Codable {
        var progress: [String: AudiobookProgress] = [:]
        var bookmarks: [String: [AudiobookBookmark]] = [:]
        /// bookID → partIndex → markers (relative to that file).
        var chapters: [String: [Int: [AudiobookChapter]]] = [:]
        var books: [Audiobook] = []
        var lastPlayedBookID: String?
    }

    private var snapshot = Snapshot()
    private let url: URL
    private var saveTask: Task<Void, Never>?

    init(serverKey: String) {
        let safeKey = serverKey.unicodeScalars
            .map { CharacterSet.alphanumerics.contains($0) ? String($0) : "_" }
            .joined()
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Drome", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        url = base.appendingPathComponent("audiobooks-\(safeKey).json")
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(Snapshot.self, from: data) {
            snapshot = decoded
        }
    }

    // MARK: Library cache

    var cachedBooks: [Audiobook] { snapshot.books }

    func cacheBooks(_ books: [Audiobook]) {
        guard books != snapshot.books else { return }
        snapshot.books = books
        scheduleSave()
    }

    // MARK: Progress

    var lastPlayedBookID: String? { snapshot.lastPlayedBookID }

    func progress(for bookID: String) -> AudiobookProgress? {
        snapshot.progress[bookID]
    }

    var allProgress: [String: AudiobookProgress] { snapshot.progress }

    func setProgress(_ progress: AudiobookProgress, for bookID: String, markPlayed: Bool = true) {
        snapshot.progress[bookID] = progress
        if markPlayed { snapshot.lastPlayedBookID = bookID }
        scheduleSave()
    }

    func clearProgress(for bookID: String) {
        snapshot.progress[bookID] = nil
        if snapshot.lastPlayedBookID == bookID { snapshot.lastPlayedBookID = nil }
        scheduleSave()
    }

    // MARK: Bookmarks

    func bookmarks(for bookID: String) -> [AudiobookBookmark] {
        (snapshot.bookmarks[bookID] ?? []).sorted { $0.position < $1.position }
    }

    func addBookmark(_ bookmark: AudiobookBookmark) {
        snapshot.bookmarks[bookmark.bookID, default: []].append(bookmark)
        scheduleSave()
    }

    func updateBookmark(_ bookmark: AudiobookBookmark) {
        guard var list = snapshot.bookmarks[bookmark.bookID],
              let index = list.firstIndex(where: { $0.id == bookmark.id }) else { return }
        list[index] = bookmark
        snapshot.bookmarks[bookmark.bookID] = list
        scheduleSave()
    }

    func deleteBookmark(_ bookmark: AudiobookBookmark) {
        snapshot.bookmarks[bookmark.bookID]?.removeAll { $0.id == bookmark.id }
        scheduleSave()
    }

    // MARK: Chapters

    func cachedChapters(for bookID: String) -> [Int: [AudiobookChapter]]? {
        snapshot.chapters[bookID]
    }

    func cacheChapters(_ chapters: [Int: [AudiobookChapter]], for bookID: String) {
        snapshot.chapters[bookID] = chapters
        scheduleSave()
    }

    // MARK: Persistence

    /// Coalesce bursts (progress ticks) into one write.
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
