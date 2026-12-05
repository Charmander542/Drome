import Foundation

/// A book in the Navidrome audiobook library (one Navidrome album).
struct Audiobook: Codable, Identifiable, Hashable {
    let id: String
    var title: String
    var author: String?
    var coverArt: String?
    /// Seconds, from Navidrome's album duration.
    var duration: Int?
    var partCount: Int?
    var year: Int?
    var genre: String?
    var created: String?

    init(album: Album) {
        id = album.id
        title = album.name
        author = album.artist
        coverArt = album.coverArt
        duration = album.duration
        partCount = album.songCount
        year = album.year
        genre = album.genre
        created = album.created
    }

    init(id: String, title: String, author: String? = nil, coverArt: String? = nil,
         duration: Int? = nil, partCount: Int? = nil) {
        self.id = id
        self.title = title
        self.author = author
        self.coverArt = coverArt
        self.duration = duration
        self.partCount = partCount
    }

    var displayAuthor: String {
        let trimmed = author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Unknown author" : trimmed
    }
}

/// One audio file of a book, placed on the book-wide timeline.
struct AudiobookPart: Codable, Hashable {
    var song: Song
    /// Book time where this file begins.
    var start: TimeInterval
    var duration: TimeInterval

    var end: TimeInterval { start + duration }
}

/// A chapter on the book-wide timeline. Comes from the files themselves
/// (one file per chapter) or from chapter markers inside an .m4b.
struct AudiobookChapter: Codable, Hashable, Identifiable {
    var index: Int
    var title: String
    var start: TimeInterval
    var end: TimeInterval

    var id: Int { index }
    var duration: TimeInterval { max(0, end - start) }
}

/// User-made marker ("bookmark") with an optional note.
struct AudiobookBookmark: Codable, Hashable, Identifiable {
    var id: UUID
    var bookID: String
    /// Book-wide time.
    var position: TimeInterval
    var note: String
    var chapterTitle: String?
    var created: Date

    init(bookID: String, position: TimeInterval, note: String = "", chapterTitle: String? = nil) {
        id = UUID()
        self.bookID = bookID
        self.position = position
        self.note = note
        self.chapterTitle = chapterTitle
        created = Date()
    }
}

/// Where the listener is in a book.
struct AudiobookProgress: Codable, Hashable {
    var position: TimeInterval
    var duration: TimeInterval
    var updatedAt: Date
    var finished: Bool

    var fraction: Double {
        guard duration > 0 else { return 0 }
        return min(1, max(0, position / duration))
    }

    var remaining: TimeInterval { max(0, duration - position) }
}

/// A book ready to play: files laid end to end, plus its chapters.
struct LoadedAudiobook: Hashable {
    var book: Audiobook
    var parts: [AudiobookPart]
    var chapters: [AudiobookChapter]

    var duration: TimeInterval { parts.last?.end ?? 0 }

    init(book: Audiobook, songs: [Song], embeddedChapters: [Int: [AudiobookChapter]] = [:]) {
        self.book = book
        var cursor: TimeInterval = 0
        var parts: [AudiobookPart] = []
        for song in songs {
            let length = TimeInterval(max(0, song.duration ?? 0))
            parts.append(AudiobookPart(song: song, start: cursor, duration: length))
            cursor += length
        }
        self.parts = parts
        chapters = Self.buildChapters(parts: parts, embedded: embeddedChapters)
    }

    /// Part index + local file time for a book-wide time.
    func locate(_ time: TimeInterval) -> (part: Int, offset: TimeInterval) {
        guard !parts.isEmpty else { return (0, 0) }
        let clamped = max(0, min(time, duration))
        for (index, part) in parts.enumerated() where clamped < part.end {
            return (index, clamped - part.start)
        }
        let last = parts.count - 1
        return (last, parts[last].duration)
    }

    func chapterIndex(at time: TimeInterval) -> Int? {
        guard !chapters.isEmpty else { return nil }
        // Last chapter whose start is at or before `time` (+ a hair for seeks
        // that land a few ms early on the boundary).
        var found = 0
        for chapter in chapters where chapter.start <= time + 0.25 {
            found = chapter.index
        }
        return found
    }

    /// Multi-file books: every file is a chapter unless it carries its own
    /// markers. Single .m4b: the embedded markers, or the whole file.
    static func buildChapters(
        parts: [AudiobookPart],
        embedded: [Int: [AudiobookChapter]]
    ) -> [AudiobookChapter] {
        var chapters: [AudiobookChapter] = []
        for (partIndex, part) in parts.enumerated() {
            if let inner = embedded[partIndex], inner.count >= 2 {
                for marker in inner {
                    let start = part.start + max(0, marker.start)
                    let end = min(part.end, part.start + max(marker.start, marker.end))
                    guard end > start else { continue }
                    chapters.append(AudiobookChapter(
                        index: chapters.count,
                        title: marker.title,
                        start: start,
                        end: end))
                }
            } else {
                chapters.append(AudiobookChapter(
                    index: chapters.count,
                    title: chapterTitle(for: part.song, number: partIndex + 1, total: parts.count),
                    start: part.start,
                    end: part.end))
            }
        }
        return chapters
    }

    private static func chapterTitle(for song: Song, number: Int, total: Int) -> String {
        let title = song.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { return total == 1 ? "Full book" : "Chapter \(number)" }
        return title
    }
}

enum AudiobookFormat {
    /// "3 hr 12 min left" style.
    static func remaining(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded()))
        if s < 60 { return "\(max(1, s)) sec left" }
        let minutes = (s + 30) / 60
        if minutes < 60 { return "\(minutes) min left" }
        let hours = minutes / 60
        let rem = minutes % 60
        if rem == 0 { return "\(hours) hr left" }
        return "\(hours) hr \(rem) min left"
    }

    /// "11 hr 4 min" style.
    static func length(_ seconds: TimeInterval) -> String {
        let minutes = max(0, Int(seconds.rounded())) / 60
        if minutes < 60 { return "\(max(1, minutes)) min" }
        let hours = minutes / 60
        let rem = minutes % 60
        if rem == 0 { return "\(hours) hr" }
        return "\(hours) hr \(rem) min"
    }

    static func speed(_ speed: Double) -> String {
        if speed == floor(speed) { return String(format: "%.0f×", speed) }
        return String(format: "%g×", speed)
    }
}
