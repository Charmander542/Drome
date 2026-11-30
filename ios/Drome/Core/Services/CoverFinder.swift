import Foundation

/// Catalogue cover when the server has no usable picture (Deezer → iTunes).
/// Adapted from Aura `CoverFinder` (GPL-3.0) — see NOTICE.
actor CoverFinder {
    static let shared = CoverFinder()

    private struct Entry: Codable {
        let url: String?
        let checked: Date
    }

    private var subjectProvider: (@Sendable (String) async -> (artist: String, album: String)?)?
    private var entries: [String: Entry]
    private var searches: [String: Task<String?, Never>] = [:]

    private static let retryAfter: TimeInterval = 7 * 24 * 3600
    private static let file: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("DromeFoundCovers.json")

    private init() {
        entries = (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: Self.file))) ?? [:]
    }

    func configure(subjectProvider: @escaping @Sendable (String) async -> (artist: String, album: String)?) {
        self.subjectProvider = subjectProvider
    }

    func coverURL(for coverArt: String, pixels: Int) async -> URL? {
        guard let largest = await largestCover(for: coverArt) else { return nil }
        let address: String
        if pixels <= 500 {
            address = largest
                .replacingOccurrences(of: "1000x1000", with: "500x500")
                .replacingOccurrences(of: "1000x1000bb", with: "500x500bb")
        } else {
            address = largest
        }
        return URL(string: address)
    }

    private func largestCover(for coverArt: String) async -> String? {
        if let entry = entries[coverArt],
           entry.url != nil || Date().timeIntervalSince(entry.checked) < Self.retryAfter {
            return entry.url
        }
        if let running = searches[coverArt] { return await running.value }
        let search = Task { await self.search(coverArt: coverArt) }
        searches[coverArt] = search
        let found = await search.value
        searches[coverArt] = nil
        entries[coverArt] = Entry(url: found, checked: Date())
        save()
        return found
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(
                at: Self.file.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try JSONEncoder().encode(entries).write(to: Self.file, options: .atomic)
        } catch {
            DromeDiagnostics.log("CoverFinder save failed: \(error.localizedDescription)")
        }
    }

    private func search(coverArt: String) async -> String? {
        guard let provider = subjectProvider,
              let subject = await provider(coverArt) else { return nil }
        let artist = subject.artist
        let album = subject.album
        for query in ["artist:\"\(artist)\" album:\"\(album)\"", "\(artist) \(album)"] {
            if let hit = await Self.deezerAlbums(matching: query).first(where: {
                Self.matches($0, artist: artist, album: album)
            }) {
                return hit.cover_xl
            }
        }
        return await Self.appleCover(artist: artist, album: album)
    }

    private static func matches(_ hit: DeezerHit, artist: String, album: String) -> Bool {
        guard hit.cover_xl?.isEmpty == false, let name = hit.artist?.name else { return false }
        let sameArtist = credits(artist, name) || credits(name, artist)
        let sameTitle = sameTitle(hit.title, album)
            || sameTitle(unbracketed(hit.title), unbracketed(album))
        return sameArtist && sameTitle
    }

    private static func sameTitle(_ a: String, _ b: String) -> Bool {
        LibraryMatcher.normalize(a) == LibraryMatcher.normalize(b)
    }

    private static func credits(_ a: String, _ b: String) -> Bool {
        let left = LibraryMatcher.normalize(a)
        let right = LibraryMatcher.normalize(b)
        guard !left.isEmpty, !right.isEmpty else { return false }
        return left == right || left.contains(right) || right.contains(left)
    }

    private static func unbracketed(_ title: String) -> String {
        title.replacingOccurrences(
            of: #"\s*[\(\[][^\)\]]*[\)\]]"#,
            with: "",
            options: .regularExpression)
    }

    private struct DeezerHit: Decodable {
        struct Artist: Decodable { let name: String }
        let title: String
        let artist: Artist?
        let cover_xl: String?
    }

    private struct DeezerPage: Decodable { let data: [DeezerHit]? }

    private static func deezerAlbums(matching query: String) async -> [DeezerHit] {
        var components = URLComponents(string: "https://api.deezer.com/search/album")
        components?.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: "10"),
        ]
        guard let url = components?.url,
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let page = try? JSONDecoder().decode(DeezerPage.self, from: data)
        else { return [] }
        return page.data ?? []
    }

    private struct AppleHit: Decodable {
        let collectionName: String
        let artistName: String
        let artworkUrl100: String?
    }

    private struct ApplePage: Decodable { let results: [AppleHit] }

    private static func appleCover(artist: String, album: String) async -> String? {
        var components = URLComponents(string: "https://itunes.apple.com/search")
        components?.queryItems = [
            URLQueryItem(name: "term", value: "\(artist) \(album)"),
            URLQueryItem(name: "entity", value: "album"),
            URLQueryItem(name: "limit", value: "10"),
        ]
        guard let url = components?.url,
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let page = try? JSONDecoder().decode(ApplePage.self, from: data)
        else { return nil }
        let hit = page.results.first { hit in
            hit.artworkUrl100 != nil
                && (credits(hit.artistName, artist) || credits(artist, hit.artistName))
                && (sameTitle(hit.collectionName, album)
                    || sameTitle(unbracketed(hit.collectionName), unbracketed(album)))
        }
        return hit?.artworkUrl100?.replacingOccurrences(of: "100x100bb", with: "1000x1000bb")
    }

    static func subjectProvider(client: SubsonicClient) -> @Sendable (String) async -> (artist: String, album: String)? {
        { coverArt in
            let id = coverArt.components(separatedBy: "_").first ?? coverArt
            if id.hasPrefix("mf-") {
                let songId = String(id.dropFirst(3))
                guard let song = try? await client.song(id: songId),
                      let artist = song.artist, !artist.isEmpty
                else { return nil }
                return (artist, song.album ?? song.title)
            }
            let albumId = id.hasPrefix("al-") ? String(id.dropFirst(3)) : id
            guard let album = try? await client.album(id: albumId),
                  let artist = album.artist, !artist.isEmpty
            else { return nil }
            return (artist, album.name)
        }
    }
}
