import Foundation
import Combine

/// Shared sleep timer for music and podcasts.
///
/// Lives behind Now Playing — not a Settings toggle. Fires once: pauses
/// whichever engine is playing, then clears itself. Supports a fixed countdown
/// or “end of this track” (Aura / Spotify-style).
@MainActor
final class SleepTimerController: ObservableObject {
    enum Mode: Equatable {
        case minutes(Int)
        case endOfTrack
    }

    /// Preset chips / list rows (Spotify + Aura set).
    static let presets = [5, 10, 15, 30, 45, 60]

    @Published private(set) var mode: Mode?
    @Published private(set) var endsAt: Date?

    private var task: Task<Void, Never>?
    private var pauseMusic: (() -> Void)?
    private var pausePodcast: (() -> Void)?

    var isActive: Bool { mode != nil }

    var selectedMinutes: Int? {
        if case .minutes(let minutes) = mode { return minutes }
        return nil
    }

    var isEndOfTrack: Bool {
        if case .endOfTrack = mode { return true }
        return false
    }

    /// Remaining time label for menus / sheets.
    var remainingLabel: String? {
        switch mode {
        case .endOfTrack:
            return "Ends after this track"
        case .minutes:
            guard let endsAt else { return nil }
            let seconds = max(0, endsAt.timeIntervalSinceNow)
            let minutes = Int(ceil(seconds / 60))
            if minutes <= 1 { return "About 1 min left" }
            return "\(minutes) min left"
        case .none:
            return nil
        }
    }

    func bind(pauseMusic: @escaping () -> Void, pausePodcast: @escaping () -> Void) {
        self.pauseMusic = pauseMusic
        self.pausePodcast = pausePodcast
    }

    func schedule(minutes: Int) {
        guard minutes > 0 else {
            cancel()
            return
        }
        task?.cancel()
        mode = .minutes(minutes)
        let deadline = Date().addingTimeInterval(TimeInterval(minutes * 60))
        endsAt = deadline
        task = Task { [weak self] in
            let nanos = UInt64(minutes) * 60 * 1_000_000_000
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.fire()
            }
        }
        DromeDiagnostics.logPlayer("sleep timer → \(minutes)m")
    }

    func scheduleEndOfTrack() {
        task?.cancel()
        task = nil
        endsAt = nil
        mode = .endOfTrack
        DromeDiagnostics.logPlayer("sleep timer → end of track")
    }

    /// Called when the current song finishes naturally. Returns `true` when
    /// this timer consumed the end (paused) so the player should not advance.
    @discardableResult
    func consumeNaturalTrackEnd() -> Bool {
        guard case .endOfTrack = mode else { return false }
        fire()
        return true
    }

    func cancel() {
        task?.cancel()
        task = nil
        endsAt = nil
        mode = nil
        DromeDiagnostics.logPlayer("sleep timer → off")
    }

    private func fire() {
        DromeDiagnostics.logPlayer("sleep timer fired → pause")
        pauseMusic?()
        pausePodcast?()
        task = nil
        endsAt = nil
        mode = nil
    }
}
