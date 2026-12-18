import AVFoundation
import Combine
import Foundation
import MediaPlayer
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
#if os(iOS)
import CallKit
#endif

/// Internet radio: Navidrome's station list (`getInternetRadioStations`),
/// plus whatever the Radio page hands it to play (stations saved on the
/// phone, directory previews).
///
/// Live streams don't seek or resume mid-stream: pausing drops the
/// connection and Play reconnects at the live edge, like a real radio. Shows
/// the song title stations send in their stream (ICY "StreamTitle").
@MainActor
final class RadioPlayer: NSObject, ObservableObject {
    @Published private(set) var stations: [InternetRadioStation] = []
    @Published private(set) var isLoadingStations = false
    @Published private(set) var stationsError: String?
    @Published private(set) var current: InternetRadioStation?
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    /// "Artist - Title" from the stream, when the station sends it.
    @Published private(set) var streamTitle: String?
    @Published var errorMessage: String?
    @Published private(set) var recentIDs: [String] = []

    var onWillStartPlayback: (() -> Void)?

    /// Which server's stations these are; the Radio page keeps the phone's
    /// saved stations per server under the same key.
    let serverKey: String

    private let client: SubsonicClient
    private let player = AVPlayer()
    private var observers: [NSKeyValueObservation] = []
    private var tokens: [NSObjectProtocol] = []
    private var itemObservers: [NSKeyValueObservation] = []
    private var metadataOutput: AVPlayerItemMetadataOutput?
    private var wantsToPlay = false
    private var retryCount = 0
    private var retryTask: Task<Void, Never>?
    private var generation = 0
    private var streamStartedAt: Date?
    private var remoteTargets: [(MPRemoteCommand, Any)] = []
    private var interruptionBeganAt: Date?
    private var interruptionInvolvedCall = false
    private var resumeAfterInterruption = false
    private let recentsKey: String
    private let recentSnapshotsKey: String
    /// What each recent station was when played, by id: directory previews
    /// and phone-saved stations aren't in the server's list to look up.
    private var recentSnapshots: [String: InternetRadioStation]
    private static let recentLimit = 8
    #if os(iOS)
    private let callObserver = CXCallObserver()
    #endif

    init(client: SubsonicClient, serverKey: String) {
        self.client = client
        self.serverKey = serverKey
        recentsKey = "radio.recent.\(serverKey)"
        recentSnapshotsKey = "radio.recentStations.\(serverKey)"
        recentIDs = UserDefaults.standard.stringArray(forKey: recentsKey) ?? []
        recentSnapshots = UserDefaults.standard.data(forKey: recentSnapshotsKey)
            .flatMap { try? JSONDecoder().decode([String: InternetRadioStation].self, from: $0) } ?? [:]
        super.init()
        player.automaticallyWaitsToMinimizeStalling = true
        setupObservers()
    }

    // MARK: Stations

    func refreshStations() async {
        isLoadingStations = true
        defer { isLoadingStations = false }
        do {
            stations = try await client.internetRadioStations()
                .filter { $0.streamURL != nil }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            stationsError = nil
        } catch {
            stationsError = error.localizedDescription
        }
    }

    /// Recently played, newest first: the server's current copy when it has
    /// the station, else the station as it was played.
    var recentStations: [InternetRadioStation] {
        let byID = Dictionary(stations.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return recentIDs.compactMap { byID[$0] ?? recentSnapshots[$0] }
    }

    /// Drops stations from Recently played (removed, or swiped away).
    func forgetRecent(_ ids: Set<String>) {
        guard !ids.isDisjoint(with: recentIDs) else { return }
        recentIDs.removeAll { ids.contains($0) }
        saveRecents()
    }

    /// Adds a station to Navidrome's list. Navidrome only lets admins do this.
    func addStation(name: String, streamURL: String, homePage: String?) async throws {
        try await client.createInternetRadioStation(name: name, streamURL: streamURL, homePageURL: homePage)
        await refreshStations()
    }

    /// Removes a station from Navidrome's list (admins only).
    func deleteStation(_ station: InternetRadioStation) async throws {
        try await client.deleteInternetRadioStation(id: station.id)
        if current?.id == station.id { stop() }
        forgetRecent([station.id])
        await refreshStations()
    }

    // MARK: Transport

    func play(_ station: InternetRadioStation) {
        guard let url = station.streamURL else {
            errorMessage = "This station has no stream address."
            return
        }
        generation += 1
        let gen = generation
        retryTask?.cancel()
        retryCount = 0
        current = station
        streamTitle = nil
        errorMessage = nil
        wantsToPlay = true
        isBuffering = true
        noteRecent(station)
        AudioFocus.shared.claim(.radio)
        onWillStartPlayback?()
        activateAudioSession()
        setupRemoteCommands()
        updateNowPlaying()
        Task { @MainActor [weak self] in
            let resolved = await Self.resolvePlaylist(url)
            guard let self, gen == self.generation else { return }
            self.startStream(resolved)
        }
    }

    func playPause() {
        if wantsToPlay { pause() } else { resume() }
    }

    func resume() {
        guard let current else { return }
        play(current)
    }

    /// Live radio: drop the connection so Play rejoins at "now".
    /// Sleep-timer fade (1 = normal volume).
    func setSleepFadeGain(_ gain: Float) {
        player.volume = max(0, min(1, gain))
    }

    func pause() {
        wantsToPlay = false
        retryTask?.cancel()
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        isBuffering = false
        updateNowPlaying()
    }

    func stop() {
        guard current != nil || player.currentItem != nil else {
            AudioFocus.shared.release(.radio)
            AudioFocus.shared.forgetLastOwner(.radio)
            return
        }
        generation += 1
        pause()
        current = nil
        streamTitle = nil
        AudioFocus.shared.release(.radio)
        AudioFocus.shared.forgetLastOwner(.radio)
        if AudioFocus.shared.owner == .none {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
    }

    // MARK: Stream

    private func startStream(_ url: URL) {
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 8
        let output = AVPlayerItemMetadataOutput(identifiers: nil)
        output.setDelegate(self, queue: .main)
        item.add(output)
        metadataOutput = output
        let started = Date()
        streamStartedAt = started
        itemObservers = [
            item.observe(\.status, options: [.new]) { [weak self] item, _ in
                Task { @MainActor [weak self] in
                    guard let self, item === self.player.currentItem else { return }
                    switch item.status {
                    case .failed:
                        self.handleFailure(item.error?.localizedDescription ?? "Stream failed")
                    case .readyToPlay:
                        DromeDiagnostics.log(String(
                            format: "radio ready after %.1fs, %.1fs buffered",
                            Date().timeIntervalSince(started), Self.bufferedSeconds(item)))
                        self.startWhenReady(item)
                    default:
                        break
                    }
                }
            },
        ]
        // Don't play until the item is ready. AVFoundation opens a live stream
        // more than once while it works out the format, and every Icecast
        // connection starts with the same few seconds of recent audio — playing
        // the first connection's bytes and then the second's is heard as the
        // opening second repeating.
        player.pause()
        player.replaceCurrentItem(with: item)
        DromeDiagnostics.log("radio «\(current?.name ?? "?")» \(url.host ?? "?")")
        // Belt and braces: if readiness never reports, let AVPlayer try anyway.
        let gen = generation
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard let self, gen == self.generation, item === self.player.currentItem,
                  item.status == .unknown else { return }
            DromeDiagnostics.log("radio not ready after 10s → play anyway")
            self.startWhenReady(item)
        }
    }

    private func startWhenReady(_ item: AVPlayerItem) {
        guard wantsToPlay, item === player.currentItem, player.rate == 0 else { return }
        player.play()
    }

    nonisolated static func bufferedSeconds(_ item: AVPlayerItem) -> Double {
        item.loadedTimeRanges.map { $0.timeRangeValue.duration.seconds }.max() ?? 0
    }

    private func handleFailure(_ message: String) {
        guard wantsToPlay, let current else { return }
        DromeDiagnostics.log("radio failed: \(message) retry=\(retryCount)")
        guard retryCount < 3 else {
            errorMessage = "Can't reach \(current.name) right now."
            pause()
            return
        }
        retryCount += 1
        let delay = UInt64(retryCount * 2) * 1_000_000_000
        let gen = generation
        retryTask?.cancel()
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self, !Task.isCancelled, gen == self.generation, self.wantsToPlay,
                  let url = self.current?.streamURL else { return }
            let resolved = await Self.resolvePlaylist(url)
            guard gen == self.generation else { return }
            self.startStream(resolved)
        }
    }

    /// Station links are often .pls / .m3u playlists that AVPlayer can't open.
    nonisolated static func resolvePlaylist(_ url: URL) async -> URL {
        let ext = url.pathExtension.lowercased()
        guard ext == "pls" || ext == "m3u" else { return url }
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
        else { return url }
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            var candidate = line
            if ext == "pls" {
                guard line.lowercased().hasPrefix("file"), let eq = line.firstIndex(of: "=") else { continue }
                candidate = String(line[line.index(after: eq)...])
            } else if line.hasPrefix("#") || line.isEmpty {
                continue
            }
            if let found = URL(string: candidate.trimmingCharacters(in: .whitespaces)),
               found.scheme?.hasPrefix("http") == true {
                return found
            }
        }
        return url
    }

    private func noteRecent(_ station: InternetRadioStation) {
        var list = recentIDs.filter { $0 != station.id }
        list.insert(station.id, at: 0)
        recentIDs = Array(list.prefix(Self.recentLimit))
        recentSnapshots[station.id] = station
        saveRecents()
    }

    private func saveRecents() {
        let kept = Set(recentIDs)
        recentSnapshots = recentSnapshots.filter { kept.contains($0.key) }
        UserDefaults.standard.set(recentIDs, forKey: recentsKey)
        if let data = try? JSONEncoder().encode(recentSnapshots) {
            UserDefaults.standard.set(data, forKey: recentSnapshotsKey)
        }
    }

    // MARK: Observers

    private func setupObservers() {
        observers.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isPlaying = status == .playing
                // Paused-until-ready counts as tuning in too.
                self.isBuffering = self.wantsToPlay && status != .playing
                if self.wantsToPlay, let started = self.streamStartedAt,
                   Date().timeIntervalSince(started) < 30, let item = player.currentItem {
                    DromeDiagnostics.log(String(
                        format: "radio %@ at %.1fs (pos %.1fs, %.1fs buffered)",
                        status == .playing ? "playing" : (status == .paused ? "paused" : "stalled"),
                        Date().timeIntervalSince(started), item.currentTime().seconds,
                        Self.bufferedSeconds(item)))
                }
                if status == .playing { self.retryCount = 0 }
                self.updateNowPlaying()
            }
        })
        let center = NotificationCenter.default
        tokens.append(center.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let item = note.object as? AVPlayerItem
            MainActor.assumeIsolated {
                guard let self, item === self.player.currentItem else { return }
                self.handleFailure("stream dropped")
            }
        })
        tokens.append(center.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let item = note.object as? AVPlayerItem
            MainActor.assumeIsolated {
                // A live stream "ending" means the server hung up — reconnect.
                guard let self, item === self.player.currentItem else { return }
                self.handleFailure("stream ended")
            }
        })
        #if os(iOS)
        tokens.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            let info = note.userInfo
            MainActor.assumeIsolated { self?.handleInterruption(info) }
        })
        tokens.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            let info = note.userInfo
            MainActor.assumeIsolated { self?.handleRouteChange(info) }
        })
        #endif
    }

    #if os(iOS)
    private func handleInterruption(_ info: [AnyHashable: Any]?) {
        guard let info,
              let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            guard wantsToPlay else { return }
            resumeAfterInterruption = true
            interruptionBeganAt = Date()
            interruptionInvolvedCall = !callObserver.calls.isEmpty
            pause()
        case .ended:
            let options = (info[AVAudioSessionInterruptionOptionKey] as? UInt)
                .map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
            let duration = interruptionBeganAt.map { Date().timeIntervalSince($0) } ?? 0
            let allowed = PlaybackResilience.shouldResumeAfterInterruption(
                duration: duration,
                involvedCall: interruptionInvolvedCall || !callObserver.calls.isEmpty,
                appActive: UIApplication.shared.applicationState == .active,
                routeDisconnected: false)
            let resume = resumeAfterInterruption && options.contains(.shouldResume)
                && allowed && AudioFocus.shared.isOwner(.radio)
            resumeAfterInterruption = false
            interruptionBeganAt = nil
            if resume { self.resume() }
        @unknown default:
            break
        }
    }

    private func handleRouteChange(_ info: [AnyHashable: Any]?) {
        guard let info,
              let raw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable,
              let previous = info[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
        else { return }
        let before = previous.outputs.map(\.portType.rawValue)
        let now = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue)
        if PlaybackResilience.shouldPauseWhenRouteLost(previousOutputs: before, currentOutputs: now),
           wantsToPlay {
            pause()
        }
    }
    #endif

    private func activateAudioSession() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [])
        try? session.setActive(true, options: [])
        #endif
    }

    // MARK: Now Playing

    private func updateNowPlaying() {
        #if os(iOS)
        guard AudioFocus.shared.isOwner(.radio), let current else { return }
        var info: [String: Any] = [:]
        if let streamTitle, !streamTitle.isEmpty {
            info[MPMediaItemPropertyTitle] = streamTitle
            info[MPMediaItemPropertyArtist] = current.name
        } else {
            info[MPMediaItemPropertyTitle] = current.name
            info[MPMediaItemPropertyArtist] = "Live radio"
        }
        info[MPNowPlayingInfoPropertyIsLiveStream] = true
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        if let logo = RadioLogos.shared.cachedLogo(for: current) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: logo.size) { _ in logo }
        } else if logoLookupFor != current.streamUrl {
            // Look the logo up once, then redraw the lock screen with it.
            logoLookupFor = current.streamUrl
            let station = current
            Task { @MainActor [weak self] in
                guard await RadioLogos.shared.logo(for: station) != nil,
                      self?.current?.streamUrl == station.streamUrl else { return }
                self?.updateNowPlaying()
            }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #endif
    }
    private var logoLookupFor: String?

    private func setupRemoteCommands() {
        #if os(iOS)
        guard remoteTargets.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        func add(_ command: MPRemoteCommand, owner: Bool, _ work: @escaping @MainActor (RadioPlayer) -> Void) {
            let token = command.addTarget { [weak self] _ in
                let allowed = owner
                    ? AudioFocus.shared.isOwner(.radio)
                    : AudioFocus.shared.allowsRemotePlayback(for: .radio)
                guard allowed, let self else { return .commandFailed }
                if Thread.isMainThread {
                    MainActor.assumeIsolated { work(self) }
                } else {
                    Task { @MainActor in work(self) }
                }
                return .success
            }
            remoteTargets.append((command, token))
        }
        add(center.playCommand, owner: false) { $0.resume() }
        add(center.pauseCommand, owner: true) { $0.pause() }
        add(center.togglePlayPauseCommand, owner: false) { $0.playPause() }
        AudioFocus.shared.applyRemoteCommandSurface()
        #endif
    }

    func shutdown() {
        stop()
        for (command, token) in remoteTargets { command.removeTarget(token) }
        remoteTargets.removeAll()
        tokens.forEach(NotificationCenter.default.removeObserver)
        tokens.removeAll()
        observers.removeAll()
    }
}

extension RadioPlayer: AVPlayerItemMetadataOutputPushDelegate {
    nonisolated func metadataOutput(
        _ output: AVPlayerItemMetadataOutput,
        didOutputTimedMetadataGroups groups: [AVTimedMetadataGroup],
        from track: AVPlayerItemTrack?
    ) {
        let items = groups.flatMap(\.items)
        Task { @MainActor [weak self] in
            var title: String?
            for item in items {
                let isTitle = item.commonKey == .commonKeyTitle
                    || item.identifier == .icyMetadataStreamTitle
                guard isTitle, let value = try? await item.load(.stringValue) else { continue }
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { title = trimmed }
            }
            guard let self, let title, title != self.streamTitle else { return }
            self.streamTitle = title
            self.updateNowPlaying()
        }
    }
}
