import AVFoundation
import Combine
import Foundation
import MediaPlayer
import UIKit
#if os(iOS)
import CallKit
#endif

/// Plays meditation sessions.
///
/// Sessions are downloaded first (they're short, and it makes them work
/// offline afterwards), then played through an `AVAudioEngine`. A layered
/// session's voice and background files run on two player nodes started at
/// the same host time, so they stay sample-locked however long they run.
///
/// The voice level is continuous. Slider moves set a target; a 120 Hz ramp
/// glides the node volume toward it with a ~45 ms time constant, so even a
/// fast flick never steps or clicks, and a slow drag lands exactly where you
/// leave it.
@MainActor
final class MeditationPlayer: ObservableObject {
    // MARK: Published state

    @Published private(set) var session: MeditationSession?
    @Published private(set) var isPlaying = false
    @Published private(set) var isPreparing = false
    /// 0…1 while the session's files download.
    @Published private(set) var prepareProgress: Double = 0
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
    private let downloadSession: URLSession

    private let engine = AVAudioEngine()
    private let voiceNode = AVAudioPlayerNode()
    private let backgroundNode = AVAudioPlayerNode()
    private var voiceFile: AVAudioFile?
    private var backgroundFile: AVAudioFile?

    private var loadGeneration = 0
    private var scheduleGeneration = 0
    private var scheduledFrom: TimeInterval = 0
    private var activeNodes: [AVAudioPlayerNode] = []
    private var finishedNodes = 0
    private var wantsToPlay = false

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
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        config.urlCache = nil
        // Same self-signed trust as the Subsonic client.
        downloadSession = URLSession(configuration: config, delegate: client.session.delegate, delegateQueue: nil)
        engine.attach(voiceNode)
        engine.attach(backgroundNode)
        setupObservers()
    }

    // MARK: - Public transport

    /// Load a session and start it from its resume point (or `position`).
    func play(_ next: MeditationSession, from requested: TimeInterval? = nil) {
        // Same session still downloading: just make sure it starts when ready.
        if let session, session.id == next.id, isPreparing {
            wantsToPlay = true
            return
        }
        if let session, session.id == next.id, voiceFile != nil {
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
        prepareProgress = 0
        errorMessage = nil
        duration = next.duration
        position = 0
        clock.reset(duration: duration)
        voiceLevel = next.isLayered ? library.store.voiceLevel(for: next.id) : 1
        currentVoiceGain = Self.gain(forLevel: voiceLevel)
        targetVoiceGain = currentVoiceGain
        wantsToPlay = true
        AudioFocus.shared.claim(.meditation)
        onWillStartPlayback?()
        setupRemoteCommands()
        loadArtwork(for: next)
        updateNowPlaying()

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let files = try await self.fetchFiles(for: next) { fraction in
                    Task { @MainActor [weak self] in
                        guard let self, gen == self.loadGeneration else { return }
                        self.prepareProgress = fraction
                    }
                }
                guard gen == self.loadGeneration else { return }
                try self.open(voice: files.voice, background: files.background)
                self.isPreparing = false
                self.prepareProgress = 1
                let start = requested ?? self.resumePoint(for: next)
                self.position = start
                self.clock.set(elapsed: start, duration: self.duration, playing: false)
                if self.wantsToPlay {
                    self.startPlayback(at: start)
                } else {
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
        guard session != nil else { return }
        AudioFocus.shared.claim(.meditation)
        onWillStartPlayback?()
        wantsToPlay = true
        resumeAfterInterruption = false
        guard voiceFile != nil else {
            // Still downloading: playback starts when the files are ready.
            // A failed load tries again.
            if !isPreparing, let session { play(session) }
            return
        }
        if didFinish || position >= duration - 0.5 {
            position = 0
            didFinish = false
        }
        startPlayback(at: position)
    }

    func pause() {
        wantsToPlay = false
        resumeAfterInterruption = false
        guard isPlaying else {
            updateNowPlaying()
            return
        }
        position = currentPosition()
        haltNodes()
        engine.pause()
        isPlaying = false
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
        if isPlaying {
            startPlayback(at: target)
        } else {
            clock.set(elapsed: target, duration: duration, playing: false)
            updateNowPlaying()
        }
        saveProgress()
    }

    func skipForward() { seek(to: currentPosition() + Self.skipSeconds) }
    func skipBackward() { seek(to: currentPosition() - Self.skipSeconds) }

    /// Live playhead for UIs that poll (the clock covers smooth display).
    var livePosition: TimeInterval { currentPosition() }

    /// Sleep-timer fade (1 = normal volume).
    func setSleepFadeGain(_ gain: Float) {
        sleepGain = max(0, min(1, gain))
        engine.mainMixerNode.outputVolume = sleepGain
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
        voiceNode.volume = layered ? currentVoiceGain : 1
        backgroundNode.volume = 1
        engine.mainMixerNode.outputVolume = sleepGain
    }

    // MARK: - Files

    private struct Files {
        var voice: URL
        var background: URL?
    }

    private func fetchFiles(
        for session: MeditationSession,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Files {
        guard let voiceSong = session.voice else { throw MeditationError.empty }
        let songs = [voiceSong] + (session.background.map { [$0] } ?? [])
        let totalBytes = songs.reduce(Int64(0)) { $0 + max(1, $1.size ?? 1) }
        var doneBytes: Int64 = 0
        var urls: [URL] = []
        for song in songs {
            let weight = Double(max(1, song.size ?? 1)) / Double(totalBytes)
            let base = Double(doneBytes) / Double(totalBytes)
            let url = try await localFile(for: song) { fraction in
                progress(min(1, base + fraction * weight))
            }
            doneBytes += max(1, song.size ?? 1)
            urls.append(url)
        }
        return Files(voice: urls[0], background: urls.count > 1 ? urls[1] : nil)
    }

    /// Formats AVAudioFile reads directly; anything else is fetched as MP3.
    private static let readableSuffixes: Set<String> = ["mp3", "m4a", "m4b", "aac", "mp4", "wav", "aif", "aiff", "caf", "flac", "alac"]

    private static var cacheDirectory: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Meditations", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func localFile(for song: Song, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        if let downloaded = localFileURL(song.id), FileManager.default.fileExists(atPath: downloaded.path),
           Self.readableSuffixes.contains(downloaded.pathExtension.lowercased()) {
            progress(1)
            return downloaded
        }
        let suffix = (song.suffix ?? "").lowercased()
        let readable = Self.readableSuffixes.contains(suffix)
        let ext = readable ? suffix : "mp3"
        let safeID = song.id.replacingOccurrences(of: "/", with: "_")
        let dest = Self.cacheDirectory.appendingPathComponent("\(safeID).\(ext)")
        if FileManager.default.fileExists(atPath: dest.path) {
            // Touch it so a future trim keeps recently used sessions.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dest.path)
            progress(1)
            return dest
        }
        let remote = readable
            ? client.streamURL(songId: song.id, format: "raw", maxBitRate: nil)
            : client.streamURL(songId: song.id, format: "mp3", maxBitRate: 256)
        guard let remote else { throw MeditationError.noAddress }
        try await MeditationDownload.fetch(remote, to: dest, session: downloadSession, progress: progress)
        Self.trimCache(keeping: dest)
        return dest
    }

    /// Keep the session cache under ~1.5 GB, oldest first.
    private static func trimCache(keeping keep: URL) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return }
        var entries = files.compactMap { url -> (URL, Int, Date)? in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return (url, values?.fileSize ?? 0, values?.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.1 }
        let limit = 1_500 * 1024 * 1024
        entries.sort { $0.2 < $1.2 }
        for entry in entries where total > limit && entry.0 != keep {
            try? fm.removeItem(at: entry.0)
            total -= entry.1
        }
    }

    // MARK: - Engine

    private func open(voice: URL, background: URL?) throws {
        let voiceFile = try AVAudioFile(forReading: voice)
        let backgroundFile = try background.map { try AVAudioFile(forReading: $0) }
        engine.stop()
        engine.disconnectNodeOutput(voiceNode)
        engine.disconnectNodeOutput(backgroundNode)
        engine.connect(voiceNode, to: engine.mainMixerNode, format: voiceFile.processingFormat)
        if let backgroundFile {
            engine.connect(backgroundNode, to: engine.mainMixerNode, format: backgroundFile.processingFormat)
        }
        self.voiceFile = voiceFile
        self.backgroundFile = backgroundFile
        let lengths = [voiceFile, backgroundFile].compactMap { $0 }.map(Self.seconds(of:))
        let fileDuration = lengths.max() ?? 0
        if fileDuration > 0 { duration = fileDuration }
        clock.reset(duration: duration)
        applyGains()
        engine.prepare()
    }

    private nonisolated static func seconds(of file: AVAudioFile) -> TimeInterval {
        let rate = file.processingFormat.sampleRate
        return rate > 0 ? Double(file.length) / rate : 0
    }

    private var pairs: [(AVAudioPlayerNode, AVAudioFile)] {
        var list: [(AVAudioPlayerNode, AVAudioFile)] = []
        if let voiceFile { list.append((voiceNode, voiceFile)) }
        if let backgroundFile { list.append((backgroundNode, backgroundFile)) }
        return list
    }

    private func startPlayback(at time: TimeInterval) {
        guard voiceFile != nil else { return }
        activateAudioSession()
        haltNodes()
        let gen = scheduleGeneration
        scheduledFrom = time
        finishedNodes = 0
        activeNodes = []
        for (node, file) in pairs {
            let rate = file.processingFormat.sampleRate
            let start = AVAudioFramePosition(time * rate)
            guard start < file.length - 1 else { continue }
            let frames = AVAudioFrameCount(file.length - start)
            activeNodes.append(node)
            node.scheduleSegment(file, startingFrame: start, frameCount: frames, at: nil,
                                 completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor [weak self] in self?.nodeFinished(generation: gen) }
            }
        }
        guard !activeNodes.isEmpty else {
            finishSession()
            return
        }
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                errorMessage = "Couldn't start audio: \(error.localizedDescription)"
                DromeDiagnostics.log("meditation engine start failed: \(error.localizedDescription)")
                wantsToPlay = false
                isPlaying = false
                return
            }
        }
        applyGains()
        // Start every node on the same future host time: sample-locked layers.
        let lead = AVAudioTime.hostTime(forSeconds: 0.06)
        let when = AVAudioTime(hostTime: mach_absolute_time() + lead)
        for node in activeNodes { node.play(at: when) }
        position = time
        lastTickPosition = time
        isPlaying = true
        didFinish = false
        clock.set(elapsed: time, duration: duration, playing: true)
        startTick()
        updateNowPlaying()
    }

    /// Stop nodes without their completion handlers counting as an ending.
    private func haltNodes() {
        scheduleGeneration += 1
        voiceNode.stop()
        backgroundNode.stop()
        activeNodes = []
        finishedNodes = 0
    }

    private func teardownPlayback() {
        wantsToPlay = false
        haltNodes()
        engine.stop()
        voiceFile = nil
        backgroundFile = nil
        isPlaying = false
        stopTick()
        rampTimer?.invalidate()
        rampTimer = nil
    }

    private func currentPosition() -> TimeInterval {
        guard isPlaying else { return position }
        // Read the node with the longest remaining file: a shorter layer
        // that already ran out stops advancing its own clock.
        let lead = activeNodes.max { remaining($0) < remaining($1) } ?? voiceNode
        guard let nodeTime = lead.lastRenderTime,
              let playerTime = lead.playerTime(forNodeTime: nodeTime),
              playerTime.sampleRate > 0 else { return position }
        let played = max(0, Double(playerTime.sampleTime) / playerTime.sampleRate)
        return min(duration, scheduledFrom + played)
    }

    private func remaining(_ node: AVAudioPlayerNode) -> TimeInterval {
        let file = node === voiceNode ? voiceFile : backgroundFile
        return file.map(Self.seconds(of:)) ?? 0
    }

    private func nodeFinished(generation: Int) {
        guard generation == scheduleGeneration else { return }
        finishedNodes += 1
        if finishedNodes >= activeNodes.count { finishSession() }
    }

    private func finishSession() {
        haltNodes()
        engine.pause()
        stopTick()
        wantsToPlay = false
        isPlaying = false
        if let session {
            // Count the tail end the last tick didn't see.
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
        if Date().timeIntervalSince(lastSave) > 5 {
            saveProgress()
            updateNowPlayingElapsed()
        }
    }

    private func saveProgress() {
        guard let session, voiceFile != nil, !didFinish else { return }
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
        let center = NotificationCenter.default
        // Route switches (AirPods in or out, CarPlay) stop the engine; pick
        // up where it was.
        notificationTokens.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleEngineConfigurationChange() }
        })
        #if os(iOS)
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

    private func handleEngineConfigurationChange() {
        guard voiceFile != nil else { return }
        let resumeAt = isPlaying ? (lastTickPosition ?? position) : position
        let shouldPlay = wantsToPlay && isPlaying
        isPlaying = false
        haltNodes()
        position = resumeAt
        if shouldPlay {
            startPlayback(at: resumeAt)
        } else {
            engine.prepare()
            clock.set(elapsed: resumeAt, duration: duration, playing: false)
        }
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
            isPlaying = false
            haltNodes()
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
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable,
              let previous = info[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
        else { return }
        let before = previous.outputs.map(\.portType.rawValue)
        let now = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue)
        // Headphones came out: pause instead of playing out loud.
        if PlaybackResilience.shouldPauseWhenRouteLost(previousOutputs: before, currentOutputs: now),
           wantsToPlay || isPlaying {
            pause()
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
        guard let url = client.coverArtURL(id: session.coverArt, size: 1024, preferFullSize: true) else { return }
        artworkTask = Task { [weak self] in
            // ImageLoader falls back to catalogue art when the server has none.
            guard let image = await ImageLoader.shared.image(for: url) else { return }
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
    case noAddress
    case badResponse(Int)
    case notAudio

    var errorDescription: String? {
        switch self {
        case .empty: return "This session has no audio files."
        case .noAddress: return "Couldn't build the download address."
        case .badResponse(let code): return "The server answered \(code)."
        case .notAudio: return "The server sent something that isn't audio."
        }
    }
}

/// One file download with progress, cancellable from Swift concurrency.
enum MeditationDownload {
    private final class Box: @unchecked Sendable {
        var task: URLSessionDownloadTask?
        var observation: NSKeyValueObservation?
    }

    static func fetch(
        _ url: URL,
        to destination: URL,
        session: URLSession,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let box = Box()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let task = session.downloadTask(with: url) { temp, response, error in
                    box.observation?.invalidate()
                    box.observation = nil
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let temp, let http = response as? HTTPURLResponse else {
                        continuation.resume(throwing: MeditationError.notAudio)
                        return
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        continuation.resume(throwing: MeditationError.badResponse(http.statusCode))
                        return
                    }
                    // Subsonic reports errors as a 200 with a JSON / XML body.
                    let type = http.mimeType?.lowercased() ?? ""
                    if type.contains("json") || type.contains("xml") || type.contains("html") {
                        continuation.resume(throwing: MeditationError.notAudio)
                        return
                    }
                    do {
                        let fm = FileManager.default
                        let partial = destination.appendingPathExtension("part")
                        try? fm.removeItem(at: partial)
                        try fm.moveItem(at: temp, to: partial)
                        try? fm.removeItem(at: destination)
                        try fm.moveItem(at: partial, to: destination)
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
                box.task = task
                box.observation = task.progress.observe(\.fractionCompleted, options: [.new]) { p, _ in
                    progress(p.fractionCompleted)
                }
                task.resume()
            }
        } onCancel: {
            box.task?.cancel()
        }
    }
}
