#if os(iOS)
import Foundation
import WatchConnectivity

/// iPhone → Apple Watch playback mirror and remote control.
@MainActor
final class PhoneWatchSession: NSObject, WCSessionDelegate {
    static let shared = PhoneWatchSession()

    enum BroadcastPriority {
        /// Play/pause/skip — small JSON only, always instant.
        case transport
        /// Scrubber position — JSON only, ~1 Hz.
        case playhead
        /// Track change — JSON + artwork when available.
        case full
    }

    private var observersInstalled = false
    private var lastPlayheadLiveAt: TimeInterval = 0
    private var lastPlayheadSignature: String?
    private var lastArtworkSongId: String?

    private override init() {
        super.init()
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        installObserversIfNeeded()
        WatchOutbox.shared.activate(delegate: self)
    }

    func broadcast(
        session: AppSession?,
        database: AppDatabase?,
        priority: BroadcastPriority
    ) {
        var snapshotChanged = true
        if let session, let database {
            snapshotChanged = WidgetRecentSync.writeNowPlayingSnapshot(
                session: session, database: database)
        }
        // The Watch extrapolates the scrubber itself — a playhead tick only
        // needs to travel when the snapshot moved (seek, stall, keep-alive).
        if priority == .playhead, !snapshotChanged { return }
        // The Watch as last seen off the main thread: asking WatchConnectivity
        // here can block (see WatchOutbox).
        guard WCSession.isSupported(), WatchOutbox.shared.watchReady else { return }
        guard let message = outboundMessage(
            session: session,
            database: database,
            priority: priority)
        else { return }
        WatchOutbox.shared.post(message, live: wantsLive(message, priority: priority))
    }

    func pushFromStoredSnapshot() {
        let env = AppEnvironment.shared
        broadcast(session: env?.session, database: env?.database, priority: .full)
    }

    func pushSnapshot(session: AppSession?, database: AppDatabase?) {
        broadcast(session: session, database: database, priority: .full)
    }

    /// Snapshot for Watch command replies — no extra network send (reply carries it).
    func syncReply(session: AppSession?, database: AppDatabase?) -> [String: Any] {
        if let session, let database {
            WidgetRecentSync.writeNowPlayingSnapshot(session: session, database: database)
        }
        return outboundMessage(
            session: session,
            database: database,
            priority: .transport) ?? ["ok": true]
    }

    // MARK: - Packaging

    private func outboundMessage(
        session: AppSession?,
        database: AppDatabase?,
        priority: BroadcastPriority
    ) -> [String: Any]? {
        guard let json = snapshotJSON(session: session, database: database) else { return nil }
        var message: [String: Any] = [
            WatchBridgeKey.snapshotJSON: json,
            "ok": true,
        ]
        if priority == .full, let payload = decodePayload(json) {
            message.merge(artworkFields(for: payload)) { _, new in new }
        }
        return message
    }

    /// Whether the update should also go as a live message, which only reaches
    /// the Watch app while it's open. A playhead tick repeating the last one
    /// waits 0.85 s.
    private func wantsLive(_ message: [String: Any], priority: BroadcastPriority) -> Bool {
        guard WatchOutbox.shared.watchReachable else { return false }
        guard priority == .playhead else { return true }
        let signature = playheadSignature(in: message)
        let now = Date().timeIntervalSince1970
        if signature == lastPlayheadSignature, now - lastPlayheadLiveAt < 0.85 { return false }
        lastPlayheadSignature = signature
        lastPlayheadLiveAt = now
        return true
    }

    private func playheadSignature(in message: [String: Any]) -> String {
        guard let json = message[WatchBridgeKey.snapshotJSON] as? String,
              let payload = decodePayload(json),
              let np = payload.nowPlaying
        else { return "empty" }
        return [
            np.songId,
            np.isPlaying ? "1" : "0",
            String(Int(np.elapsed)),
        ].joined(separator: "|")
    }

    private func snapshotJSON(session: AppSession?, database: AppDatabase?) -> String? {
        let widgetSnap = WidgetRecentSync.currentSnapshot()
        let playlists: [WatchPlaylistItem]
        if let session {
            let serverKey = session.account.serverKey
            let hidden = PlaylistOrderStore.hiddenIDs(userKey: session.account.userKey)
            playlists = (LibraryListCatalog.playlists(serverKey: serverKey) ?? [])
                .filter { !hidden.contains($0.id) }
                .prefix(24)
                .map { WatchPlaylistItem(id: $0.id, name: $0.name, songCount: $0.songCount ?? 0) }
        } else {
            playlists = []
        }

        var payload = WatchPlaybackPayload.fromWidgetSnapshot(
            widgetSnap,
            playlists: Array(playlists))
        if payload.updatedAt == 0 {
            payload.updatedAt = Date().timeIntervalSince1970
        }

        guard let data = try? JSONEncoder().encode(payload) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func decodePayload(_ json: String) -> WatchPlaybackPayload? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(WatchPlaybackPayload.self, from: data)
    }

    private func artworkFields(for payload: WatchPlaybackPayload) -> [String: Any] {
        guard let songId = payload.artworkSongId else { return [:] }
        guard songId != lastArtworkSongId else { return [:] }
        guard let jpeg = watchArtworkJPEG(for: songId) else { return [:] }
        lastArtworkSongId = songId
        return [
            WatchBridgeKey.artworkJPEG: jpeg,
            WatchBridgeKey.artworkSongId: songId,
        ]
    }

    private func watchArtworkJPEG(for songId: String) -> Data? {
        let widgetSnap = WidgetRecentSync.currentSnapshot()
        var candidates: [String] = []
        if widgetSnap.nowPlaying?.songId == songId, let file = widgetSnap.nowPlaying?.artworkFile {
            candidates.append(file)
        }
        candidates.append("song-\(Self.sanitizedSongId(songId)).jpg")

        for file in candidates {
            guard let url = WidgetRecentStore.artworkURL(for: file),
                  FileManager.default.fileExists(atPath: url.path),
                  let data = try? Data(contentsOf: url),
                  let image = UIImage(data: data)
            else { continue }
            return image.watchJPEGThumbnail(maxSide: 120)
        }
        return nil
    }

    private static func sanitizedSongId(_ raw: String) -> String {
        raw.replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "/", with: "-")
    }

    // MARK: - Inbound commands

    func handleIncomingMessage(
        _ message: [String: Any],
        replyHandler: (([String: Any]) -> Void)?
    ) -> [String: Any] {
        guard let raw = message[WatchBridgeKey.command] as? String,
              let command = WatchCommand(rawValue: raw)
        else {
            let reply: [String: Any] = ["ok": true]
            replyHandler?(reply)
            return reply
        }

        if command == .requestSync {
            let env = AppEnvironment.shared
            let reply = syncReply(session: env?.session, database: env?.database)
            replyHandler?(reply)
            return reply
        }

        guard let appSession = AppEnvironment.shared?.session else {
            let reply: [String: Any] = ["ok": false]
            replyHandler?(reply)
            return reply
        }

        switch command {
        case .togglePlay:
            appSession.handleWidgetCommand(.togglePlay)
        case .next:
            appSession.handleWidgetCommand(.next)
        case .previous:
            appSession.handleWidgetCommand(.previous)
        case .toggleLike:
            appSession.handleWidgetCommand(.toggleLike)
        case .toggleOutOfRotation:
            appSession.handleWidgetCommand(.toggleOutOfRotation)
        case .setRating:
            guard let rating = message[WatchBridgeKey.rating] as? Int,
                  let song = appSession.player.current?.song else { break }
            appSession.ratings.setRating(rating, for: song)
            WidgetRecentSync.refresh(session: appSession, database: appSession.database)
        case .playContext:
            guard let resumeKey = message[WatchBridgeKey.resumeKey] as? String,
                  let entryId = message[WatchBridgeKey.entryId] as? String else { break }
            let songId = message[WatchBridgeKey.songId] as? String
            Task {
                await AppEnvironment.shared?.playWatchContext(
                    resumeKey: resumeKey,
                    entryId: entryId,
                    songId: songId)
            }
        case .playPlaylist:
            guard let playlistId = message[WatchBridgeKey.playlistId] as? String else { break }
            Task {
                await AppEnvironment.shared?.playWatchPlaylist(id: playlistId)
            }
        case .adjustVolume:
            let delta = message[WatchBridgeKey.volumeDelta] as? Float ?? 0.08
            SystemVolumeController.adjust(by: delta)
        case .startSongRadio:
            Task {
                await AppEnvironment.shared?.startWatchSongRadio()
            }
        case .requestSync:
            break
        }

        let reply = syncReply(session: appSession, database: appSession.database)
        replyHandler?(reply)
        return reply
    }

    private func installObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true

        NotificationCenter.default.addObserver(
            forName: .dromeSessionChanged,
            object: nil,
            queue: .main
        ) { _ in
            PhoneWatchSession.shared.broadcast(
                session: AppEnvironment.shared?.session,
                database: AppEnvironment.shared?.database,
                priority: .full)
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            PhoneWatchSession.shared.pushFromStoredSnapshot()
        }
    }

    // MARK: - WCSessionDelegate

    // Called off the main thread, so each reads the session's state here.

    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        WatchOutbox.shared.noteState(of: session)
        guard activationState == .activated else { return }
        DispatchQueue.main.async {
            PhoneWatchSession.shared.pushFromStoredSnapshot()
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {
        WatchOutbox.shared.noteState(of: session)
    }

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        WatchOutbox.shared.noteState(of: session)
        session.activate()
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let state = WatchOutbox.shared.noteState(of: session)
        guard state.reachable else { return }
        DispatchQueue.main.async {
            PhoneWatchSession.shared.pushFromStoredSnapshot()
        }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        let state = WatchOutbox.shared.noteState(of: session)
        guard state.ready else { return }
        DispatchQueue.main.async {
            PhoneWatchSession.shared.pushFromStoredSnapshot()
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        DispatchQueue.main.async {
            _ = PhoneWatchSession.shared.handleIncomingMessage(message, replyHandler: nil)
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        // The reply travels back through WatchConnectivity, which can block —
        // answered from the main thread, it goes out from a background queue.
        let reply: ([String: Any]) -> Void = { payload in
            DispatchQueue.global(qos: .userInitiated).async { replyHandler(payload) }
        }
        DispatchQueue.main.async {
            _ = PhoneWatchSession.shared.handleIncomingMessage(message, replyHandler: reply)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        // transferUserInfo is the Watch's fallback when the phone app isn't
        // running, and iOS hands the whole backlog over on the next launch.
        // A play/pause tapped an hour ago must not start music when the app
        // is opened, so stale playback commands are dropped.
        if Self.isStaleQueuedPlaybackCommand(userInfo, now: Date()) {
            let raw = userInfo[WatchBridgeKey.command] as? String ?? "?"
            DispatchQueue.main.async {
                DromeDiagnostics.logPlayer("watch: dropped stale queued \(raw)")
            }
            return
        }
        DispatchQueue.main.async {
            _ = PhoneWatchSession.shared.handleIncomingMessage(userInfo, replyHandler: nil)
        }
    }

    /// How old a queued Watch playback command can be and still run.
    nonisolated static let queuedPlaybackCommandMaxAge: TimeInterval = 30

    /// True for a queued playback command (play/pause, skip, start something,
    /// volume) older than `queuedPlaybackCommandMaxAge`, or with no send time
    /// (an older Watch build). Likes and ratings still apply late.
    nonisolated static func isStaleQueuedPlaybackCommand(_ message: [String: Any], now: Date) -> Bool {
        guard let raw = message[WatchBridgeKey.command] as? String,
              let command = WatchCommand(rawValue: raw) else { return false }
        switch command {
        case .togglePlay, .next, .previous, .playContext, .playPlaylist,
             .adjustVolume, .startSongRadio:
            guard let sentAt = message[WatchBridgeKey.sentAt] as? Double else { return true }
            return now.timeIntervalSince1970 - sentAt > queuedPlaybackCommandMaxAge
        case .toggleLike, .toggleOutOfRotation, .setRating, .requestSync:
            return false
        }
    }
}

/// Everything that talks to WatchConnectivity, kept off the main thread.
///
/// Its calls can block: `updateApplicationContext` waits on the session's own
/// queue, and that waits on the system's Watch daemon. On a phone where the
/// daemon got stuck, a play/pause tap froze the app inside that call until iOS
/// killed it (TestFlight build 26). Updates go out from a serial queue
/// instead, and a newer one replaces one still waiting, so a stuck daemon
/// holds back a single update rather than a growing pile.
private final class WatchOutbox: @unchecked Sendable {
    static let shared = WatchOutbox()

    private let queue = DispatchQueue(label: "drome.watch-outbox", qos: .utility)
    private let lock = NSLock()
    private var pending: [String: Any]?
    private var pendingLive = false
    private var draining = false
    private var ready = false
    private var reachable = false

    /// Activated, paired and with the Watch app installed, as last seen.
    var watchReady: Bool { lock.withLock { ready } }
    /// The Watch app open and listening, as last seen.
    var watchReachable: Bool { lock.withLock { reachable } }

    func activate(delegate: WCSessionDelegate) {
        queue.async {
            let session = WCSession.default
            session.delegate = delegate
            session.activate()
        }
    }

    /// Reads the session's state. Never call it on the main thread.
    @discardableResult
    func noteState(of session: WCSession) -> (ready: Bool, reachable: Bool) {
        let ready = session.activationState == .activated
            && session.isPaired
            && session.isWatchAppInstalled
        let reachable = ready && session.isReachable
        lock.withLock {
            self.ready = ready
            self.reachable = reachable
        }
        return (ready, reachable)
    }

    /// Queues `update` as the application context, and as a live message too
    /// when `live`.
    func post(_ update: [String: Any], live: Bool) {
        lock.lock()
        pending = Self.keepingArtwork(of: pending, in: update)
        pendingLive = pendingLive || live
        let start = !draining
        draining = true
        lock.unlock()
        if start {
            queue.async { self.drain() }
        }
    }

    private func drain() {
        while let next = take() {
            let session = WCSession.default
            let state = noteState(of: session)
            guard state.ready else { continue }
            if next.live, state.reachable {
                session.sendMessage(next.update, replyHandler: nil) { error in
                    DromeDiagnostics.log("watch live message failed: \(error.localizedDescription)")
                }
            }
            do {
                try session.updateApplicationContext(next.update)
            } catch {
                DromeDiagnostics.log("watch context failed: \(error.localizedDescription)")
            }
        }
    }

    private func take() -> (update: [String: Any], live: Bool)? {
        lock.lock()
        defer { lock.unlock() }
        guard let update = pending else {
            draining = false
            return nil
        }
        let next = (update: update, live: pendingLive)
        pending = nil
        pendingLive = false
        return next
    }

    /// `newer`, still carrying the artwork of the update it replaces before
    /// that one went out: artwork is only sent once per song.
    private static func keepingArtwork(
        of older: [String: Any]?,
        in newer: [String: Any]
    ) -> [String: Any] {
        guard newer[WatchBridgeKey.artworkJPEG] == nil,
              let older,
              let artwork = older[WatchBridgeKey.artworkJPEG]
        else { return newer }
        var merged = newer
        merged[WatchBridgeKey.artworkJPEG] = artwork
        merged[WatchBridgeKey.artworkSongId] = older[WatchBridgeKey.artworkSongId]
        return merged
    }
}

/// Adjusts iPhone media volume for Watch remote buttons / crown helpers.
enum SystemVolumeController {
    private static let volumeView: MPVolumeView = {
        let view = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))
        view.showsRouteButton = false
        return view
    }()

    static func attachIfNeeded() {
        guard volumeView.superview == nil,
              let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        else { return }
        window.addSubview(volumeView)
    }

    static func adjust(by delta: Float) {
        attachIfNeeded()
        let current = AVAudioSession.sharedInstance().outputVolume
        setVolume(min(1, max(0, current + delta)))
    }

    private static func setVolume(_ value: Float) {
        attachIfNeeded()
        DispatchQueue.main.async {
            if let slider = volumeView.subviews.compactMap({ $0 as? UISlider }).first {
                slider.value = value
            }
        }
    }
}

import AVFoundation
import MediaPlayer
import UIKit

private extension UIImage {
    func watchJPEGThumbnail(maxSide: CGFloat) -> Data? {
        let longest = max(size.width, size.height)
        guard longest > 0 else { return nil }
        let scale = min(1, maxSide / longest)
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let rendered = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: target))
        }
        return rendered.jpegData(compressionQuality: 0.78)
    }
}
#endif
