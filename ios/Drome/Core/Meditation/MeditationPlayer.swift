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

/// Plays meditation sessions, streamed from Navidrome (or from the phone
/// when you've downloaded them).
///
/// A layered session runs its voice and background on two `AVPlayer`s that
/// are prerolled and started with `setRate(_:time:atHostTime:)` on the same
/// host-clock instant. Both render against the same audio clock, so they
/// stay together; if either runs dry or they drift more than ~50 ms, both
/// pause and restart in lockstep.
///
/// The voice level is continuous. Slider moves set a target; a 120 Hz ramp
/// glides the voice player's volume toward it with a ~45 ms time constant,
/// so a fast flick never steps or clicks and a slow drag lands exactly
/// where you leave it.
@MainActor
final class MeditationPlayer: ObservableObject {
    // MARK: Published state

    @Published private(set) var session: MeditationSession?
    @Published private(set) var isPlaying = false
    /// Loading or rebuffering the stream.
    @Published private(set) var isPreparing = false
    @Published var errorMessage: String?
    /// Slider position for layered sessions: 0 = background only, 1 = full voice.
    @Published private(set) var voiceLevel: Double = 1
    /// Set when the loaded session played to the end (the player shows a
    /// "well done" screen); cleared on the next play or seek.
    @Published private(set) var didFinish = false

    let clock = PlaybackClock()
    private(set) var position: TimeInterval = 0
    private(set) var duration: TimeInterval = 0

    static let skipSeconds: Double = 15

    /// Called before audio starts so other engines yield the session.
    var onWillStartPlayback: (() -> Void)?

    // MARK: Private

    private let library: MeditationLibrary
    private let client: SubsonicClient
    private let localFileURL: (String) -> URL?

    private let voicePlayer = AVPlayer()
    private let backgroundPlayer = AVPlayer()
    private var hasBackground = false
    private var voiceLength: TimeInterval = 0
    private var backgroundLength: TimeInterval = 0
    private var endedPlayers = Set<ObjectIdentifier>()

    private var loadGeneration = 0
    private var startGeneration = 0
    private var wantsToPlay = false
    private var rebuffering = false
    private var itemObservers: [NSKeyValueObservation] = []
    /// Items `openLayer` is still waiting on; it handles their failures.
    private var openingItems: Set<ObjectIdentifier> = []
    private var itemTokens: [NSObjectProtocol] = []

    private var tickTimer: Timer?
    private var lastTickPosition: TimeInterval?
    private var lastSave = Date.distantPast

    private var rampTimer: Timer?
    private var rampLastTime: CFTimeInterval = 0
    private var currentVoiceGain: Float = 1
    private var targetVoiceGain: Float = 1
    private var sleepGain: Float = 1
    private var levelSaveWork: DispatchWorkItem?

    private var notificationTokens: [NSObjectProtocol] = []
    private var resumeAfterInterruption = false
    private var interruptionBeganAt: Date?
    private var interruptionInvolvedCall = false
    private var artworkTask: Task<Void, Never>?
    private var artwork: MPMediaItemArtwork?
    private var commandsConfigured = false
    private var remoteTargets: [(MPRemoteCommand, Any)] = []
    #if os(iOS)
    private let callObserver = CXCallObserver()
    #endif

    init(library: MeditationLibrary, client: SubsonicClient, localFileURL: @escaping (String) -> URL?) {
        self.library = library
        self.client = client
        self.localFileURL = localFileURL
        for player in [voicePlayer, backgroundPlayer] {
            // Required for host-time starts; stalls are handled by hand.
            player.automaticallyWaitsToMinimizeStalling = false
            player.actionAtItemEnd = .pause
        }
        setupObservers()
    }

    private var players: [AVPlayer] {
        hasBackground ? [voicePlayer, backgroundPlayer] : [voicePlayer]
    }

    /// The layer whose clock is the session's clock: the longer one.
    private var leadPlayer: AVPlayer {
        hasBackground && backgroundLength > voiceLength ? backgroundPlayer : voicePlayer
    }

    // MARK: - Public transport

    /// Load a session and start it from its resume point (or `position`).
    /// A session with several lengths starts the preferred one unless
    /// `exactLength` (the player's length pill picked this one).
    func play(_ chosen: MeditationSession, from requested: TimeInterval? = nil, exactLength: Bool = false) {
        var next = chosen
        if chosen.hasLengths {
            if exactLength {
                library.rememberLength(chosen)
            } else if let session, chosen.isSameItem(as: session), voicePlayer.currentItem != nil {
                // Tapping the row of what's playing: keep the current length.
                next = session
            } else {
                next = library.preferredLength(of: chosen)
            }
        }
        if let session, session.id == next.id, voicePlayer.currentItem != nil {
            if didFinish && requested == nil {
                seek(to: 0)
            } else if let requested {
                seek(to: requested)
            }
            resume()
            return
        }
        saveProgress()
        teardownPlayback()
        loadGeneration += 1
        let gen = loadGeneration
        session = next
        didFinish = false
        isPreparing = true
        errorMessage = nil
        duration = next.duration
        position = 0
        clock.reset(duration: duration)
        voiceLevel = next.isLayered ? library.store.voiceLevel(for: next.id) : 1
        currentVoiceGain = Self.gain(forLevel: voiceLevel)
        targetVoiceGain = currentVoiceGain
        applyGains()
        wantsToPlay = true
        AudioFocus.shared.claim(.meditation)
        onWillStartPlayback?()
        setupRemoteCommands()
        loadArtwork(for: next)
        updateNowPlaying()

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.load(next, generation: gen)
                guard gen == self.loadGeneration else { return }
                let start = requested ?? self.resumePoint(for: next)
                self.position = start
                self.clock.set(elapsed: start, duration: self.duration, playing: false)
                if self.wantsToPlay {
                    await self.startSynced(at: start)
                } else {
                    self.isPreparing = false
                    self.updateNowPlaying()
                }
            } catch {
                guard gen == self.loadGeneration else { return }
                self.isPreparing = false
                self.wantsToPlay = false
                self.errorMessage = "Couldn't load this session: \(error.localizedDescription)"
                DromeDiagnostics.log("meditation load failed: \(error.localizedDescription)")
            }
        }
    }

    func playPause() {
        if wantsToPlay || isPlaying { pause() } else { resume() }
    }

    func resume() {
        guard let session else { return }
        AudioFocus.shared.claim(.meditation)
        onWillStartPlayback?()
        wantsToPlay = true
        resumeAfterInterruption = false
        guard voicePlayer.currentItem != nil else {
            // A failed load tries again; a load in flight starts on its own.
            if !isPreparing { play(session) }
            return
        }
        if didFinish || position >= duration - 0.5 {
            position = 0
            didFinish = false
        }
        Task { await startSynced(at: position) }
    }

    func pause() {
        wantsToPlay = false
        resumeAfterInterruption = false
        rebuffering = false
        startGeneration += 1
        if isPlaying { position = currentPosition() }
        players.forEach { $0.pause() }
        isPlaying = false
        isPreparing = false
        clock.set(elapsed: position, duration: duration, playing: false)
        stopTick()
        saveProgress()
        updateNowPlaying()
    }

    /// Unload the session (another engine took over, or the user closed it).
    func stop() {
        guard session != nil else {
            AudioFocus.shared.release(.meditation)
            AudioFocus.shared.forgetLastOwner(.meditation)
            return
        }
        saveProgress()
        loadGeneration += 1
        teardownPlayback()
        session = nil
        isPreparing = false
        didFinish = false
        position = 0
        duration = 0
        clock.reset()
        artworkTask?.cancel()
        artwork = nil
        AudioFocus.shared.release(.meditation)
        AudioFocus.shared.forgetLastOwner(.meditation)
        if AudioFocus.shared.owner == .none {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
    }

    func seek(to time: TimeInterval) {
        guard session != nil else { return }
        let target = max(0, min(time, max(0, duration - 0.25)))
        didFinish = false
        position = target
        lastTickPosition = nil
        if isPlaying || (wantsToPlay && voicePlayer.currentItem != nil) {
            Task { await startSynced(at: target) }
        } else {
            clock.set(elapsed: target, duration: duration, playing: false)
            updateNowPlaying()
        }
        saveProgress()
    }

    func skipForward() { seek(to: currentPosition() + Self.skipSeconds) }
    func skipBackward() { seek(to: currentPosition() - Self.skipSeconds) }

    /// Sleep-timer fade (1 = normal volume).
    func setSleepFadeGain(_ gain: Float) {
        sleepGain = max(0, min(1, gain))
        applyGains()
    }

    // MARK: - Voice level

    /// Perceptual taper: equal slider travel sounds like equal change in
    /// loudness instead of everything happening in the top tenth.
    nonisolated static func gain(forLevel level: Double) -> Float {
        let v = max(0, min(1, level))
        return Float(v * v)
    }

    func setVoiceLevel(_ level: Double) {
        let clamped = max(0, min(1, level))
        voiceLevel = clamped
        targetVoiceGain = Self.gain(forLevel: clamped)
        startRamp()
        levelSaveWork?.cancel()
        guard let id = session?.id else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.library.store.setVoiceLevel(clamped, for: id) }
        }
        levelSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func startRamp() {
        guard rampTimer == nil else { return }
        rampLastTime = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.rampStep() }
        }
        RunLoop.main.add(timer, forMode: .common)
        rampTimer = timer
    }

    private func rampStep() {
        let now = CACurrentMediaTime()
        let dt = max(0.001, min(0.05, now - rampLastTime))
        rampLastTime = now
        let tau = 0.045
        let alpha = Float(1 - exp(-dt / tau))
        let diff = targetVoiceGain - currentVoiceGain
        if abs(diff) < 0.0004 {
            currentVoiceGain = targetVoiceGain
            rampTimer?.invalidate()
            rampTimer = nil
        } else {
            currentVoiceGain += diff * alpha
        }
        applyGains()
    }

    private func applyGains() {
        let layered = session?.isLayered == true
        voicePlayer.volume = (layered ? currentVoiceGain : 1) * sleepGain
        backgroundPlayer.volume = sleepGain
    }

    // MARK: - Loading

    /// Phone copy when downloaded, otherwise the Navidrome stream. Formats
    /// iOS can't decode (Ogg, Opus, WMA, …) come as server-made MP3, like
    /// music does; `transcode` forces that for a file that failed as-is.
    private func address(for song: Song, transcode: Bool = false) -> URL? {
        if !transcode, let local = localFileURL(song.id), FileManager.default.fileExists(atPath: local.path) {
            return local
        }
        if transcode || !TrackLoaderMath.playsNatively(suffix: song.suffix, contentType: song.contentType) {
            return client.streamURL(songId: song.id, format: "mp3", maxBitRate: 320,
                                    estimateContentLength: true)
        }
        return client.streamURL(songId: song.id)
    }

    private func load(_ session: MeditationSession, generation gen: Int) async throws {
        guard let voiceSong = session.voice else { throw MeditationError.empty }
        let voiceItem: AVPlayerItem
        do {
            voiceItem = try await openLayer(voiceSong, player: voicePlayer, generation: gen)
        } catch MeditationError.superseded {
            return
        }
        guard gen == loadGeneration else { return }
        var backgroundItem: AVPlayerItem?
        if let backgroundSong = session.background {
            do {
                backgroundItem = try await openLayer(backgroundSong, player: backgroundPlayer, generation: gen)
            } catch MeditationError.superseded {
                return
            } catch {
                // The guided voice still works without its background bed.
                DromeDiagnostics.log("meditation background failed, playing voice only: \(error.localizedDescription)")
                backgroundPlayer.replaceCurrentItem(with: nil)
            }
        }
        guard gen == loadGeneration else { return }
        hasBackground = backgroundItem != nil
        voiceLength = Self.seconds(voiceItem.duration) ?? TimeInterval(voiceSong.duration ?? 0)
        backgroundLength = backgroundItem.flatMap { Self.seconds($0.duration) }
            ?? (backgroundItem == nil ? 0 : TimeInterval(session.background?.duration ?? 0))
        let longest = max(voiceLength, backgroundLength)
        if longest > 0 { duration = longest }
        clock.reset(duration: duration)
    }

    /// Put `song` on `player` and wait until it can play. A file that fails
    /// as-is is tried once more as server-made MP3.
    private func openLayer(_ song: Song, player: AVPlayer, generation gen: Int) async throws -> AVPlayerItem {
        var lastError: Error = MeditationError.empty
        for transcode in [false, true] {
            guard let url = address(for: song, transcode: transcode) else { continue }
            let item = AVPlayerItem(url: url)
            item.preferredForwardBufferDuration = 30
            player.replaceCurrentItem(with: item)
            observe(item, player: player)
            openingItems.insert(ObjectIdentifier(item))
            defer { openingItems.remove(ObjectIdentifier(item)) }
            do {
                try await Self.waitUntilReady(item)
                return item
            } catch {
                guard gen == loadGeneration else { throw MeditationError.superseded }
                lastError = error
                let format = transcode ? "mp3" : (song.suffix ?? "?")
                DromeDiagnostics.log("meditation «\(song.title)» (\(format)) failed: \(error.localizedDescription)")
                if case MeditationError.timedOut = error { break }
            }
        }
        throw lastError
    }

    private nonisolated static func seconds(_ time: CMTime) -> TimeInterval? {
        let value = CMTimeGetSeconds(time)
        return value.isFinite && value > 0 ? value : nil
    }

    private static func waitUntilReady(_ item: AVPlayerItem) async throws {
        for _ in 0..<600 {
            switch item.status {
            case .readyToPlay: return
            case .failed: throw item.error ?? MeditationError.notAudio
            default: try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        throw MeditationError.timedOut
    }

    private func observe(_ item: AVPlayerItem, player: AVPlayer) {
        let id = ObjectIdentifier(player)
        itemTokens.append(NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.layerEnded(id) }
        })
        itemTokens.append(NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.layerStalled() }
        })
        itemObservers.append(item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let message = item.error?.localizedDescription ?? "Playback failed."
            Task { @MainActor [weak self] in
                guard let self, self.voicePlayer.currentItem === item || self.backgroundPlayer.currentItem === item else { return }
                // `openLayer` handles failures while it opens a file (and may
                // retry as MP3), so don't stop playback under it.
                guard !self.openingItems.contains(ObjectIdentifier(item)) else { return }
                self.errorMessage = "Couldn't play this session: \(message)"
                self.pause()
            }
        })
    }

    // MARK: - Synced start

    /// Seek every layer to `time`, preroll, then start them all on one
    /// host-clock instant.
    private func startSynced(at time: TimeInterval) async {
        guard voicePlayer.currentItem != nil else { return }
        startGeneration += 1
        let gen = startGeneration
        activateAudioSession()
        players.forEach { $0.pause() }
        stopTick()
        isPlaying = false
        isPreparing = true
        endedPlayers = []
        position = time
        clock.set(elapsed: time, duration: duration, playing: false)

        // A seek during the first load: wait for the streams to open.
        for player in players {
            guard let item = player.currentItem else { return }
            do { try await Self.waitUntilReady(item) } catch { return }
        }
        guard gen == startGeneration, wantsToPlay else { return }

        let target = CMTime(seconds: time, preferredTimescale: 600)
        await withTaskGroup(of: Void.self) { group in
            for player in players {
                let length = player === voicePlayer ? voiceLength : backgroundLength
                // A shorter layer that's already over just waits at its end.
                let layerTarget = length > 0 && time >= length
                    ? CMTime(seconds: max(0, length - 0.05), preferredTimescale: 600)
                    : target
                group.addTask { @MainActor in
                    _ = await player.seek(to: layerTarget, toleranceBefore: .zero, toleranceAfter: .zero)
                }
            }
        }
        guard gen == startGeneration, wantsToPlay else { return }

        // Wait for enough buffer on every layer (a downloaded file is instant).
        for _ in 0..<400 {
            let ready = players.allSatisfy { $0.currentItem?.isPlaybackLikelyToKeepUp == true }
            if ready { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard gen == startGeneration, wantsToPlay else { return }
        }
        for player in players {
            _ = await player.preroll(atRate: 1)
        }
        guard gen == startGeneration, wantsToPlay else { return }

        applyGains()
        let host = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(value: 1, timescale: 10))
        for player in players {
            let length = player === voicePlayer ? voiceLength : backgroundLength
            if length > 0 && time >= length - 0.1 {
                endedPlayers.insert(ObjectIdentifier(player))
                continue
            }
            player.setRate(1, time: .invalid, atHostTime: host)
        }
        rebuffering = false
        isPreparing = false
        isPlaying = true
        didFinish = false
        lastTickPosition = time
        clock.set(elapsed: time, duration: duration, playing: true)
        startTick()
        updateNowPlaying()
    }

    private func layerStalled() {
        guard isPlaying, !rebuffering else { return }
        DromeDiagnostics.logPlayer("meditation stalled → resync")
        rebuffering = true
        let at = currentPosition()
        Task { await startSynced(at: at) }
    }

    private func layerEnded(_ id: ObjectIdentifier) {
        guard isPlaying else { return }
        endedPlayers.insert(id)
        let all = Set(players.map(ObjectIdentifier.init))
        if endedPlayers.isSuperset(of: all) || id == ObjectIdentifier(leadPlayer) {
            finishSession()
        }
    }

    private func teardownPlayback() {
        wantsToPlay = false
        startGeneration += 1
        players.forEach { $0.pause() }
        voicePlayer.replaceCurrentItem(with: nil)
        backgroundPlayer.replaceCurrentItem(with: nil)
        itemObservers.removeAll()
        itemTokens.forEach(NotificationCenter.default.removeObserver)
        itemTokens.removeAll()
        hasBackground = false
        voiceLength = 0
        backgroundLength = 0
        endedPlayers = []
        isPlaying = false
        rebuffering = false
        stopTick()
        rampTimer?.invalidate()
        rampTimer = nil
    }

    private func currentPosition() -> TimeInterval {
        guard isPlaying, let seconds = Self.seconds(leadPlayer.currentTime()) else { return position }
        return min(duration, seconds)
    }

    private func finishSession() {
        startGeneration += 1
        players.forEach { $0.pause() }
        stopTick()
        wantsToPlay = false
        isPlaying = false
        if let session {
            if let last = lastTickPosition { library.store.addListening(seconds: max(0, duration - last)) }
            library.store.setProgress(
                MeditationProgress(position: duration, duration: duration, updatedAt: Date(), finished: true),
                for: session.id)
            library.store.noteFinished()
            library.noteChanged()
        }
        lastTickPosition = nil
        position = duration
        didFinish = true
        clock.set(elapsed: duration, duration: duration, playing: false)
        updateNowPlaying()
    }

    private func resumePoint(for session: MeditationSession) -> TimeInterval {
        guard let saved = library.store.progress(for: session.id), !saved.finished,
              saved.position > 30, saved.position < session.duration - 30 else { return 0 }
        // A session left days ago starts fresh, like sitting down again.
        guard Date().timeIntervalSince(saved.updatedAt) < 3 * 24 * 3600 else { return 0 }
        return saved.position
    }

    // MARK: - Ticking & progress

    private func startTick() {
        guard tickTimer == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    private func stopTick() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    private func tick() {
        guard isPlaying else { return }
        let now = currentPosition()
        if let last = lastTickPosition {
            let delta = now - last
            if delta > 0, delta < 3 { library.store.addListening(seconds: delta) }
        }
        lastTickPosition = now
        position = now
        clock.set(elapsed: now, duration: duration, playing: true)
        checkDrift(at: now)
        if Date().timeIntervalSince(lastSave) > 5 {
            saveProgress()
            updateNowPlayingElapsed()
        }
    }

    /// Two layers playing apart by more than ~50 ms: restart them together.
    private func checkDrift(at now: TimeInterval) {
        guard hasBackground, !rebuffering,
              now < min(voiceLength, backgroundLength) - 1,
              let voice = Self.seconds(voicePlayer.currentTime()),
              let background = Self.seconds(backgroundPlayer.currentTime()),
              abs(voice - background) > 0.05 else { return }
        DromeDiagnostics.logPlayer(String(format: "meditation layers drifted %.0f ms → resync", abs(voice - background) * 1000))
        rebuffering = true
        Task { await startSynced(at: now) }
    }

    private func saveProgress() {
        guard let session, voicePlayer.currentItem != nil, !didFinish else { return }
        lastSave = Date()
        let pos = currentPosition()
        guard pos > 1 else { return }
        library.store.setProgress(
            MeditationProgress(position: pos, duration: duration, updatedAt: Date(), finished: false),
            for: session.id)
        library.noteChanged()
    }

    // MARK: - Audio session & interruptions

    private func activateAudioSession() {
        #if os(iOS)
        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(.playback, mode: .default, options: [])
            try audioSession.setActive(true, options: [])
        } catch {
            DromeDiagnostics.log("meditation session error: \(error.localizedDescription)")
        }
        #endif
    }

    private func setupObservers() {
        #if os(iOS)
        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            let info = note.userInfo
            MainActor.assumeIsolated { self?.handleInterruption(info) }
        })
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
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
            guard AudioFocus.shared.isOwner(.meditation), wantsToPlay || isPlaying else { return }
            position = currentPosition()
            resumeAfterInterruption = true
            interruptionBeganAt = Date()
            interruptionInvolvedCall = !callObserver.calls.isEmpty
            wantsToPlay = false
            startGeneration += 1
            players.forEach { $0.pause() }
            isPlaying = false
            stopTick()
            clock.set(elapsed: position, duration: duration, playing: false)
            saveProgress()
            updateNowPlaying()
        case .ended:
            let options = (info[AVAudioSessionInterruptionOptionKey] as? UInt)
                .map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
            let length = interruptionBeganAt.map { Date().timeIntervalSince($0) } ?? 0
            let involvedCall = interruptionInvolvedCall || !callObserver.calls.isEmpty
            let allowed = PlaybackResilience.shouldResumeAfterInterruption(
                duration: length,
                involvedCall: involvedCall,
                appActive: UIApplication.shared.applicationState == .active,
                routeDisconnected: false)
            let resume = resumeAfterInterruption && options.contains(.shouldResume)
                && allowed && AudioFocus.shared.isOwner(.meditation) && session != nil
            resumeAfterInterruption = false
            interruptionBeganAt = nil
            interruptionInvolvedCall = false
            if resume { self.resume() }
        @unknown default:
            break
        }
    }

    private func handleRouteChange(_ info: [AnyHashable: Any]?) {
        guard let info,
              let raw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        if reason == .oldDeviceUnavailable,
           let previous = info[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription {
            let before = previous.outputs.map(\.portType.rawValue)
            let now = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue)
            // Headphones came out: pause instead of playing out loud.
            if PlaybackResilience.shouldPauseWhenRouteLost(previousOutputs: before, currentOutputs: now),
               wantsToPlay || isPlaying {
                pause()
                return
            }
        }
        // A new output can land the two players a little apart; realign.
        if isPlaying, hasBackground, reason == .newDeviceAvailable || reason == .oldDeviceUnavailable {
            let at = currentPosition()
            Task { await startSynced(at: at) }
        }
    }
    #endif

    // MARK: - Now Playing / remote commands

    private func updateNowPlaying() {
        #if os(iOS)
        guard AudioFocus.shared.isOwner(.meditation), let session else { return }
        var info: [String: Any] = [:]
        info[MPMediaItemPropertyTitle] = session.title
        info[MPMediaItemPropertyArtist] = session.displayTeacher ?? session.packTitle
        info[MPMediaItemPropertyAlbumTitle] = session.packTitle
        info[MPMediaItemPropertyPlaybackDuration] = duration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentPosition()
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #endif
    }

    private func updateNowPlayingElapsed() {
        #if os(iOS)
        guard AudioFocus.shared.isOwner(.meditation),
              var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentPosition()
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #endif
    }

    private func loadArtwork(for session: MeditationSession) {
        artworkTask?.cancel()
        artwork = nil
        // The track's own art first, then the album's.
        let urls = library.artCandidates(for: session)
            .compactMap { client.coverArtURL(id: $0, size: 1024, preferFullSize: true) }
        guard !urls.isEmpty else { return }
        artworkTask = Task { [weak self] in
            var chosen: UIImage?
            for url in urls {
                guard let self else { return }
                // ImageLoader falls back to catalogue art when the server has none.
                #if os(tvOS)
                let image = await ImageLoader.shared.image(for: url)
                #else
                // No lock-screen art beats Navidrome's grey record stand-in.
                let image = await NavidromePlaceholderArt.shared.realImage(at: url, client: self.client)
                #endif
                guard !Task.isCancelled else { return }
                if let image {
                    chosen = image
                    break
                }
            }
            guard let image = chosen else { return }
            let art = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            guard let self, !Task.isCancelled, self.session?.id == session.id else { return }
            self.artwork = art
            self.updateNowPlaying()
        }
    }

    private func setupRemoteCommands() {
        #if os(iOS)
        guard !commandsConfigured else { return }
        commandsConfigured = true
        let center = MPRemoteCommandCenter.shared()
        func add(_ command: MPRemoteCommand,
                 owner: Bool = true,
                 _ work: @escaping @MainActor (MeditationPlayer, MPRemoteCommandEvent) -> Void) {
            let token = command.addTarget { [weak self] event in
                let allowed = owner
                    ? AudioFocus.shared.isOwner(.meditation)
                    : AudioFocus.shared.allowsRemotePlayback(for: .meditation)
                guard allowed, let self, self.session != nil else { return .commandFailed }
                if Thread.isMainThread {
                    MainActor.assumeIsolated { work(self, event) }
                } else {
                    Task { @MainActor in work(self, event) }
                }
                return .success
            }
            remoteTargets.append((command, token))
        }
        add(center.playCommand, owner: false) { player, _ in player.resume() }
        add(center.pauseCommand) { player, _ in player.pause() }
        add(center.togglePlayPauseCommand, owner: false) { player, _ in player.playPause() }
        add(center.skipForwardCommand) { player, _ in player.skipForward() }
        add(center.skipBackwardCommand) { player, _ in player.skipBackward() }
        add(center.nextTrackCommand) { player, _ in player.skipForward() }
        add(center.previousTrackCommand) { player, _ in player.skipBackward() }
        add(center.changePlaybackPositionCommand) { player, event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return }
            player.seek(to: event.positionTime)
        }
        AudioFocus.shared.applyRemoteCommandSurface()
        #endif
    }

    func shutdown() {
        stop()
        for (command, token) in remoteTargets { command.removeTarget(token) }
        remoteTargets.removeAll()
        commandsConfigured = false
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
        notificationTokens.removeAll()
        rampTimer?.invalidate()
        rampTimer = nil
    }
}

enum MeditationError: LocalizedError {
    case empty
    case notAudio
    case timedOut
    /// A newer session started while this one was opening.
    case superseded

    var errorDescription: String? {
        switch self {
        case .empty: return "This session has no audio files."
        case .notAudio: return "The server sent something that isn't audio."
        case .timedOut: return "The server took too long to start the stream."
        case .superseded: return "Another session started."
        }
    }
}
