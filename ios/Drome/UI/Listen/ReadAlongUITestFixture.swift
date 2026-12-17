#if DEBUG && os(iOS)
import AVFAudio
import Foundation

/// Simulator screenshots of read-along. Launched with `-UITestReadAlong`, the
/// Books shelf gets one sample book whose audio and cover are files copied
/// into the app's `Documents/UITestReadAlong/` (`book.m4a`, `cover.jpg`), so
/// it opens and plays without an audiobook library on the server and never
/// writes resume points to it. Debug builds only.
enum ReadAlongUITestFixture {
    static let isActive = ProcessInfo.processInfo.arguments.contains("-UITestReadAlong")
    static let bookID = "uitest-readalong-book"
    static let songID = "uitest-readalong-part1"

    private static var folder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("UITestReadAlong", isDirectory: true)
    }

    private static var audioURL: URL { folder.appendingPathComponent("book.m4a") }
    private static var coverURL: URL { folder.appendingPathComponent("cover.jpg") }

    private static var hasAudio: Bool {
        isActive && FileManager.default.fileExists(atPath: audioURL.path)
    }

    /// Whole seconds, from the file itself.
    private static let duration: Int = {
        guard let file = try? AVAudioFile(forReading: audioURL) else { return 0 }
        return Int(Double(file.length) / file.processingFormat.sampleRate)
    }()

    static var book: Audiobook? {
        guard hasAudio else { return nil }
        var book = Audiobook(id: bookID, title: "The Adventures of Sherlock Holmes",
                             author: "Arthur Conan Doyle", coverArt: coverURL.absoluteString,
                             duration: duration, partCount: 1)
        book.year = 1892
        book.genre = "Audiobook"
        return book
    }

    static func songs(albumID: String) -> [Song]? {
        guard albumID == bookID, let book else { return nil }
        var song = Song(id: songID, title: "The Red-Headed League")
        song.album = book.title
        song.albumId = bookID
        song.artist = book.author
        song.suffix = "m4a"
        song.duration = book.duration
        song.track = 1
        return [song]
    }

    static func localFile(songID: String) -> URL? {
        guard songID == Self.songID, hasAudio else { return nil }
        return audioURL
    }

    /// The sample book's cover is a file, not a server id.
    static func coverURL(id: String?) -> URL? {
        guard isActive, let id, id.hasPrefix("file://") else { return nil }
        return URL(string: id)
    }
}
#endif
