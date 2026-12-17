import Foundation

/// A song the companion has a karaoke track for (`/singalong/ready`).
struct KaraokeReadySong: Decodable, Equatable, Sendable {
    var id: String
    var melody: Bool?
    var voice: Bool?
    var original: Bool?
}

/// Everything one karaoke song needs, on the phone.
struct KaraokePackage: Sendable {
    var songID: String
    var melody: KaraokeMelody
    var instrumental: URL
    /// The artist's separated vocal: the guide voice and the voice match.
    var voice: URL?
}

/// Gets a song ready to sing: asks the companion to separate it (or trace
/// its melody) if it hasn't, waits, then downloads the instrumental, the
/// melody and the lead vocal. The last few songs stay on the phone.
@MainActor
final class KaraokeLoader: ObservableObject {
    enum Phase: Equatable {
        case idle
        case checking
        /// The companion is working on it.
        case preparing(String, progress: Double?)
        case downloading(Double)
        case ready
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle

    private static let keepSongs = 8
    private static let pollSeconds: UInt64 = 2

    func load(songID: String, client: DromeWishlistClient) async -> KaraokePackage? {
        phase = .checking
        if let cached = Self.cached(songID) {
            Self.touch(songID)
            phase = .ready
            return cached
        }
        do {
            var status = try await client.singAlongStatus(songId: songID)
            var asked = false
            var askedAt = Date()
            var knowsKaraoke: Bool?
            let deadline = Date().addingTimeInterval(20 * 60)
            while !(status.state == "ready" && status.melody == true) {
                try Task.checkCancellation()
                switch status.state {
                case "unavailable":
                    phase = .failed("Your companion server can't make karaoke tracks yet. It needs Demucs installed.")
                    return nil
                case "ready" where asked:
                    // Made before the game: the companion traces the melody
                    // now (seconds to a minute), unless it's too old to.
                    if knowsKaraoke == nil { knowsKaraoke = await client.supportsKaraoke() }
                    if knowsKaraoke == false {
                        phase = .failed("Update your companion server to play Karaoke: this one makes sing-along tracks but not the melody the game scores against.")
                        return nil
                    }
                    if let error = status.error, !error.isEmpty {
                        phase = .failed(error)
                        return nil
                    }
                    if Date().timeIntervalSince(askedAt) > 5 * 60 {
                        phase = .failed("The companion couldn't trace this song's melody. Try another song.")
                        return nil
                    }
                case "failed" where asked:
                    phase = .failed(status.error ?? "The companion couldn't make a karaoke track for this song.")
                    return nil
                case "queued", "processing":
                    break
                default:
                    if !asked {
                        // None yet, a failure from before, or ready without a melody.
                        status = try await client.requestSingAlong(songId: songID, now: true)
                        asked = true
                        askedAt = Date()
                        continue
                    }
                }
                phase = .preparing(Self.describe(status), progress: status.progress)
                guard Date() < deadline else {
                    phase = .failed("That's taking a while. Try again in a few minutes.")
                    return nil
                }
                try await Task.sleep(nanoseconds: Self.pollSeconds * 1_000_000_000)
                status = try await client.singAlongStatus(songId: songID)
            }

            phase = .downloading(0)
            let folder = Self.folder(songID)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let data = try await client.singAlongMelodyData(songId: songID)
            let melody = try KaraokeMelody.decode(data)
            phase = .downloading(0.1)
            guard let instrumentalURL = client.singAlongAudioURL(songId: songID, vocals: 0) else {
                throw DromeWishlistClient.WishlistError.notConfigured
            }
            let instrumental = folder.appendingPathComponent("instrumental.m4a")
            try await client.downloadSingAlongFile(from: instrumentalURL, to: instrumental)
            phase = .downloading(0.75)
            var voice: URL?
            if status.voice == true, let voiceURL = client.singAlongVoiceURL(songId: songID) {
                let file = folder.appendingPathComponent("voice.m4a")
                if (try? await client.downloadSingAlongFile(from: voiceURL, to: file)) != nil { voice = file }
            }
            // The melody goes last: its presence marks a complete download.
            try data.write(to: folder.appendingPathComponent("melody.json"), options: .atomic)
            Self.prune()
            phase = .ready
            return KaraokePackage(songID: songID, melody: melody, instrumental: instrumental, voice: voice)
        } catch is CancellationError {
            phase = .idle
            return nil
        } catch let error as KaraokeMelody.DecodeError {
            if case .unsupportedVersion = error {
                phase = .failed("This song's melody needs a newer Boop.")
            } else {
                phase = .failed("The melody file for this song is damaged. Try another song.")
            }
            return nil
        } catch {
            phase = .failed(error.localizedDescription)
            return nil
        }
    }

    /// Songs the companion has ready, newest first; empty from a companion
    /// that predates the game.
    static func readySongs(client: DromeWishlistClient) async -> [KaraokeReadySong] {
        (try? await client.singAlongReady())?.filter { $0.melody == true } ?? []
    }

    static func isCached(_ songID: String) -> Bool {
        FileManager.default.fileExists(atPath: folder(songID).appendingPathComponent("melody.json").path)
    }

    // MARK: Cache

    private static var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DromeKaraoke", isDirectory: true)
    }

    private static func folder(_ songID: String) -> URL {
        let safe = songID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? songID
        return root.appendingPathComponent(safe, isDirectory: true)
    }

    private static func cached(_ songID: String) -> KaraokePackage? {
        let folder = folder(songID)
        let instrumental = folder.appendingPathComponent("instrumental.m4a")
        let voice = folder.appendingPathComponent("voice.m4a")
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("melody.json")),
              let melody = try? KaraokeMelody.decode(data),
              FileManager.default.fileExists(atPath: instrumental.path) else { return nil }
        return KaraokePackage(songID: songID, melody: melody, instrumental: instrumental,
                              voice: FileManager.default.fileExists(atPath: voice.path) ? voice : nil)
    }

    private static func touch(_ songID: String) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: folder(songID).path)
    }

    /// Keeps the most recently sung songs.
    private static func prune() {
        let manager = FileManager.default
        guard let folders = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey],
                                                             options: [.skipsHiddenFiles]) else { return }
        let dated = folders.map { url -> (URL, Date) in
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return (url, date)
        }
        for (url, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(keepSongs) {
            try? manager.removeItem(at: url)
        }
    }

    private static func describe(_ status: SingAlongStatus) -> String {
        switch status.state {
        case "queued":
            if let ahead = status.ahead, ahead > 0 { return "In line at the companion (\(ahead) ahead)" }
            return "In line at the companion"
        case "processing":
            return "Taking the vocals out"
        case "ready":
            return "Tracing the melody"
        default:
            return "Asking the companion"
        }
    }
}
