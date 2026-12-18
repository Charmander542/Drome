import Foundation

/// Book search, book wishlist and shelf models for the companion's /books API.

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

struct BookSearchIssue: Codable, Hashable {
    var source: String
    var error: String
}

/// A book the listener wants, in one format. It turns `inLibrary` once a
/// matching book is in the audiobook folder.
struct BookWish: Codable, Identifiable, Hashable {
    var id: Int64
    var kind: BookKind
    var book: BookMeta
    var status: String
    var createdAt: String?

    var inLibrary: Bool { status == "inLibrary" }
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
