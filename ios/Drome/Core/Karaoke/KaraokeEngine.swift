#if os(iOS) || os(macOS)
import AVFoundation
import Foundation

/// Where the music is coming out, which decides how the mic is set up.
enum KaraokeRoute: String, Sendable {
    case speaker, headphones, bluetooth, airplay, external, unknown

    var label: String {
        switch self {
        case .speaker: return "iPhone speaker"
        case .headphones: return "Headphones"
        case .bluetooth: return "Bluetooth"
        case .airplay: return "AirPlay"
        case .external: return "TV or speakers"
        case .unknown: return "Audio out"
        }
    }

    /// The music can reach the mic.
    var bleeds: Bool { self == .speaker || self == .airplay || self == .external || self == .unknown }

    /// Hearing yourself back only works without a radio delay.
    var canMonitor: Bool { self == .headphones }

    static var current: KaraokeRoute {
        guard let port = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType else { return .unknown }
        switch port {
        case .builtInSpeaker, .builtInReceiver: return .speaker
        case .headphones, .usbAudio: return .headphones
        case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: return .bluetooth
        case .airPlay: return .airplay
        case .HDMI, .lineOut, .carAudio, .displayPort: return .external
        default: return .unknown
        }
    }
}

/// Song time against the host clock, readable from the analysis queue.
final class KaraokeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var playing = false
    private var startHost: UInt64 = 0
    private var startMs: Double = 0
    private var inputLatency: UInt64 = 0
    private var outputLatencyMs: Double = 0

    func start(host: UInt64, atMs: Double, inputLatency: TimeInterval, outputLatency: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        playing = true
        startHost = host
        startMs = atMs
        self.inputLatency = AVAudioTime.hostTime(forSeconds: max(0, inputLatency))
        outputLatencyMs = max(0, outputLatency) * 1000
    }

    func stop() {
        lock.lock()
        playing = false
        lock.unlock()
    }

    /// Song ms rendered for output at `host`.
    func renderedMs(atHost host: UInt64) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        guard playing else { return nil }
        return startMs + Self.signedSeconds(host, from: startHost) * 1000
    }

    /// Song ms reaching the singer's ears at `host`.
    func heardMs(atHost host: UInt64) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        guard playing else { return nil }
        return startMs + Self.signedSeconds(host, from: startHost) * 1000 - outputLatencyMs
    }

    /// Song ms the singer was hearing when the mic took in audio stamped `host`.
    func heardMs(captureHost host: UInt64) -> Double? {
        lock.lock()
        let latency = inputLatency
        lock.unlock()
        return heardMs(atHost: host > latency ? host - latency : host)
    }

    private static func signedSeconds(_ host: UInt64, from start: UInt64) -> Double {
        host >= start ? AVAudioTime.seconds(forHostTime: host - start) : -AVAudioTime.seconds(forHostTime: start - host)
    }
}

/// Pitch tracking and the singer's voice profile, on their own queue.
final class KaraokeAnalysis: @unchecked Sendable {
    let queue = DispatchQueue(label: "drome.karaoke.analysis", qos: .userInteractive)
    private let tracker = PitchTracker()
    private let builder = VoiceProfileBuilder()
    private var room: [Double] = []
    private var intro: [Double] = []
    private var introUntilMs = 0.0
    private var lastMeter = 0.0

    /// Main-thread callbacks.
    var onFrames: (([PitchFrame]) -> Void)?
    var onMeter: ((Double) -> Void)?
    /// A new gate (dBFS) once the intro's music bleed has been heard.
    var onGate: ((Double) -> Void)?

    init() {
        tracker.onVoicedWindow = { [builder] window, frame in builder.add(window, frame: frame) }
    }

    /// Call on `queue`.
    func ingest(_ samples: [Float], rate: Double, host: UInt64, clock: KaraokeClock) {
        var squares: Float = 0
        for s in samples { squares += s * s }
        let rms = samples.isEmpty ? 0 : sqrt(Double(squares) / Double(samples.count))
        let db = rms > 0 ? 20 * log10(rms) : -120
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastMeter > 0.05, let onMeter {
            lastMeter = now
            let level = min(1, max(0, (db + 60) / 50))
            DispatchQueue.main.async { onMeter(level) }
        }
        guard let heard = clock.heardMs(captureHost: host) else {
            room.append(db)
            if room.count > 400 { room.removeFirst(room.count - 400) }
            return
        }
        let frames = samples.withUnsafeBufferPointer { tracker.process($0, inputRate: rate, songMs: heard) }
        guard !frames.isEmpty else { return }
        if heard < introUntilMs {
            intro += frames.map(\.db)
        } else if !intro.isEmpty {
            // Music bleeding into the mic before anyone sings: keep it out.
            let sorted = intro.sorted()
            let bleed = sorted[sorted.count / 2] + 8
            intro = []
            if bleed > tracker.gateDb {
                let gate = min(-30, bleed)
                tracker.gateDb = gate
                if let onGate { DispatchQueue.main.async { onGate(gate) } }
            }
        }
        if let onFrames { DispatchQueue.main.async { onFrames(frames) } }
    }

    /// Sets the gate from the room heard during the countdown. Call on `queue`.
    func calibrate(introUntilMs: Double) -> Double {
        let sorted = room.sorted()
        let floor = sorted.isEmpty ? -70 : sorted[Int(Double(sorted.count - 1) * 0.8)]
        tracker.gateDb = min(-35, max(-55, floor + 10))
        self.introUntilMs = introUntilMs
        intro = []
        return tracker.gateDb
    }

    /// Call on `queue`.
    func resetTracking() {
        tracker.reset()
    }

    /// The singer's voice so far. Call on `queue`.
    func voice(vibrato: (rate: Double, extent: Double)?) -> VoiceProfile? {
        builder.setVibrato(rate: vibrato?.rate, extent: vibrato?.extent)
        return builder.profile()
    }
}

/// Plays a karaoke track (the instrumental plus an optional guide vocal,
/// key-shifted together) and listens to the singer, handing pitch frames on
/// the song's timeline to the main thread.
///
/// The phone's mic always does the listening: headphones and AirPods carry
/// only the music (A2DP), so the singer gets full-quality sound and the
/// tracker gets the phone mic. On the speaker, echo cancellation keeps the
/// music out of the mic.
@MainActor
final class KaraokeEngine: ObservableObject {
    struct Options: Equatable {
        var keyShift = 0
        var guideLevel: Float = 0.25
        /// AirPods' studio-quality mic (iOS 26), when the singer chooses it.
        var bluetoothMic = false
    }

    enum EngineError: LocalizedError {
        case micDenied
        case noAudio

        var errorDescription: String? {
            switch self {
            case .micDenied: return "Boop needs the microphone to hear you sing. Turn it on in Settings."
            case .noAudio: return "The karaoke track wouldn't open."
            }
        }
    }

    @Published private(set) var route: KaraokeRoute = .unknown
    @Published private(set) var isRunning = false
    @Published private(set) var isPlaying = false
    @Published private(set) var micLevel: Double = 0
    @Published private(set) var echoCancelling = false
    @Published var guideLevel: Float = 0.25 {
        didSet { guideNode.volume = guideLevel }
    }
    @Published var monitor = false {
        didSet { monitorMixer.outputVolume = monitor && route.canMonitor && !echoCancelling ? 0.9 : 0 }
    }

    var onFrames: (([PitchFrame]) -> Void)?
    var onGate: ((Double) -> Void)?
    var onEnded: (() -> Void)?
    /// Playback stopped for a call or a route change; resume when ready.
    var onInterrupted: ((String) -> Void)?

    let clock = KaraokeClock()
    private let analysis = KaraokeAnalysis()
    private let engine = AVAudioEngine()
    private let music = AVAudioPlayerNode()
    private let guideNode = AVAudioPlayerNode()
    private let submix = AVAudioMixerNode()
    private let shifter = AVAudioUnitTimePitch()
    private let monitorMixer = AVAudioMixerNode()
    private let reverb = AVAudioUnitReverb()
    private var musicFile: AVAudioFile?
    private var guideFile: AVAudioFile?
    private var options = Options()
    private var attached = false
    private var generation = 0
    private var pausedAtMs = 0.0
    private var observers: [NSObjectProtocol] = []
    /// Set once the session is ours; shutdown hands it back only then.
    private var prepared = false

    var durationMs: Double {
        guard let musicFile else { return 0 }
        return Double(musicFile.length) / musicFile.processingFormat.sampleRate * 1000
    }

    /// What the singer hears right now, song ms.
    var heardMs: Double {
        clock.heardMs(atHost: mach_absolute_time()) ?? pausedAtMs
    }

    static func requestMic() async -> Bool {
        if AVAudioApplication.shared.recordPermission == .granted { return true }
        return await AVAudioApplication.requestRecordPermission()
    }

    // MARK: Lifecycle

    /// Opens the files, sets up the session and starts listening (the mic
    /// hears the room while the countdown runs).
    func prepare(instrumental: URL, guide: URL?, options: Options) async throws {
        guard await Self.requestMic() else { throw EngineError.micDenied }
        do {
            musicFile = try AVAudioFile(forReading: instrumental)
        } catch {
            throw EngineError.noAudio
        }
        guideFile = guide.flatMap { try? AVAudioFile(forReading: $0) }
        self.options = options
        guideLevel = options.guideLevel
        prepared = true
        try activateSession()
        try buildGraph()
        observe()
    }

    /// Room heard: set the gate, then start the song.
    func start(introUntilMs: Double) {
        let gate = analysis.queue.sync { analysis.calibrate(introUntilMs: introUntilMs) }
        onGate?(gate)
        play(fromMs: 0)
    }

    func pause() {
        guard isPlaying else { return }
        pausedAtMs = max(0, clock.renderedMs(atHost: mach_absolute_time()) ?? pausedAtMs)
        generation += 1
        music.stop()
        guideNode.stop()
        clock.stop()
        isPlaying = false
    }

    func resume() {
        guard !isPlaying, musicFile != nil else { return }
        // A call takes the session away; take it back before playing.
        try? AVAudioSession.sharedInstance().setActive(true)
        if !engine.isRunning { try? buildGraph() }
        analysis.queue.async { [analysis] in analysis.resetTracking() }
        play(fromMs: max(0, pausedAtMs - 1500))
    }

    /// Changes key mid-song (restarts a moment back).
    func setKeyShift(_ semitones: Int) {
        guard semitones != options.keyShift else { return }
        let wasPlaying = isPlaying
        pause()
        options.keyShift = semitones
        try? buildGraph()
        if wasPlaying { resume() }
    }

    func shutdown() {
        guard prepared else { return }
        prepared = false
        generation += 1
        music.stop()
        guideNode.stop()
        clock.stop()
        isPlaying = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? engine.inputNode.setVoiceProcessingEnabled(false)
        isRunning = false
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        // Hand the session back the way the music player expects it.
        try? session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
    }

    /// The singer's voice profile so far.
    func singerVoice(vibrato: (rate: Double, extent: Double)?) -> VoiceProfile? {
        analysis.queue.sync { analysis.voice(vibrato: vibrato) }
    }

    // MARK: Setup

    private func activateSession() throws {
        let session = AVAudioSession.sharedInstance()
        var categoryOptions: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP, .defaultToSpeaker, .allowAirPlay]
        // Measurement: no automatic gain, so loud and soft singing stays loud and soft.
        var mode: AVAudioSession.Mode = .measurement
        if options.bluetoothMic, #available(iOS 26.0, *) {
            categoryOptions.insert(.bluetoothHighQualityRecording)
            mode = .default
        }
        do {
            try session.setCategory(.playAndRecord, mode: mode, options: categoryOptions)
        } catch {
            try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothA2DP, .defaultToSpeaker])
        }
        try? session.setPreferredSampleRate(48_000)
        try? session.setPreferredIOBufferDuration(0.005)
        try session.setActive(true)
        route = .current
    }

    private func buildGraph() throws {
        guard let musicFile else { throw EngineError.noAudio }
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        route = .current
        let input = engine.inputNode
        // Echo cancellation only where the music is in the room with the mic
        // and the phone renders it itself (not across an AirPlay delay).
        let cancel = route == .speaker
        if input.isVoiceProcessingEnabled != cancel {
            try? input.setVoiceProcessingEnabled(cancel)
        }
        echoCancelling = input.isVoiceProcessingEnabled
        if echoCancelling {
            input.isVoiceProcessingAGCEnabled = false
            input.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
        }
        if !attached {
            for node in [music, guideNode, submix, shifter, monitorMixer, reverb] as [AVAudioNode] { engine.attach(node) }
            attached = true
        }
        for node in [music, guideNode, submix, shifter, monitorMixer, reverb] as [AVAudioNode] { engine.disconnectNodeOutput(node) }
        engine.disconnectNodeOutput(input)

        let main = engine.mainMixerNode
        engine.connect(music, to: submix, format: musicFile.processingFormat)
        if let guideFile { engine.connect(guideNode, to: submix, format: guideFile.processingFormat) }
        guideNode.volume = guideLevel
        if options.keyShift != 0 {
            shifter.pitch = Float(options.keyShift * 100)
            shifter.rate = 1
            engine.connect(submix, to: shifter, format: nil)
            engine.connect(shifter, to: main, format: nil)
        } else {
            engine.connect(submix, to: main, format: nil)
        }

        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else { throw EngineError.micDenied }
        if route.canMonitor, !echoCancelling {
            reverb.loadFactoryPreset(.mediumHall)
            reverb.wetDryMix = 30
            engine.connect(input, to: monitorMixer, format: inputFormat)
            engine.connect(monitorMixer, to: reverb, format: inputFormat)
            engine.connect(reverb, to: main, format: inputFormat)
        }
        monitorMixer.outputVolume = monitor && route.canMonitor && !echoCancelling ? 0.9 : 0

        let analysis = self.analysis
        let clock = self.clock
        analysis.onFrames = { [weak self] frames in self?.onFrames?(frames) }
        analysis.onMeter = { [weak self] level in self?.micLevel = level }
        analysis.onGate = { [weak self] gate in self?.onGate?(gate) }
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, when in
            guard let channel = buffer.floatChannelData?[0] else { return }
            let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            let rate = buffer.format.sampleRate
            let host = when.isHostTimeValid ? when.hostTime : mach_absolute_time()
            analysis.queue.async { analysis.ingest(samples, rate: rate, host: host, clock: clock) }
        }
        engine.prepare()
        try engine.start()
        isRunning = true
    }

    private func play(fromMs offset: Double) {
        guard let musicFile else { return }
        generation += 1
        let token = generation
        music.stop()
        guideNode.stop()
        let rate = musicFile.processingFormat.sampleRate
        let start = AVAudioFramePosition(max(0, offset) / 1000 * rate)
        guard start < musicFile.length else {
            onEnded?()
            return
        }
        music.scheduleSegment(musicFile, startingFrame: start, frameCount: AVAudioFrameCount(musicFile.length - start),
                              at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.generation == token, self.isPlaying else { return }
                self.isPlaying = false
                self.clock.stop()
                self.onEnded?()
            }
        }
        if let guideFile {
            let guideStart = AVAudioFramePosition(max(0, offset) / 1000 * guideFile.processingFormat.sampleRate)
            if guideStart < guideFile.length {
                guideNode.scheduleSegment(guideFile, startingFrame: guideStart,
                                          frameCount: AVAudioFrameCount(guideFile.length - guideStart), at: nil)
            }
        }
        let session = AVAudioSession.sharedInstance()
        let shifterLatency = options.keyShift != 0 ? shifter.auAudioUnit.latency : 0
        let host = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.12)
        let when = AVAudioTime(hostTime: host)
        music.play(at: when)
        if guideFile != nil { guideNode.play(at: when) }
        clock.start(host: host, atMs: max(0, offset), inputLatency: session.inputLatency,
                    outputLatency: session.outputLatency + shifterLatency)
        pausedAtMs = max(0, offset)
        isPlaying = true
    }

    private func observe() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                                            queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            MainActor.assumeIsolated { self?.interrupt("Paused for an interruption") }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
                                            queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw),
                  reason == .newDeviceAvailable || reason == .oldDeviceUnavailable else { return }
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                let next = KaraokeRoute.current
                guard next != self.route else { return }
                self.interrupt(next == .speaker ? "Paused: now on the speaker" : "Paused: now on \(next.label)")
                try? self.buildGraph()
            }
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                self.interrupt("Paused: the audio setup changed")
                try? self.buildGraph()
            }
        })
    }

    private func interrupt(_ reason: String) {
        guard isPlaying else { return }
        pause()
        onInterrupted?(reason)
    }

    // MARK: Artist voice

    /// The artist's voice profile from their separated vocal, measured the
    /// same way as the singer's mic. Runs off the main thread.
    nonisolated static func artistVoice(stem: URL, vibrato: (rate: Double, extent: Double)?) async -> VoiceProfile? {
        await Task.detached(priority: .utility) { () -> VoiceProfile? in
            guard let file = try? AVAudioFile(forReading: stem) else { return nil }
            let format = file.processingFormat
            let chunk: AVAudioFrameCount = 4800
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return nil }
            let tracker = PitchTracker()
            let builder = VoiceProfileBuilder()
            tracker.onVoicedWindow = { window, frame in builder.add(window, frame: frame) }
            var position: AVAudioFramePosition = 0
            // Plenty to average over without reading the whole song.
            while position < file.length, builder.frameCount < 2_500 {
                if Task.isCancelled { return nil }
                do { try file.read(into: buffer, frameCount: chunk) } catch { break }
                guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { break }
                let ms = Double(position) / format.sampleRate * 1000
                _ = tracker.process(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)),
                                    inputRate: format.sampleRate, songMs: ms)
                position += AVAudioFramePosition(buffer.frameLength)
            }
            builder.setVibrato(rate: vibrato?.rate, extent: vibrato?.extent)
            return builder.profile()
        }.value
    }
}
#endif
