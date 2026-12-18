import Foundation

/// Opens `drome://track/{id}`, `drome://playlist/{id}`, `drome://album/{id}`,
/// `drome://artist/{id}`, `drome://play?resume=…`, `drome://game?c=…`, and
/// HTTPS share cards (`/s/{token}`).
enum DeepLink {
    struct ContextPlay {
        var resumeKey: String
        var entryId: String
        var songId: String?
    }

    static func songID(from url: URL) -> String? {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let song = items.first(where: { $0.name == "song" })?.value, !song.isEmpty {
            return song.removingPercentEncoding ?? song
        }
        if url.scheme == "drome" {
            if let host = url.host, nonSongHosts.contains(host) { return nil }
            if url.host == "track" {
                let id = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if !id.isEmpty { return id.removingPercentEncoding ?? id }
            }
            let last = url.lastPathComponent
            if !last.isEmpty, last != "/", last != "track", last != "playlist",
               last != "imessage", last != url.host {
                return last.removingPercentEncoding ?? last
            }
        }
        return nil
    }

    /// drome:// hosts that never name a song.
    private static let nonSongHosts: Set<String> = [
        "playlist", "album", "artist", "game", "radio", "podcast", "episode", "book", "play", "identify",
    ]

    static func playlistID(from url: URL) -> String? {
        reference("playlist", in: url)
    }

    static func albumID(from url: URL) -> String? {
        reference("album", in: url)
    }

    static func artistID(from url: URL) -> String? {
        reference("artist", in: url)
    }

    static func albumURL(id: String) -> URL {
        URL(string: "drome://album/\(escaped(id))")!
    }

    static func artistURL(id: String) -> URL {
        URL(string: "drome://artist/\(escaped(id))")!
    }

    static func bookID(from url: URL) -> String? {
        reference("book", in: url)
    }

    static func bookURL(id: String) -> URL {
        URL(string: "drome://book/\(escaped(id))")!
    }

    // MARK: Podcasts and radio (their refs are web addresses, so they ride in the query)

    static func podcastURL(feed: String) -> URL? {
        link(host: "podcast", [("feed", feed)])
    }

    static func episodeURL(feed: String, episodeID: String) -> URL? {
        link(host: "episode", [("feed", feed), ("id", episodeID)])
    }

    static func radioURL(name: String, stream: String, homePage: String?, id: String) -> URL? {
        link(host: "radio", [("name", name), ("url", stream), ("home", homePage), ("id", id)])
    }

    static func podcastFeed(from url: URL) -> String? {
        guard url.scheme == "drome", url.host == "podcast" else { return nil }
        return webAddress(query(url, "feed"))
    }

    static func episode(from url: URL) -> (feed: String, id: String)? {
        guard url.scheme == "drome", url.host == "episode",
              let feed = webAddress(query(url, "feed")),
              let id = query(url, "id"), !id.isEmpty else { return nil }
        return (feed, id)
    }

    /// A shared station. Only http(s) streams: a link never plays anything else.
    static func radioStation(from url: URL) -> (id: String, name: String, stream: String, homePage: String?)? {
        guard url.scheme == "drome", url.host == "radio",
              let stream = webAddress(query(url, "url")) else { return nil }
        let name = query(url, "name")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = query(url, "id").flatMap { $0.isEmpty ? nil : $0 } ?? "shared-\(String(GameRandom.seed(stream), radix: 16))"
        return (id, (name?.isEmpty == false ? name : nil) ?? "Radio", stream, webAddress(query(url, "home")))
    }

    private static func link(host: String, _ items: [(String, String?)]) -> URL? {
        var components = URLComponents()
        components.scheme = "drome"
        components.host = host
        components.queryItems = items.compactMap { name, value in
            guard let value, !value.isEmpty else { return nil }
            return URLQueryItem(name: name, value: value)
        }
        return components.url
    }

    private static func query(_ url: URL, _ name: String) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == name })?.value
    }

    private static func webAddress(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else { return nil }
        return raw
    }

    /// `drome://{kind}/{id}`, or a share page's `?{kind}={id}` (universal links).
    private static func reference(_ kind: String, in url: URL) -> String? {
        if url.scheme == "drome" {
            guard url.host == kind else { return nil }
            // `path` is already percent-decoded; decoding again would turn "a%41" into "aA".
            let id = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return id.isEmpty ? nil : id
        }
        guard isShareCard(url) else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        // Song bubbles from iMessage carry album= / artist= *names* beside song=;
        // a share page's id rides in albumId= / artistId= / playlistId=.
        guard !items.contains(where: { $0.name == "song" }),
              let id = items.first(where: { $0.name == kind + "Id" })?.value, !id.isEmpty
        else { return nil }
        return id
    }

    private static func escaped(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? id
    }

    static func contextPlay(from url: URL) -> ContextPlay? {
        guard url.scheme == "drome", url.host == "play" else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let resume = items.first(where: { $0.name == "resume" })?.value,
              let entry = items.first(where: { $0.name == "entry" })?.value
        else { return nil }
        let song = items.first(where: { $0.name == "song" })?.value
        return ContextPlay(
            resumeKey: resume.removingPercentEncoding ?? resume,
            entryId: entry.removingPercentEncoding ?? entry,
            songId: song?.removingPercentEncoding ?? song)
    }

    static func isShareCard(_ url: URL) -> Bool {
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.first == "s", parts.count >= 2 else { return false }
        return parts.last != "cover"
    }

    @MainActor
    static func open(_ url: URL, env: AppEnvironment) {
        #if os(iOS) || os(macOS)
        if url.scheme == "drome", url.host == "identify" {
            IdentifyCenter.shared.present()
            return
        }
        // A friend's Arcade challenge: the Arcade opens it.
        if (url.scheme == GameChallenge.scheme && url.host == GameChallenge.host) || url.path.hasPrefix("/g/"),
           let challenge = GameChallenge.from(url: url) {
            ArcadeStore.shared.receive(challenge)
            return
        }
        #endif
        env.handleDeepLink(url)
    }

    @MainActor
    static func consumePending(env: AppEnvironment) {
        env.consumePendingOpen()
    }
}
