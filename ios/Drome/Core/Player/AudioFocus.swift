import Foundation
import MediaPlayer

/// Single in-app owner of audible playback.
///
/// Music and podcast each have their own `AVPlayer`. The shared `AVAudioSession`
/// does not serialize them — without an owner, Bluetooth interruptions and
/// stacked remote-command handlers can resume both at once (or flip Now Playing
/// metadata / CarPlay transport controls).
@MainActor
enum AudioFocusOwner: Equatable {
    case none
    case music
    case podcast
    case audiobook
    case radio
    case meditation
}

@MainActor
final class AudioFocus {
    static let shared = AudioFocus()

    /// Posted on the main actor whenever `owner` changes.
    static let didChangeNotification = Notification.Name("drome.audioFocusDidChange")

    private(set) var owner: AudioFocusOwner = .none
    /// Last non-`.none` owner — used so vacant-focus remote Play only wakes
    /// the engine that was listening (not both).
    private(set) var lastOwner: AudioFocusOwner = .none

    func claim(_ next: AudioFocusOwner) {
        guard next != .none else {
            releaseAll()
            return
        }
        lastOwner = next
        guard owner != next else {
            applyRemoteCommandSurface()
            return
        }
        owner = next
        DromeDiagnostics.logPlayer("audioFocus → \(label(next))")
        applyRemoteCommandSurface()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    func release(_ source: AudioFocusOwner) {
        guard owner == source else { return }
        owner = .none
        DromeDiagnostics.logPlayer("audioFocus → none (released \(label(source)))")
        applyRemoteCommandSurface()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    func releaseAll() {
        guard owner != .none else { return }
        owner = .none
        DromeDiagnostics.logPlayer("audioFocus → none")
        applyRemoteCommandSurface()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    func isOwner(_ source: AudioFocusOwner) -> Bool {
        owner == source
    }

    /// Drop sticky last-owner after a source fully tears down (e.g. podcast
    /// `stop()` cleared the episode) so the other engine can reclaim remote Play.
    func forgetLastOwner(_ source: AudioFocusOwner) {
        if lastOwner == source {
            lastOwner = .none
        }
    }

    /// Whether `source` may handle Play / toggle while focus is vacant or owned.
    func allowsRemotePlayback(for source: AudioFocusOwner) -> Bool {
        switch owner {
        case .music, .podcast, .audiobook, .radio, .meditation: return source == owner
        case .none:
            if lastOwner == .none { return true }
            return lastOwner == source
        }
    }

    /// Enable the transport surface that matches the current owner. Music gets
    /// next/prev track; podcasts get ±30s skips plus next/prev (wired to the
    /// same seeks for car Bluetooth). Both engines still register handlers;
    /// they no-op unless they own focus — this just toggles which buttons the
    /// system presents.
    func applyRemoteCommandSurface() {
        #if !os(tvOS)
        let center = MPRemoteCommandCenter.shared()
        switch owner {
        case .music:
            center.playCommand.isEnabled = true
            center.pauseCommand.isEnabled = true
            center.togglePlayPauseCommand.isEnabled = true
            center.nextTrackCommand.isEnabled = true
            center.previousTrackCommand.isEnabled = true
            center.changePlaybackPositionCommand.isEnabled = true
            center.skipForwardCommand.isEnabled = false
            center.skipBackwardCommand.isEnabled = false
            center.skipForwardCommand.preferredIntervals = []
            center.skipBackwardCommand.preferredIntervals = []
            center.changePlaybackRateCommand.isEnabled = false
        case .podcast:
            center.playCommand.isEnabled = true
            center.pauseCommand.isEnabled = true
            center.togglePlayPauseCommand.isEnabled = true
            // Car Bluetooth / steering-wheel buttons almost always send
            // next/previous track — not skip. Keep both enabled so lock
            // screen shows ±30s skips and car hardware seeks the same way.
            center.nextTrackCommand.isEnabled = true
            center.previousTrackCommand.isEnabled = true
            center.changePlaybackPositionCommand.isEnabled = true
            center.skipForwardCommand.isEnabled = true
            center.skipBackwardCommand.isEnabled = true
            center.skipForwardCommand.preferredIntervals = [30]
            center.skipBackwardCommand.preferredIntervals = [30]
            center.changePlaybackRateCommand.isEnabled = false
        case .audiobook:
            // Same surface as podcasts, with the listener's own skip lengths
            // and the speed control on the lock screen / CarPlay.
            let intervals = AudiobookSkipPreferences.current
            center.playCommand.isEnabled = true
            center.pauseCommand.isEnabled = true
            center.togglePlayPauseCommand.isEnabled = true
            center.nextTrackCommand.isEnabled = true
            center.previousTrackCommand.isEnabled = true
            center.changePlaybackPositionCommand.isEnabled = true
            center.skipForwardCommand.isEnabled = true
            center.skipBackwardCommand.isEnabled = true
            center.skipForwardCommand.preferredIntervals = [NSNumber(value: intervals.forward)]
            center.skipBackwardCommand.preferredIntervals = [NSNumber(value: intervals.back)]
            center.changePlaybackRateCommand.isEnabled = true
            center.changePlaybackRateCommand.supportedPlaybackRates =
                AudiobookPlayer.speedPresets.map { NSNumber(value: $0) }
        case .meditation:
            // Play / pause, ±15 s and scrubbing — no speed control.
            center.playCommand.isEnabled = true
            center.pauseCommand.isEnabled = true
            center.togglePlayPauseCommand.isEnabled = true
            center.nextTrackCommand.isEnabled = true
            center.previousTrackCommand.isEnabled = true
            center.changePlaybackPositionCommand.isEnabled = true
            center.skipForwardCommand.isEnabled = true
            center.skipBackwardCommand.isEnabled = true
            center.skipForwardCommand.preferredIntervals = [NSNumber(value: MeditationPlayer.skipSeconds)]
            center.skipBackwardCommand.preferredIntervals = [NSNumber(value: MeditationPlayer.skipSeconds)]
            center.changePlaybackRateCommand.isEnabled = false
        case .radio:
            // Live: play / pause only — nothing to seek or skip.
            center.playCommand.isEnabled = true
            center.pauseCommand.isEnabled = true
            center.togglePlayPauseCommand.isEnabled = true
            center.nextTrackCommand.isEnabled = false
            center.previousTrackCommand.isEnabled = false
            center.changePlaybackPositionCommand.isEnabled = false
            center.skipForwardCommand.isEnabled = false
            center.skipBackwardCommand.isEnabled = false
            center.changePlaybackRateCommand.isEnabled = false
        case .none:
            // Keep play/pause available so a stale Now Playing tile can resume
            // whichever engine still has content; leave skips/next off.
            center.playCommand.isEnabled = true
            center.pauseCommand.isEnabled = true
            center.togglePlayPauseCommand.isEnabled = true
            center.nextTrackCommand.isEnabled = false
            center.previousTrackCommand.isEnabled = false
            center.skipForwardCommand.isEnabled = false
            center.skipBackwardCommand.isEnabled = false
            center.changePlaybackPositionCommand.isEnabled = false
            center.changePlaybackRateCommand.isEnabled = false
        }
        #endif
    }

    private func label(_ owner: AudioFocusOwner) -> String {
        switch owner {
        case .none: return "none"
        case .music: return "music"
        case .podcast: return "podcast"
        case .audiobook: return "audiobook"
        case .radio: return "radio"
        case .meditation: return "meditation"
        }
    }
}

/// Skip lengths the lock screen offers for audiobooks (read from the same
/// defaults `AudiobookPlayer` writes, so no player reference is needed).
enum AudiobookSkipPreferences {
    static var current: (back: Double, forward: Double) {
        let defaults = UserDefaults.standard
        let back = defaults.object(forKey: "audiobook.skipBack") as? Double ?? 15
        let forward = defaults.object(forKey: "audiobook.skipForward") as? Double ?? 30
        return (back, forward)
    }
}
