import Foundation

// MARK: - Envelope

/// Every Subsonic response is wrapped in `{"subsonic-response": {...}}` with a
/// status field. The envelope validates the status and then lets the payload
/// type decode its own fields from the same nested object.
struct SubsonicEnvelope<Payload: Decodable>: Decodable {
    let payload: Payload

    private struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
        init(_ string: String) { self.stringValue = string }
    }

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: AnyKey.self)
        let responseKey = AnyKey("subsonic-response")
        let response = try root.nestedContainer(keyedBy: AnyKey.self, forKey: responseKey)
        let status = try response.decode(String.self, forKey: AnyKey("status"))
        if status != "ok" {
            let apiError = try? response.decode(SubsonicAPIError.self, forKey: AnyKey("error"))
            throw SubsonicError.api(code: apiError?.code ?? -1,
                                    message: apiError?.message ?? "Unknown server error")
        }
        payload = try Payload(from: try root.superDecoder(forKey: responseKey))
    }
}

struct SubsonicAPIError: Decodable {
    let code: Int
    let message: String?
}

struct EmptyPayload: Decodable {}

// MARK: - Songs

struct Song: Codable, Identifiable, Hashable {
    let id: String
    var title: String
    var album: String?
    var albumId: String?
    var artist: String?
    var artistId: String?
    /// OpenSubsonic multi-artist credits when the server provides them.
    var artists: [ArtistRef]?
    var track: Int?
    var discNumber: Int?
    var year: Int?
    var genre: String?
    var coverArt: String?
    var size: Int64?
    var suffix: String?
    var duration: Int?
    var bitRate: Int?
    /// OpenSubsonic / Navidrome: Hz (e.g. 44100, 96000).
    var samplingRate: Int?
    /// OpenSubsonic / Navidrome: bits per sample (e.g. 16, 24).
    var bitDepth: Int?
    var contentType: String?
    var path: String?
    var playCount: Int?
    var userRating: Int?
    /// Present (usually an ISO date) when the current user has starred the track.
    var starred: String?
    var created: String?
    /// OpenSubsonic ReplayGain block when the server provides it.
    var replayGain: ReplayGainInfo?
    /// Deezer (or other) 30s preview stream URL — not from Subsonic.
    var preview: String?
    /// OpenSubsonic: tempo when the file is tagged with one (Navidrome sends 0
    /// for untagged files). Feeds the vibe energy estimate.
    @LenientDecoded var bpm: Int? = nil
    /// OpenSubsonic: mood tags ("happy", "melancholic", …) when the file has them.
    @LenientDecoded var moods: [String]? = nil
    /// OpenSubsonic: "explicit", "clean", or "" when the file has no advisory tag.
    @LenientDecoded var explicitStatus: String? = nil

    /// Thirty-second catalogue preview (not in the library yet).
    var isPreview: Bool {
        guard let preview, !preview.isEmpty else { return false }
        return true
    }

    /// Spotify link stashed on preview songs for “Add to wishlist”.
    var wishlistSpotifyURL: String? {
        guard isPreview, let path, path.contains("spotify") else { return nil }
        return path
    }

    var durationText: String {
        Formatters.duration(seconds: duration ?? 0)
    }

    var displayArtist: String {
        ArtistCredits.display(for: self)
    }
}

/// An optional field that decodes to nil instead of failing the whole song
/// when it's missing or a server sends it in an unexpected shape. For
/// extension fields that only some servers send.
@propertyWrapper
struct LenientDecoded<Value: Codable & Hashable>: Codable, Hashable {
    var wrappedValue: Value?

    init(wrappedValue: Value?) {
        self.wrappedValue = wrappedValue
    }

    init(from decoder: Decoder) throws {
        wrappedValue = try? decoder.singleValueContainer().decode(Value.self)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

extension KeyedDecodingContainer {
    /// Missing key → nil (synthesized decoding would otherwise demand it).
    func decode<Value>(_ type: LenientDecoded<Value>.Type, forKey key: Key) throws -> LenientDecoded<Value> {
        (try? decodeIfPresent(type, forKey: key)) ?? LenientDecoded(wrappedValue: nil)
    }
}

/// OpenSubsonic ReplayGain payload on a song.
struct ReplayGainInfo: Codable, Hashable {
    var trackGain: Float?
    var trackPeak: Float?
    var albumGain: Float?
    var albumPeak: Float?

    /// Track gain the file really carries. Navidrome reports a file without
    /// ReplayGain tags as gain 0 dB with peak 1, a placeholder read as nil.
    var measuredTrackGain: Float? {
        Self.measured(trackGain, peak: trackPeak)
    }

    /// Album gain the file really carries. drome-audio-tag writes track gain
    /// only, so its files show Navidrome's album placeholder, read as nil.
    var measuredAlbumGain: Float? {
        Self.measured(albumGain, peak: albumPeak)
    }

    private static func measured(_ gain: Float?, peak: Float?) -> Float? {
        guard let gain, !(gain == 0 && (peak ?? 1) == 1) else { return nil }
        return gain
    }
}

struct ArtistRef: Codable, Hashable, Identifiable {
    /// Server artist id when present.
    var artistId: String?
    var name: String

    var id: String { artistId ?? name }

    enum CodingKeys: String, CodingKey {
        case artistId = "id"
        case name
    }
}

struct SongList: Decodable {
    var song: [Song]?
    var songs: [Song] { song ?? [] }
}

// MARK: - Albums

struct Album: Codable, Identifiable, Hashable {
    let id: String
    var name: String
    var artist: String?
    var artistId: String?
    var coverArt: String?
    var songCount: Int?
    var duration: Int?
    var playCount: Int?
    var created: String?
    var year: Int?
    var genre: String?
    var userRating: Int?
}

struct AlbumWithSongs: Decodable {
    let id: String
    var name: String
    var artist: String?
    var artistId: String?
    var coverArt: String?
    var songCount: Int?
    var duration: Int?
    var year: Int?
    var genre: String?
    var userRating: Int?
    var song: [Song]?

    var songs: [Song] { song ?? [] }

    var asAlbum: Album {
        Album(id: id, name: name, artist: artist, artistId: artistId, coverArt: coverArt,
              songCount: songCount, duration: duration, playCount: nil, created: nil,
              year: year, genre: genre, userRating: userRating)
    }
}

enum AlbumListType: String {
    case newest, recent, frequent, random, starred
    case alphabeticalByName, alphabeticalByArtist
    case byGenre, byYear, highest
}

// MARK: - Artists

struct Artist: Codable, Identifiable, Hashable {
    let id: String
    var name: String
    var albumCount: Int?
    var coverArt: String?
    var artistImageUrl: String?
}

struct ArtistIndex: Decodable, Identifiable {
    var id: String { name }
    let name: String
    var artist: [Artist]?
    var artists: [Artist] { artist ?? [] }
}

struct ArtistWithAlbums: Codable {
    let id: String
    var name: String
    var coverArt: String?
    var artistImageUrl: String?
    var albumCount: Int?
    var album: [Album]?
    var albums: [Album] { album ?? [] }
}

/// External artist enrichment from `getArtistInfo2` (biography + similar artists).
struct ArtistInfo2: Decodable {
    var biography: String?
    var musicBrainzId: String?
    var lastFmUrl: String?
    var smallImageUrl: String?
    var mediumImageUrl: String?
    var largeImageUrl: String?
    var similarArtist: [Artist]?

    var similarArtists: [Artist] { similarArtist ?? [] }

    /// Plain-text blurb suitable for UI (strips common Last.fm HTML).
    var plainBiography: String? {
        guard let biography, !biography.isEmpty else { return nil }
        return ArtistBioText.plain(biography)
    }
}

enum ArtistBioText {
    static func plain(_ raw: String) -> String {
        var text = raw
        text = text.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"</p\s*>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        let entities: [(String, String)] = [
            ("&nbsp;", " "), ("&amp;", "&"), ("&quot;", "\""),
            ("&apos;", "'"), ("&#39;", "'"), ("&lt;", "<"), ("&gt;", ">"),
        ]
        for (entity, value) in entities {
            text = text.replacingOccurrences(of: entity, with: value)
        }
        text = text
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text
    }
}

// MARK: - Genres

struct Genre: Decodable, Identifiable, Hashable {
    var id: String { value }
    let value: String
    var songCount: Int?
    var albumCount: Int?
}

// MARK: - Playlists

struct Playlist: Codable, Identifiable, Hashable {
    let id: String
    var name: String
    var comment: String?
    var owner: String?
    var isPublic: Bool?
    var songCount: Int?
    var duration: Int?
    var created: String?
    var changed: String?
    var coverArt: String?

    enum CodingKeys: String, CodingKey {
        case id, name, comment, owner, songCount, duration, created, changed, coverArt
        case isPublic = "public"
    }

    init(id: String, name: String, comment: String? = nil, owner: String? = nil,
         isPublic: Bool? = nil, songCount: Int? = nil, duration: Int? = nil,
         created: String? = nil, changed: String? = nil, coverArt: String? = nil) {
        self.id = id
        self.name = name
        self.comment = comment
        self.owner = owner
        self.isPublic = isPublic
        self.songCount = songCount
        self.duration = duration
        self.created = created
        self.changed = changed
        self.coverArt = coverArt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        comment = try c.decodeIfPresent(String.self, forKey: .comment)
        owner = try c.decodeIfPresent(String.self, forKey: .owner)
        isPublic = try c.decodeIfPresent(Bool.self, forKey: .isPublic)
        songCount = SubsonicJSON.int(c, .songCount)
        duration = SubsonicJSON.int(c, .duration)
        created = try c.decodeIfPresent(String.self, forKey: .created)
        changed = try c.decodeIfPresent(String.self, forKey: .changed)
        coverArt = try c.decodeIfPresent(String.self, forKey: .coverArt)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(comment, forKey: .comment)
        try c.encodeIfPresent(owner, forKey: .owner)
        try c.encodeIfPresent(isPublic, forKey: .isPublic)
        try c.encodeIfPresent(songCount, forKey: .songCount)
        try c.encodeIfPresent(duration, forKey: .duration)
        try c.encodeIfPresent(created, forKey: .created)
        try c.encodeIfPresent(changed, forKey: .changed)
        try c.encodeIfPresent(coverArt, forKey: .coverArt)
    }

    /// `12 songs`, `1 song`, or `Playlist` when the server omitted a count.
    var songCountLabel: String {
        Self.songCountLabel(songCount)
    }

    static func songCountLabel(_ count: Int?) -> String {
        guard let count else { return "Playlist" }
        return count == 1 ? "1 song" : "\(count) songs"
    }

    /// Library / rail caption — count and length, never the playlist comment.
    var metaLabel: String {
        Self.metaLabel(songCount: songCount, duration: duration)
    }

    static func metaLabel(songCount: Int?, duration: Int?) -> String {
        var parts: [String] = [songCountLabel(songCount)]
        if let duration, duration > 0 {
            parts.append(Formatters.longDuration(seconds: max(duration, 60)))
        }
        return parts.joined(separator: " · ")
    }
}

struct PlaylistWithSongs: Decodable {
    let id: String
    var name: String
    var comment: String?
    var owner: String?
    var isPublic: Bool?
    var songCount: Int?
    var duration: Int?
    var coverArt: String?
    var entry: [Song]?

    var songs: [Song] { entry ?? [] }

    enum CodingKeys: String, CodingKey {
        case id, name, comment, owner, songCount, duration, coverArt, entry
        case isPublic = "public"
    }

    var asPlaylist: Playlist {
        Playlist(id: id, name: name, comment: comment, owner: owner, isPublic: isPublic,
                 songCount: songCount ?? songs.count, duration: duration, created: nil, changed: nil, coverArt: coverArt)
    }

    init(id: String, name: String, comment: String? = nil, owner: String? = nil,
         isPublic: Bool? = nil, songCount: Int? = nil, duration: Int? = nil,
         coverArt: String? = nil, entry: [Song]? = nil) {
        self.id = id
        self.name = name
        self.comment = comment
        self.owner = owner
        self.isPublic = isPublic
        self.songCount = songCount
        self.duration = duration
        self.coverArt = coverArt
        self.entry = entry
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        comment = try c.decodeIfPresent(String.self, forKey: .comment)
        owner = try c.decodeIfPresent(String.self, forKey: .owner)
        isPublic = try c.decodeIfPresent(Bool.self, forKey: .isPublic)
        songCount = SubsonicJSON.int(c, .songCount)
        duration = SubsonicJSON.int(c, .duration)
        coverArt = try c.decodeIfPresent(String.self, forKey: .coverArt)
        entry = try c.decodeIfPresent([Song].self, forKey: .entry)
    }
}

// MARK: - Search

struct SearchResult3: Decodable {
    var artist: [Artist]?
    var album: [Album]?
    var song: [Song]?

    var artists: [Artist] { artist ?? [] }
    var albums: [Album] { album ?? [] }
    var songs: [Song] { song ?? [] }
}

// MARK: - Lyrics (OpenSubsonic)

struct StructuredLyrics: Decodable {
    var lang: String?
    var synced: Bool?
    var offset: Int?
    var displayArtist: String?
    var displayTitle: String?
    var line: [StructuredLyricsLine]?
}

struct StructuredLyricsLine: Decodable {
    var start: Int?
    var value: String
}

// MARK: - Payloads

struct PingPayload: Decodable {}
struct ScanStatus: Decodable {
    var scanning: Bool?
    var count: Int?
    var folderCount: Int?
    var lastScan: String?
}
struct ScanStatusPayload: Decodable {
    var scanStatus: ScanStatus
}
struct ArtistsPayload: Decodable {
    struct Indexes: Decodable { var index: [ArtistIndex]? }
    var artists: Indexes
}
struct ArtistPayload: Decodable { var artist: ArtistWithAlbums }
struct ArtistInfo2Payload: Decodable {
    struct Info: Decodable {
        var biography: String?
        var musicBrainzId: String?
        var lastFmUrl: String?
        var smallImageUrl: String?
        var mediumImageUrl: String?
        var largeImageUrl: String?
        var similarArtist: [Artist]?

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            biography = try c.decodeIfPresent(String.self, forKey: .biography)
            musicBrainzId = try c.decodeIfPresent(String.self, forKey: .musicBrainzId)
            lastFmUrl = try c.decodeIfPresent(String.self, forKey: .lastFmUrl)
            smallImageUrl = try c.decodeIfPresent(String.self, forKey: .smallImageUrl)
            mediumImageUrl = try c.decodeIfPresent(String.self, forKey: .mediumImageUrl)
            largeImageUrl = try c.decodeIfPresent(String.self, forKey: .largeImageUrl)
            similarArtist = (try? c.decode(SubsonicJSON.OneOrMany<Artist>.self, forKey: .similarArtist))?.values
        }

        enum CodingKeys: String, CodingKey {
            case biography, musicBrainzId, lastFmUrl
            case smallImageUrl, mediumImageUrl, largeImageUrl, similarArtist
        }

        var asInfo: ArtistInfo2 {
            ArtistInfo2(
                biography: biography,
                musicBrainzId: musicBrainzId,
                lastFmUrl: lastFmUrl,
                smallImageUrl: smallImageUrl,
                mediumImageUrl: mediumImageUrl,
                largeImageUrl: largeImageUrl,
                similarArtist: similarArtist)
        }
    }

    var artistInfo2: Info
}
struct AlbumPayload: Decodable { var album: AlbumWithSongs }
struct AlbumList2Payload: Decodable {
    struct List: Decodable { var album: [Album]? }
    var albumList2: List
}
struct GenresPayload: Decodable {
    struct List: Decodable { var genre: [Genre]? }
    var genres: List
}
struct SongPayload: Decodable { var song: Song }
struct SongsByGenrePayload: Decodable { var songsByGenre: SongList }
struct RandomSongsPayload: Decodable { var randomSongs: SongList }
struct SimilarSongs2Payload: Decodable { var similarSongs2: SongList }
struct TopSongsPayload: Decodable { var topSongs: SongList }
struct Starred2Payload: Decodable {
    struct Starred2: Decodable {
        var artist: [Artist]?
        var album: [Album]?
        var song: [Song]?

        var artists: [Artist] { artist ?? [] }
        var albums: [Album] { album ?? [] }
        var songs: [Song] { song ?? [] }
    }
    var starred2: Starred2
}
struct Search3Payload: Decodable { var searchResult3: SearchResult3 }
struct PlaylistsPayload: Decodable {
    struct List: Decodable {
        var playlist: [Playlist]?
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            playlist = (try? c.decode(SubsonicJSON.OneOrMany<Playlist>.self, forKey: .playlist))?.values
        }
        enum CodingKeys: String, CodingKey { case playlist }
    }
    var playlists: List
}
struct PlaylistPayload: Decodable { var playlist: PlaylistWithSongs }
struct LyricsBySongPayload: Decodable {
    struct List: Decodable { var structuredLyrics: [StructuredLyrics]? }
    var lyricsList: List
}

extension Array where Element == Song {
    /// Removes duplicate songs by id, keeping first occurrence.
    func uniquedByID() -> [Song] {
        var seen = Set<String>()
        return filter { seen.insert($0.id).inserted }
    }
}
