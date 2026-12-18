#if os(iOS) || os(macOS)
import AVFoundation
import Foundation
import ShazamKit

/// A song Shazam recognized (or that a Shazam link pointed at).
struct IdentifiedSong: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var artist: String
    var artworkURL: URL?
    var isrc: String?
    var shazamID: String?
    var webURL: URL?
    var identifiedAt: Date

    init(id: String = UUID().uuidString, title: String, artist: String, artworkURL: URL? = nil,
         isrc: String? = nil, shazamID: String? = nil, webURL: URL? = nil, identifiedAt: Date = Date()) {
        self.id = id
        self.title = title
        self.artist = artist
        self.artworkURL = artworkURL
        self.isrc = isrc
        self.shazamID = shazamID
        self.webURL = webURL
        self.identifiedAt = identifiedAt
    }

    init?(item: SHMediaItem) {
        let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { return nil }
        self.init(
            id: item.shazamID ?? UUID().uuidString,
            title: title,
            artist: (item.artist ?? item.subtitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            artworkURL: item.artworkURL,
            isrc: item.isrc,
            shazamID: item.shazamID,
            webURL: item.webURL)
    }
}

enum SongRecognizerError: LocalizedError {
    case microphoneDenied
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .microphoneDenied: return "Boop needs the microphone to hear the song."
        case .failed(let reason): return reason
        }
    }
}

/// Listens through the microphone and asks Shazam what's playing.
@MainActor
final class SongRecognizer {
    private var session: SHManagedSession?

    /// Asks for the microphone once; false when the listener said no.
    static func requestMicrophone() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default: return await AVAudioApplication.requestRecordPermission()
        }
    }

    /// Listens until Shazam finds a match, gives up, or `timeout` passes.
    /// Nil means nothing was recognized.
    func listen(timeout: Duration = .seconds(18)) async throws -> (song: IdentifiedSong, item: SHMediaItem)? {
        guard await Self.requestMicrophone() else { throw SongRecognizerError.microphoneDenied }
        let session = SHManagedSession()
        self.session = session
        defer {
            session.cancel()
            if self.session === session { self.session = nil }
        }
        await session.prepare()
        let started = ContinuousClock.now
        let timer = Task {
            try? await Task.sleep(for: timeout)
            session.cancel()
        }
        defer { timer.cancel() }
        let result = await withTaskCancellationHandler {
            await session.result()
        } onCancel: {
            session.cancel()
        }
        switch result {
        case .match:
            DromeDiagnostics.log("identify: match")
        case .noMatch:
            DromeDiagnostics.log("identify: no match after \(ContinuousClock.now - started)")
        case .error(let error, _):
            let ns = error as NSError
            DromeDiagnostics.log("identify: error \(ns.domain) \(ns.code) \(ns.localizedDescription)")
        }
        switch result {
        case .match(let match):
            guard let item = match.mediaItems.first, let song = IdentifiedSong(item: item) else { return nil }
            return (song, item)
        case .noMatch:
            return nil
        case .error(let error, _):
            // Stopped by the listener or the timer: nothing recognized.
            if Task.isCancelled || ContinuousClock.now - started >= timeout { return nil }
            let nsError = error as NSError
            if nsError.domain == SHErrorDomain, nsError.code == SHError.Code.matchAttemptFailed.rawValue {
                // Shazam's service refused or couldn't be reached (offline,
                // or ShazamKit not enabled for the app ID) — not silence.
                throw SongRecognizerError.failed("Couldn’t reach Shazam. Check your connection and try again.")
            }
            throw SongRecognizerError.failed(error.localizedDescription)
        }
    }

    func cancel() {
        session?.cancel()
        session = nil
    }

    /// Saves a recognition to the listener's Shazam library (best effort),
    /// so it shows up in the Shazam app too.
    static func addToShazamLibrary(_ item: SHMediaItem) {
        Task {
            try? await SHLibrary.default.addItems([item])
        }
    }

    /// Resolves a pasted / shared Shazam link to a song.
    static func song(fromShared text: String) async -> IdentifiedSong? {
        let link = SongIdentifyMatching.shazamLink(in: text) ?? URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
        if let link, let id = SongIdentifyMatching.shazamTrackID(from: link),
           let item = try? await SHMediaItem.fetch(shazamID: id),
           var song = IdentifiedSong(item: item) {
            song.webURL = song.webURL ?? link
            return song
        }
        if let shared = SongIdentifyMatching.sharedSong(in: text) {
            return IdentifiedSong(title: shared.title, artist: shared.artist, webURL: link)
        }
        guard let link, SongIdentifyMatching.isShazam(link) else { return nil }
        // Last resort: the song page's title ("Song - Artist: Song Lyrics…").
        var request = URLRequest(url: link, timeoutInterval: 10)
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let html = String(data: data.prefix(200_000), encoding: .utf8),
              let start = html.range(of: "<title>"),
              let end = html.range(of: "</title>", range: start.upperBound..<html.endIndex) else { return nil }
        let raw = String(html[start.upperBound..<end.lowerBound])
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
        guard let page = SongIdentifyMatching.songFromPageTitle(raw) else { return nil }
        return IdentifiedSong(title: page.title, artist: page.artist, webURL: link)
    }
}
#endif
