import Combine
import Foundation

extension Notification.Name {
    /// PlayerEngine gave up on an instrumental (it failed or stalled) and
    /// went back to the normal track. userInfo: songID, reason.
    static let dromeSingAlongAbandoned = Notification.Name("dromeSingAlongAbandoned")
}

/// Companion answer for one song's instrumental.
struct SingAlongStatus: Decodable, Equatable {
    /// ready | queued | processing | failed | none | unavailable
    var state: String
    var progress: Double?
    var ahead: Int?
    var error: String?
}

/// Karaoke mode: plays instrumentals (vocals removed by the companion's
/// Demucs queue) in place of the normal track. Lives on the session so it
/// survives leaving the Lyrics tab; deliberately not saved across launches.
///
/// While on, it follows the playing song: asks the companion for its
/// instrumental, polls until it's ready, then hands the URL to PlayerEngine,
/// which swaps sources at the same position. The next song is requested in
/// the background so it's usually ready by the time it starts.
@MainActor
final class SingAlongController: ObservableObject {
    enum Phase: Equatable {
        case off
        /// Asking the companion whether it can make instrumentals.
        case checking
        /// Queued (`ahead` songs first) or separating (`progress` 0…1).
        case preparing(progress: Double?, ahead: Int)
        /// The instrumental is playing (or about to).
        case on
        /// This song can't be done; karaoke stays on for the next one.
        case songFailed(String)
        /// Karaoke can't run at all right now (turned itself off).
        case unavailable(String)
    }

    @Published private(set) var isEnabled = false
    @Published private(set) var phase: Phase = .off

    private unowned let session: AppSession
    private var player: PlayerEngine { session.player }
    private var followTask: Task<Void, Never>?
    private var currentObserver: AnyCancellable?
    private var abandonObserver: AnyCancellable?
    private var serverAvailable: Bool?
    private var requestedAhead: Set<String> = []
    private var followingSongID: String?

    init(session: AppSession) {
        self.session = session
    }

    func toggle() {
        isEnabled ? turnOff() : turnOn()
    }

    func turnOn() {
        guard !isEnabled else { return }
        if let reason = blockingReason() {
            phase = .unavailable(reason)
            return
        }
        isEnabled = true
        phase = .checking
        if serverAvailable == false { serverAvailable = nil } // maybe set up since
        DromeDiagnostics.logPlayer("karaoke mode on")
        currentObserver = player.$current
            .map { $0?.song.id }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.followCurrentSong() }
        abandonObserver = NotificationCenter.default
            .publisher(for: .dromeSingAlongAbandoned)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self, self.isEnabled,
                      let id = note.userInfo?["songID"] as? String,
                      id == self.player.current?.song.id else { return }
                self.phase = .songFailed("The karaoke track wouldn't play, so this song has its vocals.")
            }
    }

    func turnOff() {
        guard isEnabled else { return }
        isEnabled = false
        phase = .off
        followTask?.cancel()
        followTask = nil
        followingSongID = nil
        currentObserver = nil
        abandonObserver = nil
        requestedAhead.removeAll()
        player.clearSingAlongSources()
        DromeDiagnostics.logPlayer("karaoke mode off")
    }

    /// Why karaoke can't start, if it can't.
    private func blockingReason() -> String? {
        if session.wishlist == nil {
            return "Karaoke needs a companion server. Add one in Settings."
        }
        if session.connect?.isRemote == true {
            return "Karaoke only works when this phone is playing."
        }
        if player.sharePlayActive {
            return "Karaoke is off during SharePlay so everyone hears the same thing."
        }
        return nil
    }

    private func followCurrentSong() {
        guard isEnabled else { return }
        let song = player.current?.song
        guard song?.id != followingSongID || followTask == nil else { return }
        followTask?.cancel()
        followingSongID = song?.id
        guard let song else {
            phase = .checking
            followTask = nil
            return
        }
        followTask = Task { [weak self] in
            await self?.follow(song)
        }
    }

    private func follow(_ song: Song) async {
        guard let client = session.wishlist else {
            stop(because: "Karaoke needs a companion server. Add one in Settings.")
            return
        }
        if serverAvailable == nil {
            phase = .checking
            do {
                serverAvailable = try await client.singAlongAvailable()
            } catch {
                if Task.isCancelled { return }
                stop(because: "Couldn't reach the companion server.")
                return
            }
        }
        guard !Task.isCancelled, isEnabled else { return }
        guard serverAvailable == true else {
            stop(because: "Karaoke isn't set up on your companion server.")
            return
        }
        if let preview = song.preview, !preview.isEmpty {
            phase = .songFailed("Previews can't do karaoke.")
            return
        }

        var failures = 0
        var status: SingAlongStatus?
        do {
            status = try await client.requestSingAlong(songId: song.id, now: true)
        } catch {
            failures += 1
        }
        while !Task.isCancelled, isEnabled, player.current?.song.id == song.id {
            if let reply = status {
                switch reply.state {
                case "ready":
                    guard let url = client.singAlongAudioURL(songId: song.id) else {
                        phase = .songFailed("Couldn't build the karaoke link.")
                        return
                    }
                    player.setSingAlongSource(url, for: song.id)
                    phase = .on
                    await prepareNext(client: client)
                    return
                case "queued", "processing":
                    phase = .preparing(progress: reply.progress, ahead: reply.ahead ?? 0)
                case "failed":
                    DromeDiagnostics.logPlayer("karaoke \(song.id) failed: \(reply.error ?? "?")")
                    phase = .songFailed("Couldn't remove the vocals from this song.")
                    await prepareNext(client: client)
                    return
                case "unavailable":
                    serverAvailable = false
                    stop(because: reply.error ?? "Karaoke isn't set up on your companion server.")
                    return
                default: // "none": dropped from a full queue — ask again
                    status = try? await client.requestSingAlong(songId: song.id, now: true)
                    continue
                }
            }
            if failures >= 4 {
                phase = .songFailed("Lost the companion server.")
                return
            }
            let processing = status?.state == "processing"
            try? await Task.sleep(for: .seconds(processing ? 2 : 4))
            if Task.isCancelled { return }
            do {
                status = try await client.singAlongStatus(songId: song.id)
                failures = 0
            } catch {
                failures += 1
                status = nil
            }
        }
    }

    /// Queue the next song behind the playing one, and if it's already
    /// ready, hand it to the engine so it starts as an instrumental.
    private func prepareNext(client: DromeWishlistClient) async {
        guard let next = (player.userQueue.first ?? player.contextQueue.first)?.song,
              next.preview?.isEmpty ?? true else { return }
        let status: SingAlongStatus?
        if requestedAhead.contains(next.id) {
            status = try? await client.singAlongStatus(songId: next.id)
        } else {
            requestedAhead.insert(next.id)
            status = try? await client.requestSingAlong(songId: next.id, now: false)
        }
        guard !Task.isCancelled, isEnabled, status?.state == "ready",
              let url = client.singAlongAudioURL(songId: next.id) else { return }
        player.setSingAlongSource(url, for: next.id)
    }

    private func stop(because reason: String) {
        turnOff()
        phase = .unavailable(reason)
    }

    /// One line for the lyrics header, or nil when there's nothing to say.
    var statusLine: String? {
        switch phase {
        case .off, .on:
            return nil
        case .checking:
            return "Karaoke: getting ready…"
        case let .preparing(progress, ahead):
            if let progress, progress > 0 {
                return "Removing vocals… \(Int((progress * 100).rounded()))%"
            }
            if ahead > 0 {
                return "Removing vocals… (\(ahead) ahead)"
            }
            return "Removing vocals…"
        case let .songFailed(message), let .unavailable(message):
            return message
        }
    }
}
