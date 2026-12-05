import Foundation

/// Book search + download models for the companion's /books API.

enum BookKind: String, Codable, CaseIterable, Identifiable {
    case audiobook
    case ebook

    var id: String { rawValue }

    var label: String {
        switch self {
        case .audiobook: return "Audiobook"
        case .ebook: return "EPUB"
        }
    }

    var symbol: String {
        switch self {
        case .audiobook: return "headphones"
        case .ebook: return "book.pages"
        }
    }
}

/// A book from metadata search (Hardcover / Open Library / Google Books).
struct BookMeta: Codable, Identifiable, Hashable {
    var id: String
    var provider: String
    var providerId: String
    var title: String
    var subtitle: String?
    var authors: [String]
    var narrators: [String]?
    var year: Int?
    var coverUrl: String?
    var isbn: String?
    var isbn10: String?
    var series: String?
    var seriesPosition: String?
    var description: String?
    var language: String?
    var publisher: String?
    var url: String?
    var searchTitle: String?
    var searchAuthor: String?
    /// Formats already in the library ("audiobook", "ebook").
    var owned: [String]?

    var displayAuthor: String {
        authors.isEmpty ? "Unknown author" : authors.prefix(2).joined(separator: ", ")
    }

    var coverURL: URL? {
        guard let coverUrl, !coverUrl.isEmpty else { return nil }
        return URL(string: coverUrl)
    }

    var seriesLine: String? {
        guard let series, !series.isEmpty else { return nil }
        if let position = seriesPosition, !position.isEmpty { return "\(series) #\(position)" }
        return series
    }

    func owns(_ kind: BookKind) -> Bool { owned?.contains(kind.rawValue) == true }
}

/// One downloadable copy of a book found by an indexer or qBittorrent search.
struct BookRelease: Codable, Identifiable, Hashable {
    var id: String
    var source: String
    var indexer: String
    var title: String
    var size: Int64
    var seeders: Int
    var leechers: Int
    var format: String?
    var kind: String
    var language: String?
    var published: String?
    var infoUrl: String?
    var authorMatch: Bool
    var pack: Bool
    var score: Double

    var sizeText: String {
        size > 0 ? ByteCountFormatter.string(fromByteCount: size, countStyle: .file) : "—"
    }

    var seedersText: String { seeders < 0 ? "?" : String(seeders) }
}

struct BookSearchIssue: Codable, Hashable {
    var source: String
    var error: String
}

/// A download handed to qBittorrent and imported into the Audiobooks library.
struct BookDownload: Codable, Identifiable, Hashable {
    var id: Int64
    var owner: String
    var kind: BookKind
    var status: String // queued | downloading | importing | done | failed
    var error: String?
    var progress: Double
    var speed: Int64
    var eta: Int64
    var book: BookMeta
    var release: BookRelease
    var dest: String?
    var createdAt: String
    var updatedAt: String

    var isActive: Bool { status == "queued" || status == "downloading" || status == "importing" }

    var statusText: String {
        switch status {
        case "queued": return "Sending to qBittorrent…"
        case "downloading":
            var bits = ["\(Int((progress * 100).rounded(.down)))%"]
            if speed > 0 { bits.append(ByteCountFormatter.string(fromByteCount: speed, countStyle: .file) + "/s") }
            if eta > 0 { bits.append(Self.etaText(eta)) }
            return bits.joined(separator: " · ")
        case "importing": return "Adding to your library…"
        case "done": return "In your library"
        case "failed": return error ?? "Failed"
        default: return status.capitalized
        }
    }

    private static func etaText(_ seconds: Int64) -> String {
        let h = seconds / 3600, m = (seconds % 3600) / 60, s = seconds % 60
        if h > 0 { return "\(h)h \(m)m left" }
        if m > 0 { return "\(m)m \(s)s left" }
        return "\(s)s left"
    }
}

/// An ebook sitting in a book folder of the Audiobooks library (the EPUB
/// "sidecar", like .lrc lyrics next to songs).
struct ShelfBook: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var authors: [String]?
    var year: Int?
    var series: String?
    var format: String
    var size: Int64
    var hasAudio: Bool
    var hasCover: Bool
    var folder: String
    var added: String

    var displayAuthor: String {
        let list = authors ?? []
        return list.isEmpty ? "Unknown author" : list.prefix(2).joined(separator: ", ")
    }
}

struct BookSourceStatus: Codable, Hashable, Identifiable {
    var name: String
    var kind: String
    var ok: Bool
    var detail: String?

    var id: String { kind + ":" + name }
}

struct BooksStatus: Codable, Hashable {
    struct Qbit: Codable, Hashable {
        var url: String?
        var ok: Bool?
        var version: String?
        var error: String?
    }

    var enabled: Bool
    var qbittorrent: Qbit?
    var sources: [BookSourceStatus]?
    var metadata: [String]?

    var hasUsableSource: Bool { (sources ?? []).contains { $0.ok } }
}
