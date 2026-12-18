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

/// Audiobook playback engine.
///
/// A book is one Navidrome album: one or many files laid end to end on a
/// single book-wide timeline. Files play through an `AVQueuePlayer` with the
/// next file pre-queued so chapter files flow without a gap. Resume points are
/// kept on the phone and mirrored to Navidrome as Subsonic bookmarks so other
/// devices pick up where you left off.
@MainActor
final class AudiobookPlayer: ObservableObject {
    // MARK: Published state

    @Published private(set) var loaded: LoadedAudiobook?
    @Published private(set) var isPlaying = false
    @Published private(set) var isLoading = false
    @Published var errorMessage: String?
    @Published private(set) var chapterIndex = 0
    private var applyingBookSpeed = false

    /// Remembered per book; a speed you pick also becomes the starting speed
    /// for books you haven't set one for.
    @Published var playbackSpeed: Double {
        didSet {
            if !applyingBookSpeed {
                UserDefaults.standard.set(playbackSpeed, forKey: Keys.speed)
                if let id = loaded?.book.id { library.store.setSpeed(playbackSpeed, for: id) }
            }
            player.defaultRate = Float(playbackSpeed)
            if isPlaying { player.rate = Float(playbackSpeed) }
            updateNowPlaying()
        }
    }
    @Published var skipBackSeconds: Double {
        didSet {
            UserDefaults.standard.set(skipBackSeconds, forKey: Keys.skipBack)
            AudioFocus.shared.applyRemoteCommandSurface()
        }
    }
    @Published var skipForwardSeconds: Double {
        didSet {
            UserDefaults.standard.set(skipForwardSeconds, forKey: Keys.skipForward)
            AudioFocus.shared.applyRemoteCommandSurface()
        }
    }
    /// Rewind a few seconds on resume, more after a long pause.
    @Published var smartRewind: Bool {
        didSet { UserDefaults.standard.set(smartRewind, forKey: Keys.smartRewind) }
    }

    /// Book-wide playhead for transport UIs (kept off `@Published`).
    let clock = PlaybackClock()
    private(set) var position: TimeInterval = 0

    static let speedPresets: [Double] = [0.75, 0.9, 1.0, 1.1, 1.2, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]
    static let skipPresets: [Double] = [10, 15, 30, 45, 60]

    var currentChapter: AudiobookChapter? {
        guard let loaded, loaded.chapters.indices.contains(chapterIndex) else { return nil }
        return loaded.chapters[chapterIndex]
    }

    /// The playhead straight from AVFoundation, for read-along: `position`
    /// only moves on the half-second tick, and the clock's interpolation
    /// ignores playback speed. Falls back to `position` mid-seek.
    var livePosition: TimeInterval {
        guard let loaded, let item = player.currentItem,
              let part = itemParts[ObjectIdentifier(item)],
              loaded.parts.indices.contains(part),
              pendingSeek?.item !== item else { return position }
        let local = CMTimeGetSeconds(item.currentTime())
        guard local.isFinite else { return position }
        return min(loaded.duration, loaded.parts[part].start + max(0, local))
    }

    // MARK: Hooks

    /// Called before audio starts so other engines yield the session.
    var onWillStartPlayback: (() -> Void)?
    /// Sleep timer "end of chapter": return true to stop at the boundary.
    var shouldPauseAtChapterEnd: (() -> Bool)?

    // MARK: Private

    private enum Keys {
        static let speed = "audiobook.playbackSpeed"
        static let skipBack = "audiobook.skipBack"
        static let skipForward = "audiobook.skipForward"
        static let smartRewind = "audiobook.smartRewind"
    }

    private let player = AVQueuePlayer()
    private let library: AudiobookLibrary
    private let client: SubsonicClient
    private let localFileURL: (String) -> URL?
    private var partIndex = 0
    private var itemParts: [ObjectIdentifier: Int] = [:]
    private var wantsToPlay = false
    private var generation = 0
    private var pendingSeek: (item: AVPlayerItem, offset: TimeInterval)?
    private var pausedAt: Date?
    private var lastLocalSave = Date.distantPast
    private var lastServerSync = Date.distantPast
    private var syncedSongID: String?
    private var timeObserver: Any?
    private var observers: [NSKeyValueObservation] = []
    private var notificationTokens: [NSObjectProtocol] = []
    private var itemStatusObservers: [ObjectIdentifier: NSKeyValueObservation] = [:]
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

    init(library: AudiobookLibrary, client: SubsonicClient, localFileURL: @escaping (String) -> URL?) {
        self.library = library
        self.client = client
        self.localFileURL = localFileURL
        let defaults = UserDefaults.standard
        playbackSpeed = defaults.object(forKey: Keys.speed) as? Double ?? 1.0
        skipBackSeconds = defaults.object(forKey: Keys.skipBack) as? Double ?? 15
        skipForwardSeconds = defaults.object(forKey: Keys.skipForward) as? Double ?? 30
        smartRewind = defaults.object(forKey: Keys.smartRewind) as? Bool ?? true
        player.automaticallyWaitsToMinimizeStalling = true
        player.actionAtItemEnd = .advance
        player.defaultRate = Float(playbackSpeed)
        #if DEBUG && os(iOS)
        // Simulator screenshots stay silent on the Mac.
        if ReadAlongUITestFixture.isActive { player.isMuted = true }
        #endif
        setupObservers()
    }

    // MARK: - Public transport

    /// Open a book and start playing from its resume point (or `position`).
    func play(_ book: Audiobook, from position: TimeInterval? = nil) {
        if let loaded, loaded.book.id == book.id {
            if let position { seek(to: position) }
            resume()
            return
        }
        generation += 1
        let gen = generation
        saveProgress(forceServer: true)
        isLoading = true
        errorMessage = nil
        AudioFocus.shared.claim(.audiobook)
        onWillStartPlayback?()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let book = try await self.library.load(book)
                guard gen == self.generation else { return }
                let start = position ?? self.library.resumePosition(for: book.book.id)
                self.start(book, at: start, autoplay: true)
            } catch {
                guard gen == self.generation else { return }
                self.isLoading = false
                self.errorMessage = error.localizedDescription
                DromeDiagnostics.log("audiobook load failed: \(error.localizedDescription)")
            }
        }
    }

    func playPause() {
        if wantsToPlay || isPlaying { pause() } else { resume() }
    }

    func resume() {
        guard let loaded else { return }
        AudioFocus.shared.claim(.audiobook)
        onWillStartPlayback?()
        activateAudioSession()
        if smartRewind, let pausedAt {
            let rewind = Self.smartRewindSeconds(pausedFor: Date().timeIntervalSince(pausedAt))
            if rewind > 0 {
                let chapterStart = currentChapter?.start ?? 0
                // Don't rewind back across a chapter start.
                seek(to: max(chapterStart, position - rewind), keepPlaying: false)
            }
        }
        pausedAt = nil
        wantsToPlay = true
        resumeAfterInterruption = false
        if player.currentItem == nil {
            buildQueue(loaded, at: position)
        }
        player.play()
        player.rate = Float(playbackSpeed)
        updateNowPlaying()
    }

    /// Sleep-timer fade (1 = normal volume).
    func setSleepFadeGain(_ gain: Float) {
        player.volume = max(0, min(1, gain))
    }

    func pause() {
        wantsToPlay = false
        resumeAfterInterruption = false
        player.pause()
        isPlaying = false
        clock.setPlaying(false)
        pausedAt = Date()
        saveProgress(forceServer: true)
        updateNowPlaying()
    }

    /// Unload the book (music / podcast took over, or the user closed it).
    func stop() {
        guard loaded != nil || player.currentItem != nil else {
            AudioFocus.shared.release(.audiobook)
            AudioFocus.shared.forgetLastOwner(.audiobook)
            return
        }
        saveProgress(forceServer: true)
        generation += 1
        wantsToPlay = false
        player.pause()
        player.removeAllItems()
        itemParts = [:]
        itemStatusObservers = [:]
        pendingSeek = nil
        loaded = nil
        isPlaying = false
        isLoading = false
        position = 0
        clock.reset()
        artworkTask?.cancel()
        artwork = nil
        AudioFocus.shared.release(.audiobook)
        AudioFocus.shared.forgetLastOwner(.audiobook)
        if AudioFocus.shared.owner == .none {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
    }

    func seek(to time: TimeInterval) {
        seek(to: time, keepPlaying: true)
    }

    func skipForward() { seek(to: position + skipForwardSeconds) }
    func skipBackward() { seek(to: position - skipBackSeconds) }

    func nextChapter() {
        guard let loaded else { return }
        let next = chapterIndex + 1
        guard loaded.chapters.indices.contains(next) else { return }
        seek(to: loaded.chapters[next].start)
    }

    /// Restart the chapter, or go to the previous one in its first 3 seconds.
    func previousChapter() {
        guard let loaded, let chapter = currentChapter else { return }
        if position - chapter.start > 3 || chapterIndex == 0 {
            seek(to: chapter.start)
        } else {
            seek(to: loaded.chapters[chapterIndex - 1].start)
        }
    }

    func cycleSpeed() {
        let presets = Self.speedPresets
        let index = presets.firstIndex(where: { abs($0 - playbackSpeed) < 0.001 }) ?? 2
        playbackSpeed = presets[(index + 1) % presets.count]
    }

    // MARK: - Loading

    private func start(_ book: LoadedAudiobook, at requested: TimeInterval, autoplay: Bool) {
        loaded = book
        // This book's own speed, else the last one you picked.
        let speed = library.store.speed(for: book.book.id)
            ?? UserDefaults.standard.object(forKey: Keys.speed) as? Double ?? 1.0
        if abs(speed - playbackSpeed) > 0.001 {
            applyingBookSpeed = true
            playbackSpeed = speed
            applyingBookSpeed = false
        }
        // A finished (or nearly finished) book starts over.
        var start = max(0, requested)
        if start >= book.duration - 5 { start = 0 }
        position = start
        chapterIndex = book.chapterIndex(at: start) ?? 0
        clock.reset(duration: book.duration)
        clock.set(elapsed: start, duration: book.duration, playing: false)
        artwork = nil
        loadArtwork(for: book.book)
        isLoading = false
        wantsToPlay = autoplay
        pausedAt = nil
        if autoplay {
            AudioFocus.shared.claim(.audiobook)
            activateAudioSession()
        }
        buildQueue(book, at: start)
        if autoplay {
            player.play()
            player.rate = Float(playbackSpeed)
        }
        saveProgress(forceServer: false)
        setupRemoteCommands()
        updateNowPlaying()
        DromeDiagnostics.log("audiobook «\(book.book.title)» at \(Int(start))s parts=\(book.parts.count) chapters=\(book.chapters.count)")
    }

    private func buildQueue(_ book: LoadedAudiobook, at time: TimeInterval) {
        player.removeAllItems()
        itemParts = [:]
        itemStatusObservers = [:]
        let (part, offset) = book.locate(time)
        partIndex = part
        guard let first = makeItem(book, part: part) else {
            errorMessage = "Couldn't build a stream for this book."
            return
        }
        player.insert(first, after: nil)
        if offset > 0.5 {
            pendingSeek = (first, offset)
            applyPendingSeekIfReady(first)
        } else {
            pendingSeek = nil
        }
        enqueueNext(after: part, book: book)
    }

    private func enqueueNext(after part: Int, book: LoadedAudiobook) {
        let next = part + 1
        guard book.parts.indices.contains(next) else { return }
        guard !player.items().contains(where: { itemParts[ObjectIdentifier($0)] == next }) else { return }
        guard let item = makeItem(book, part: next) else { return }
        player.insert(item, after: player.items().last)
    }

    private func makeItem(_ book: LoadedAudiobook, part: Int) -> AVPlayerItem? {
        guard book.parts.indices.contains(part) else { return nil }
        let song = book.parts[part].song
        let url = localFileURL(song.id)
            ?? client.streamURL(songId: song.id, format: "raw", maxBitRate: nil, estimateContentLength: true)
        guard let url else { return nil }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = url.isFileURL ? 0 : 60
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = !url.isFileURL
        // Spoken word: keep pitch natural at any speed.
        item.audioTimePitchAlgorithm = .timeDomain
        let key = ObjectIdentifier(item)
        itemParts[key] = part
        itemStatusObservers[key] = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch item.status {
                case .readyToPlay:
                    self.applyPendingSeekIfReady(item)
                case .failed:
                    self.handleItemFailure(item)
                default:
                    break
                }
            }
        }
        return item
    }

    private func applyPendingSeekIfReady(_ item: AVPlayerItem) {
        guard let pending = pendingSeek, pending.item === item, item.status == .readyToPlay else { return }
        pendingSeek = nil
        let gen = generation
        player.seek(to: CMTime(seconds: pending.offset, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, gen == self.generation, self.wantsToPlay else { return }
                self.player.play()
                self.player.rate = Float(self.playbackSpeed)
            }
        }
    }

    private func handleItemFailure(_ item: AVPlayerItem) {
        let message = item.error?.localizedDescription ?? "Playback failed"
        DromeDiagnostics.log("audiobook item failed: \(message)")
        guard item === player.currentItem else { return }
        errorMessage = "Couldn't play this part: \(message)"
        wantsToPlay = false
        isPlaying = false
        clock.setPlaying(false)
    }

    private func seek(to time: TimeInterval, keepPlaying: Bool) {
        guard let loaded else { return }
        let target = max(0, min(time, max(0, loaded.duration - 0.5)))
        let (part, offset) = loaded.locate(target)
        position = target
        if part == partIndex, let item = player.currentItem, itemParts[ObjectIdentifier(item)] == part {
            if item.status == .readyToPlay {
                player.seek(to: CMTime(seconds: offset, preferredTimescale: 600),
                            toleranceBefore: .zero, toleranceAfter: .zero)
            } else {
                pendingSeek = (item, offset)
            }
        } else {
            buildQueue(loaded, at: target)
            if keepPlaying && wantsToPlay {
                player.play()
                player.rate = Float(playbackSpeed)
            }
        }
        chapterIndex = loaded.chapterIndex(at: target) ?? chapterIndex
        clock.set(elapsed: target, duration: loaded.duration)
        saveProgress(forceServer: false)
        updateNowPlaying()
    }

    // MARK: - Observers

    private func setupObservers() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                self?.tick(time)
            }
        }

        observers.append(player.observe(\.rate, options: [.new]) { [weak self] player, _ in
            let playing = player.rate > 0.01
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying != playing else { return }
                self.isPlaying = playing
                self.clock.setPlaying(playing)
                self.updateNowPlaying()
            }
        })

        observers.append(player.observe(\.currentItem, options: [.new]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                self?.currentItemChanged(player.currentItem)
            }
        })

        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] note in
            let item = note.object as? AVPlayerItem
            MainActor.assumeIsolated {
                guard let self, let item, let part = self.itemParts[ObjectIdentifier(item)],
                      let loaded = self.loaded else { return }
                if part == loaded.parts.count - 1 {
                    self.finishBook()
                }
            }
        })

        #if os(iOS)
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            let info = note.userInfo
            MainActor.assumeIsolated { self?.handleInterruption(info) }
        })
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            let info = note.userInfo
            MainActor.assumeIsolated { self?.handleRouteChange(info) }
        })
        notificationTokens.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveProgress(forceServer: true) }
        })
        #endif
    }

    private func tick(_ time: CMTime) {
        guard let loaded, let item = player.currentItem,
              let part = itemParts[ObjectIdentifier(item)],
              loaded.parts.indices.contains(part) else { return }
        // A pending seek means the item still reports 0 — keep the target.
        if pendingSeek?.item === item { return }
        let local = CMTimeGetSeconds(time)
        guard local.isFinite else { return }
        partIndex = part
        let global = min(loaded.duration, loaded.parts[part].start + max(0, local))
        position = global
        clock.set(elapsed: global, duration: loaded.duration)

        let newChapter = loaded.chapterIndex(at: global) ?? chapterIndex
        if newChapter != chapterIndex {
            let crossedForward = newChapter == chapterIndex + 1 && isPlaying
            chapterIndex = newChapter
            if crossedForward, shouldPauseAtChapterEnd?() == true {
                // Sleep timer: stop right at the start of the next chapter.
                seek(to: loaded.chapters[newChapter].start, keepPlaying: false)
                pause()
            }
            updateNowPlaying()
        } else if isPlaying {
            updateNowPlayingElapsed()
        }

        if isPlaying {
            let now = Date()
            if now.timeIntervalSince(lastLocalSave) >= 10 {
                saveProgress(forceServer: now.timeIntervalSince(lastServerSync) >= 60)
            }
        }
    }

    private func currentItemChanged(_ item: AVPlayerItem?) {
        guard let loaded else { return }
        guard let item, let part = itemParts[ObjectIdentifier(item)] else { return }
        if part != partIndex {
            partIndex = part
            // New file: move the server resume point to it.
            saveProgress(forceServer: true)
        }
        enqueueNext(after: part, book: loaded)
    }

    private func finishBook() {
        guard let loaded else { return }
        wantsToPlay = false
        isPlaying = false
        clock.setPlaying(false)
        position = loaded.duration
        library.store.setProgress(
            AudiobookProgress(position: loaded.duration, duration: loaded.duration,
                              updatedAt: Date(), finished: true),
            for: loaded.book.id)
        library.noteProgressChanged()
        let songIDs = loaded.parts.map(\.song.id)
        Task { [client] in
            for id in songIDs { try? await client.deleteBookmark(songID: id) }
        }
        syncedSongID = nil
        updateNowPlaying()
        DromeDiagnostics.log("audiobook finished «\(loaded.book.title)»")
    }

    // MARK: - Progress

    private func saveProgress(forceServer: Bool) {
        guard let loaded else { return }
        let now = Date()
        lastLocalSave = now
        let finished = loaded.duration > 0 && position >= loaded.duration - 1
        library.store.setProgress(
            AudiobookProgress(position: position, duration: loaded.duration,
                              updatedAt: now, finished: finished),
            for: loaded.book.id)
        library.noteProgressChanged()
        #if DEBUG && os(iOS)
        if ReadAlongUITestFixture.isActive { return }
        #endif
        guard forceServer, position > 5, !finished else { return }
        lastServerSync = now
        let (part, offset) = loaded.locate(position)
        guard loaded.parts.indices.contains(part) else { return }
        let songID = loaded.parts[part].song.id
        let previous = syncedSongID
        syncedSongID = songID
        let ms = Int64(offset * 1000)
        Task { [client] in
            do {
                try await client.createBookmark(songID: songID, positionMs: ms, comment: "Boop audiobook")
                // One resume point per book: drop the previous file's.
                if let previous, previous != songID {
                    try? await client.deleteBookmark(songID: previous)
                }
            } catch {
                DromeDiagnostics.log("audiobook bookmark sync failed: \(error.localizedDescription)")
            }
        }
    }

    nonisolated static func smartRewindSeconds(pausedFor seconds: TimeInterval) -> TimeInterval {
        switch seconds {
        case ..<10: return 0
        case ..<300: return 3
        case ..<3600: return 10
        default: return 20
        }
    }

    // MARK: - Audio session

    private func activateAudioSession() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
            try session.setActive(true, options: [])
        } catch {
            DromeDiagnostics.log("audiobook session error: \(error.localizedDescription)")
        }
        #endif
    }

    #if os(iOS)
    private func handleInterruption(_ info: [AnyHashable: Any]?) {
        guard let info,
              let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            guard wantsToPlay || isPlaying else { return }
            resumeAfterInterruption = true
            interruptionBeganAt = Date()
            interruptionInvolvedCall = !callObserver.calls.isEmpty
            wantsToPlay = false
            isPlaying = false
            clock.setPlaying(false)
            pausedAt = Date()
            saveProgress(forceServer: true)
        case .ended:
            let options = (info[AVAudioSessionInterruptionOptionKey] as? UInt)
                .map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
            let duration = interruptionBeganAt.map { Date().timeIntervalSince($0) } ?? 0
            let involvedCall = interruptionInvolvedCall || !callObserver.calls.isEmpty
            let allowed = PlaybackResilience.shouldResumeAfterInterruption(
                duration: duration,
                involvedCall: involvedCall,
                appActive: UIApplication.shared.applicationState == .active,
                routeDisconnected: false)
            let resume = resumeAfterInterruption && options.contains(.shouldResume)
                && allowed && AudioFocus.shared.isOwner(.audiobook) && loaded != nil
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
        // Headphones / AirPods came out: pause instead of playing out loud.
        if PlaybackResilience.shouldPauseWhenRouteLost(previousOutputs: before, currentOutputs: now),
           wantsToPlay || isPlaying {
            pause()
        }
    }
    #endif

    // MARK: - Now Playing / remote commands

    private func updateNowPlaying() {
        #if os(iOS)
        guard AudioFocus.shared.isOwner(.audiobook), let loaded else { return }
        let chapter = currentChapter
        var info: [String: Any] = [:]
        if let chapter, loaded.chapters.count > 1 {
            info[MPMediaItemPropertyTitle] = chapter.title
            info[MPMediaItemPropertyArtist] = loaded.book.displayAuthor
            info[MPMediaItemPropertyAlbumTitle] = loaded.book.title
            info[MPMediaItemPropertyPlaybackDuration] = chapter.duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(0, position - chapter.start)
            info[MPNowPlayingInfoPropertyChapterNumber] = chapter.index
            info[MPNowPlayingInfoPropertyChapterCount] = loaded.chapters.count
        } else {
            info[MPMediaItemPropertyTitle] = loaded.book.title
            info[MPMediaItemPropertyArtist] = loaded.book.displayAuthor
            info[MPMediaItemPropertyPlaybackDuration] = loaded.duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
        }
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? playbackSpeed : 0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = playbackSpeed
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #endif
    }

    private func updateNowPlayingElapsed() {
        #if os(iOS)
        guard AudioFocus.shared.isOwner(.audiobook),
              var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        let chapterStart = (loaded?.chapters.count ?? 0) > 1 ? (currentChapter?.start ?? 0) : 0
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(0, position - chapterStart)
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? playbackSpeed : 0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #endif
    }

    private func loadArtwork(for book: Audiobook) {
        artworkTask?.cancel()
        guard let url = client.coverArtURL(id: book.coverArt, size: 1024, preferFullSize: true) else { return }
        let session = client.imageSession
        artworkTask = Task { [weak self] in
            guard let (data, _) = try? await session.data(from: url),
                  let image = UIImage(data: data) else { return }
            let art = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            await MainActor.run {
                guard let self, !Task.isCancelled, self.loaded?.book.id == book.id else { return }
                self.artwork = art
                self.updateNowPlaying()
            }
        }
    }

    private func setupRemoteCommands() {
        #if os(iOS)
        guard !commandsConfigured else { return }
        commandsConfigured = true
        let center = MPRemoteCommandCenter.shared()
        // Weak self everywhere: the command center is global and outlives an
        // account switch; targets are removed again in `shutdown()`.
        func add(_ command: MPRemoteCommand,
                 owner: Bool = true,
                 _ work: @escaping @MainActor (AudiobookPlayer, MPRemoteCommandEvent) -> Void) {
            let token = command.addTarget { [weak self] event in
                let allowed = owner
                    ? AudioFocus.shared.isOwner(.audiobook)
                    : AudioFocus.shared.allowsRemotePlayback(for: .audiobook)
                guard allowed, let self, self.loaded != nil else { return .commandFailed }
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
        // Car steering-wheel buttons send next/previous track.
        add(center.nextTrackCommand) { player, _ in player.skipForward() }
        add(center.previousTrackCommand) { player, _ in player.skipBackward() }
        add(center.changePlaybackRateCommand) { player, event in
            if let event = event as? MPChangePlaybackRateCommandEvent {
                player.playbackSpeed = Double(event.playbackRate)
            }
        }
        add(center.changePlaybackPositionCommand) { player, event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return }
            // Lock screen scrubs the current chapter.
            let base = (player.loaded?.chapters.count ?? 0) > 1 ? (player.currentChapter?.start ?? 0) : 0
            player.seek(to: base + event.positionTime)
        }
        AudioFocus.shared.applyRemoteCommandSurface()
        #endif
    }

    /// Intervals the lock screen should offer while a book owns focus.
    var remoteSkipIntervals: (back: Double, forward: Double) {
        (skipBackSeconds, skipForwardSeconds)
    }

    func shutdown() {
        stop()
        for (command, token) in remoteTargets { command.removeTarget(token) }
        remoteTargets.removeAll()
        commandsConfigured = false
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        observers.removeAll()
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
        notificationTokens.removeAll()
    }
}
