import Foundation

/// Where a book's read-along text came from.
struct ReadAlongSource: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// The EPUB next to the audiobook on the companion server.
        case companion
        /// Picked in the Files app.
        case file
    }

    var kind: Kind
    /// Shelf id or file name.
    var reference: String
    var title: String?
    var added: Date

    var label: String {
        switch kind {
        case .companion: return "From your server"
        case .file: return "From Files"
        }
    }
}

/// Read-along files for one server, a folder per book:
/// `Application Support/Drome/ReadAlong/<server>/<book>/` holding the text
/// cut into lines, the timings found so far, the original file and where it
/// came from.
struct ReadAlongStore: Sendable {
    let root: URL

    init(serverKey: String, base: URL? = nil) {
        let parent = base ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Drome", isDirectory: true)
        root = parent
            .appendingPathComponent("ReadAlong", isDirectory: true)
            .appendingPathComponent(Self.safe(serverKey), isDirectory: true)
    }

    func folder(bookID: String) -> URL {
        root.appendingPathComponent(Self.safe(bookID), isDirectory: true)
    }

    func hasText(bookID: String) -> Bool {
        FileManager.default.fileExists(atPath: textURL(bookID).path)
    }

    func loadText(bookID: String) -> ReadAlongText? {
        guard let data = try? Data(contentsOf: textURL(bookID)),
              let text = try? PropertyListDecoder().decode(ReadAlongText.self, from: data),
              text.version == ReadAlongText.currentVersion else { return nil }
        return text
    }

    func loadSync(bookID: String) -> ReadAlongSync? {
        guard let data = try? Data(contentsOf: syncURL(bookID)),
              let sync = try? PropertyListDecoder().decode(ReadAlongSync.self, from: data),
              sync.version == ReadAlongSync.currentVersion else { return nil }
        return sync
    }

    func source(bookID: String) -> ReadAlongSource? {
        guard let data = try? Data(contentsOf: sourceURL(bookID)) else { return nil }
        return try? PropertyListDecoder().decode(ReadAlongSource.self, from: data)
    }

    /// Saves a new text for a book; its old timings no longer apply.
    func saveText(_ text: ReadAlongText, source: ReadAlongSource, original: Data?,
                  fileExtension: String, bookID: String) throws {
        let folder = folder(bookID: bookID)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: syncURL(bookID))
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        where name.hasPrefix("book.") {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
        if let original {
            let safeExtension = Self.safe(fileExtension.isEmpty ? "epub" : fileExtension.lowercased())
            try original.write(to: folder.appendingPathComponent("book.\(safeExtension)"), options: .atomic)
        }
        try encode(source).write(to: sourceURL(bookID), options: .atomic)
        try encode(text).write(to: textURL(bookID), options: .atomic)
    }

    func saveSync(_ sync: ReadAlongSync, bookID: String) throws {
        try FileManager.default.createDirectory(at: folder(bookID: bookID), withIntermediateDirectories: true)
        try encode(sync).write(to: syncURL(bookID), options: .atomic)
    }

    func removeSync(bookID: String) {
        try? FileManager.default.removeItem(at: syncURL(bookID))
    }

    func remove(bookID: String) {
        try? FileManager.default.removeItem(at: folder(bookID: bookID))
    }

    // MARK: Turning a file into text

    enum TextFailure: Error, LocalizedError, Equatable {
        case unsupportedFormat(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedFormat(let format):
                return "Read-along needs an EPUB or a plain text file, not \(format.uppercased())."
            }
        }
    }

    /// Book text from an EPUB or a plain-text file.
    static func makeText(from data: Data, fileExtension: String, title: String? = nil) throws -> ReadAlongText {
        let ext = fileExtension.lowercased()
        switch ext {
        case "txt", "text":
            let string = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .utf16)
                ?? String(decoding: data, as: UTF8.self)
            return ReadAlongText(document: try EpubReader.document(fromPlainText: string, title: title))
        case "epub", "":
            return ReadAlongText(document: try EpubReader.read(data))
        default:
            // Some servers hand back an EPUB under another name; trust the bytes.
            if data.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
                return ReadAlongText(document: try EpubReader.read(data))
            }
            throw TextFailure.unsupportedFormat(ext)
        }
    }

    /// Changes when the book's audio files do, so timings for other files
    /// are never reused.
    static func audioSignature(parts: [(id: String, duration: TimeInterval)]) -> String {
        var hasher = StableHash()
        for part in parts {
            hasher.add(part.id)
            hasher.add(String(Int(part.duration.rounded())))
        }
        return "\(parts.count)-\(hasher.value)"
    }

    // MARK: Files

    private func textURL(_ bookID: String) -> URL { folder(bookID: bookID).appendingPathComponent("text.plist") }
    private func syncURL(_ bookID: String) -> URL { folder(bookID: bookID).appendingPathComponent("sync.plist") }
    private func sourceURL(_ bookID: String) -> URL { folder(bookID: bookID).appendingPathComponent("source.plist") }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(value)
    }

    static func safe(_ name: String) -> String {
        let cleaned = name.unicodeScalars
            .map { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "." ? String($0) : "_" }
            .joined()
        return cleaned.isEmpty || cleaned.hasPrefix(".") ? "_" + cleaned : cleaned
    }
}
