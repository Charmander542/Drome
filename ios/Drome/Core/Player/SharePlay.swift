import Foundation
import GroupActivities
import UIKit

/// FaceTime SharePlay, done the way Aura does it (GPL-3.0 — see NOTICE):
/// everyone plays the music on their own phone from the server, and the
/// phones keep each other in step with small state messages — the queue,
/// the position, play or pause. No AVPlayer coordinator, so each phone keeps
/// its normal playback (and its normal stall recovery); nobody waits on the
/// slowest phone, and nobody's audio crosses the call.
///
/// Keep the activity payload empty and stable so every phone subscribes to
/// the same `sessions()` stream.
struct DromeListenTogether: GroupActivity {
    static let activityIdentifier = "drome.app.listenTogether"

    var metadata: GroupActivityMetadata {
        var meta = GroupActivityMetadata()
        meta.title = "Listen Together on Drome"
        meta.type = .listenTogether
        return meta
    }
}

/// The whole state a phone needs to fall in step. Sent on every song change,
/// play, pause, seek and queue edit, and to whoever joins.
struct SharePlayState: Codable, Equatable {
    var current: SharePlayTrack
    var upcoming: [SharePlayTrack]
    /// Playhead when sent, in seconds.
    var position: TimeInterval
    var isPlaying: Bool
    var sentAt: Date

    /// Where the sender's playhead is now (clock skew between phones is
    /// small; clamp so a wrong clock can't throw us far off).
    func expectedPosition(now: Date = Date()) -> TimeInterval {
        guard isPlaying else { return position }
        return position + min(5, max(0, now.timeIntervalSince(sentAt)))
    }
}

struct SharePlayTrack: Codable, Equatable, Hashable {
    var id: String
    var title: String
    var artist: String
    var album: String?

    init(song: Song) {
        id = song.id
        title = song.title
        artist = song.displayArtist
        album = song.album
    }

    /// Songs compared by what they are (title|artist), not by server id —
    /// a phone on another server (or the away URL) still agrees.
    var contentID: String {
        PlayerEngine.sharePlayContentID(title: title, artist: artist)
    }
}

/// Single app-wide `sessions()` subscriber. Cancelling that loop (or starting
/// a second one) drops FaceTime sessions on the floor.
@MainActor
final class SharePlayRuntime {
    static let shared = SharePlayRuntime()

    private var listenTask: Task<Void, Never>?
    private weak var engine: PlayerEngine?
    private var pendingSession: GroupSession<DromeListenTogether>?

    func startListening() {
        guard listenTask == nil else { return }
        listenTask = Task { [weak self] in
            for await session in DromeListenTogether.sessions() {
                self?.deliver(session)
            }
        }
    }

    func bind(_ engine: PlayerEngine?) {
        self.engine = engine
        if let pendingSession, let engine {
            self.pendingSession = nil
            engine.attachSharePlaySession(pendingSession)
        }
    }

    private func deliver(_ session: GroupSession<DromeListenTogether>) {
        if let engine {
            engine.attachSharePlaySession(session)
        } else {
            pendingSession = session
        }
    }
}

enum SharePlayLauncher {
    @MainActor
    static func start(from engine: PlayerEngine) {
        SharePlayRuntime.shared.startListening()
        let activity = DromeListenTogether()
        Task { @MainActor in
            if engine.isEligibleForSharePlay {
                await activateInFaceTime(activity, engine: engine)
                return
            }
            if engine.current?.song == nil {
                engine.sharePlayNotice = "Play a song, start a FaceTime call, then tap Start on both phones."
                return
            }
            do {
                #if os(iOS)
                engine.markSharePlayStartedHere()
                let picker = try await GroupActivitySharingController(activity)
                guard let host = topViewController() else {
                    await activateInFaceTime(activity, engine: engine)
                    return
                }
                host.present(picker, animated: true)
                engine.sharePlayNotice = "Pick the FaceTime call, then they tap Join in Drome."
                #else
                await activateInFaceTime(activity, engine: engine)
                #endif
            } catch {
                await activateInFaceTime(activity, engine: engine)
            }
        }
    }

    @MainActor
    private static func activateInFaceTime(_ activity: DromeListenTogether, engine: PlayerEngine) async {
        switch await activity.prepareForActivation() {
        case .activationPreferred:
            do {
                // This phone's queue seeds the jam.
                engine.markSharePlayStartedHere()
                let started = try await activity.activate()
                if started {
                    engine.sharePlayNotice = "Jam started. Everyone on the call gets a prompt to open it in Drome."
                } else {
                    engine.sharePlayNotice = "FaceTime didn’t start SharePlay. Try Start again, or share Drome from the FaceTime SharePlay button."
                }
            } catch {
                engine.sharePlayNotice = "Couldn’t join the jam. Both of you: FaceTime + Drome open, then tap Start."
            }
        default:
            engine.sharePlayNotice = "Start FaceTime first. Then both of you tap Start on Now Playing."
        }
    }

    @MainActor
    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let root = scenes.flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController
        var top = root
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}
