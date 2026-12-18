#if os(iOS) || os(macOS)
import AVFoundation
import Foundation

/// Plays Arcade clips on players of its own, so the music queue, play counts
/// and Now Playing are never touched. Each round gets a player that is
/// loaded and parked at the clip start ahead of time, so tapping play is
/// instant; a longer reveal replays from the top of the clip.
@MainActor
final class GameClipPlayer: ObservableObject {
    enum State: Equatable {
        case idle
        case loading
        case playing
        /// The clip played to its length.
        case finished
        /// Couldn't load in time (offline, server down).
        case failed
    }

    @Published private(set) var state: State = .idle
    /// Seconds into the current clip.
    @Published private(set) var elapsed: Double = 0
    /// Length of the clip being played.
    @Published private(set) var length: Double = 0
    /// Smoothed loudness 0...1 for the orb (a gentle fake: AVPlayer gives no
    /// meter, so it breathes with time while audio plays).
    @Published private(set) var pulse: Double = 0

    private struct Slot {
        let player: AVPlayer
        let start: Double
    }

    private let streamURL: (String) -> URL?
    private var slots: [String: Slot] = [:]
    private var order: [String] = []
    private var activeID: String?
    private var observer: Any?
    private weak var observed: AVPlayer?
    private var watchdog: Task<Void, Never>?
    private var starter: Task<Void, Never>?
    /// Times this clip went back to its start after playing from short of it.
    private var reseeks = 0

    init(streamURL: @escaping (String) -> URL?) {
        self.streamURL = streamURL
    }

    /// Starts loading clips ahead of time. Keeps the last few players alive.
    func prepare(_ tracks: [GameTrack]) {
        for track in tracks where slots[track.id] == nil {
            guard let url = streamURL(track.id) else { continue }
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 24
            let player = AVPlayer(playerItem: item)
            player.automaticallyWaitsToMinimizeStalling = true
            slots[track.id] = Slot(player: player, start: track.clipStart)
            order.append(track.id)
            player.seek(to: CMTime(seconds: track.clipStart, preferredTimescale: 600),
                        toleranceBefore: .zero,
                        toleranceAfter: CMTime(seconds: 0.2, preferredTimescale: 600))
        }
        trim()
    }

    /// Plays `length` seconds from the clip start.
    func play(_ track: GameTrack, length: Double) {
        // A failed item stays failed, so a retry gets a fresh one.
        if let slot = slots[track.id], slot.player.currentItem?.status != .readyToPlay,
           slot.player.currentItem?.status != .unknown {
            drop(track.id)
        }
        prepare([track])
        guard let slot = slots[track.id] else {
            state = .failed
            return
        }
        pauseActive()
        activeID = track.id
        self.length = length
        elapsed = 0
        reseeks = 0
        state = .loading
        activateAudioSession()
        attachObserver(to: slot.player, trackID: track.id, start: slot.start)
        starter?.cancel()
        starter = Task { @MainActor [weak self] in
            await self?.start(slot, trackID: track.id)
        }
        watchdog?.cancel()
        watchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 9_000_000_000)
            guard let self, !Task.isCancelled, self.activeID == track.id, self.state == .loading else { return }
            self.starter?.cancel()
            slot.player.pause()
            self.state = .failed
        }
    }

    /// Waits for the item to be ready (seeking with a completion handler
    /// before that throws), lands on the clip start, then plays.
    private func start(_ slot: Slot, trackID: String) async {
        while slot.player.currentItem?.status == .unknown {
            try? await Task.sleep(nanoseconds: 40_000_000)
            guard !Task.isCancelled, activeID == trackID, state == .loading else { return }
        }
        guard !Task.isCancelled, activeID == trackID, state == .loading else { return }
        guard let item = slot.player.currentItem, item.status == .readyToPlay else {
            watchdog?.cancel()
            state = .failed
            return
        }
        // A clip near the end of a short song stops where the song does.
        let duration = item.duration.seconds
        if duration.isFinite, duration > slot.start + 1 {
            length = min(length, duration - slot.start)
        }
        let target = CMTime(seconds: slot.start, preferredTimescale: 600)
        _ = await slot.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        guard !Task.isCancelled, activeID == trackID, state == .loading else { return }
        // If that seek didn't land, `tick` sends it back to the clip start.
        slot.player.play()
    }

    /// Stops the clip early (a guess came in, or the round moved on).
    func stop() {
        starter?.cancel()
        watchdog?.cancel()
        pauseActive()
        switch state {
        case .playing, .loading: state = .finished
        // A failed clip shouldn't leave "Try again" on the next round.
        case .failed: state = .idle
        case .idle, .finished: break
        }
    }

    /// Lets go of every player (leaving the game).
    func reset() {
        starter?.cancel()
        watchdog?.cancel()
        pauseActive()
        detachObserver()
        for slot in slots.values {
            slot.player.replaceCurrentItem(with: nil)
        }
        slots.removeAll()
        order.removeAll()
        activeID = nil
        state = .idle
        elapsed = 0
        pulse = 0
    }

    private func pauseActive() {
        if let activeID, let slot = slots[activeID] {
            slot.player.pause()
        }
        pulse = 0
    }

    private func trim() {
        while order.count > 4 {
            let oldest = order.removeFirst()
            guard oldest != activeID, let slot = slots.removeValue(forKey: oldest) else { continue }
            slot.player.pause()
            slot.player.replaceCurrentItem(with: nil)
        }
    }

    private func drop(_ trackID: String) {
        guard let slot = slots.removeValue(forKey: trackID) else { return }
        order.removeAll { $0 == trackID }
        if observed === slot.player { detachObserver() }
        slot.player.pause()
        slot.player.replaceCurrentItem(with: nil)
    }

    private func attachObserver(to player: AVPlayer, trackID: String, start: Double) {
        detachObserver()
        observed = player
        observer = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 30), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                self?.tick(time: time.seconds, player: player, trackID: trackID, start: start)
            }
        }
    }

    private func detachObserver() {
        if let observer, let observed {
            observed.removeTimeObserver(observer)
        }
        observer = nil
        observed = nil
    }

    private func tick(time: Double, player: AVPlayer, trackID: String, start: Double) {
        guard activeID == trackID, state == .loading || state == .playing else { return }
        if state == .loading, player.timeControlStatus == .playing {
            state = .playing
            watchdog?.cancel()
        }
        guard state == .playing else { return }
        // Playing from short of the clip (a seek that didn't land) would
        // give away the song's opening: go back to the clip start.
        if time < start - 0.3 {
            reseeks += 1
            if reseeks > 2 {
                player.pause()
                pulse = 0
                state = .failed
            } else {
                player.seek(to: CMTime(seconds: start, preferredTimescale: 600),
                            toleranceBefore: .zero, toleranceAfter: .zero)
            }
            return
        }
        elapsed = max(0, min(length, time - start))
        let breathing = 0.55 + 0.45 * abs(sin(elapsed * 5.3)) * (0.7 + 0.3 * sin(elapsed * 1.7))
        pulse = pulse * 0.6 + breathing * 0.4
        // Also done when the audio stopped by itself: the song ended, a call
        // came in, or the stream failed. Only `pauseActive` pauses on purpose,
        // and it never leaves the state at .playing.
        if time - start >= length || player.timeControlStatus == .paused {
            player.pause()
            pulse = 0
            state = .finished
        }
    }

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [])
        try? session.setActive(true, options: [])
    }
}
#endif
