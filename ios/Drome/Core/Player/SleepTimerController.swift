import Foundation
import Combine
#if os(iOS)
import CoreMotion
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Sleep timer options, shared by the sheet and the controller.
enum SleepTimerPreferences {
    private static let fadeKey = "drome.sleep.fadeOut"
    private static let shakeKey = "drome.sleep.shakeToExtend"
    private static let bedtimeKey = "drome.sleep.bedtime.enabled"
    private static let bedtimeStartKey = "drome.sleep.bedtime.startHour"
    private static let bedtimeEndKey = "drome.sleep.bedtime.endHour"
    private static let bedtimeMinutesKey = "drome.sleep.bedtime.minutes"

    /// Ease the volume down over the last `SleepTimerController.fadeSeconds`.
    static var fadeOut: Bool {
        get { UserDefaults.standard.object(forKey: fadeKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: fadeKey) }
    }

    /// Shake the phone to restart the timer (or resume just after it fired).
    static var shakeToExtend: Bool {
        get { UserDefaults.standard.object(forKey: shakeKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: shakeKey) }
    }

    /// Start a timer automatically when a book starts playing at night.
    static var bedtimeEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: bedtimeKey) }
        set { UserDefaults.standard.set(newValue, forKey: bedtimeKey) }
    }

    static var bedtimeStartHour: Int {
        get { UserDefaults.standard.object(forKey: bedtimeStartKey) as? Int ?? 22 }
        set { UserDefaults.standard.set(newValue, forKey: bedtimeStartKey) }
    }

    static var bedtimeEndHour: Int {
        get { UserDefaults.standard.object(forKey: bedtimeEndKey) as? Int ?? 6 }
        set { UserDefaults.standard.set(newValue, forKey: bedtimeEndKey) }
    }

    static var bedtimeMinutes: Int {
        get { UserDefaults.standard.object(forKey: bedtimeMinutesKey) as? Int ?? 30 }
        set { UserDefaults.standard.set(newValue, forKey: bedtimeMinutesKey) }
    }

    /// Whether `date` falls in the bedtime window (which may wrap past midnight).
    static func isBedtime(_ date: Date = Date(), calendar: Calendar = .current) -> Bool {
        let hour = calendar.component(.hour, from: date)
        let start = bedtimeStartHour, end = bedtimeEndHour
        if start == end { return true }
        return start < end ? (hour >= start && hour < end) : (hour >= start || hour < end)
    }
}

/// Shared sleep timer for music, podcasts, audiobooks and radio.
///
/// Lives behind Now Playing — not a Settings toggle. Fires once: pauses
/// whichever engine is playing, then clears itself. Supports a fixed countdown
/// or “end of this track” (Aura / Spotify-style).
///
/// Countdown extras (as in the dedicated audiobook apps): spoken audio fades
/// out over the last 30 s instead of cutting off, and shaking the phone
/// restarts the timer — during the fade, or for a couple of minutes after it
/// fired (that also resumes playback).
@MainActor
final class SleepTimerController: ObservableObject {
    enum Mode: Equatable {
        case minutes(Int)
        case endOfTrack
    }

    /// Preset chips / list rows (Spotify + Aura set).
    static let presets = [5, 10, 15, 30, 45, 60]
    static let fadeSeconds: TimeInterval = 30
    /// How long after firing a shake still brings the audio back.
    static let shakeWindowAfterFire: TimeInterval = 120

    @Published private(set) var mode: Mode?
    @Published private(set) var endsAt: Date?
    /// True during the closing fade.
    @Published private(set) var isFading = false

    private var task: Task<Void, Never>?
    private var pauseMusic: (() -> Void)?
    private var pausePodcast: (() -> Void)?
    /// Sets the spoken engines' volume (1 = normal). Bound by AppEnvironment.
    var setFadeGain: ((Float) -> Void)?
    /// Set when the timer pauses playback: brings back what was playing.
    var resumeAfterSleep: (() -> Void)?
    private var lastMinutes: Int?
    private var firedAt: Date?
    private var shakeWindowTask: Task<Void, Never>?
    #if os(iOS)
    private lazy var shakeDetector = ShakeDetector { [weak self] in self?.handleShake() }
    #endif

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
        restoreVolume()
        endShakeWindow()
        mode = .minutes(minutes)
        lastMinutes = minutes
        let total = TimeInterval(minutes * 60)
        endsAt = Date().addingTimeInterval(total)
        let fade = SleepTimerPreferences.fadeOut ? min(Self.fadeSeconds, total) : 0
        task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(total - fade))
            guard !Task.isCancelled else { return }
            if fade > 0 {
                self?.isFading = true
                let steps = 60
                for step in 1...steps {
                    try? await Task.sleep(for: .seconds(fade / Double(steps)))
                    guard !Task.isCancelled else { return }
                    // Ease-in curve: gentle at first, so the drop isn't abrupt.
                    let t = Double(step) / Double(steps)
                    self?.setFadeGain?(Float(1 - t * t))
                }
            }
            guard !Task.isCancelled else { return }
            self?.fire()
        }
        updateShakeDetection()
        DromeDiagnostics.logPlayer("sleep timer → \(minutes)m")
    }

    func scheduleEndOfTrack() {
        task?.cancel()
        task = nil
        restoreVolume()
        endShakeWindow()
        endsAt = nil
        mode = .endOfTrack
        updateShakeDetection()
        DromeDiagnostics.logPlayer("sleep timer → end of track")
    }

    /// Bedtime: arm a timer when a book starts playing at night, unless one
    /// is already set.
    func armBedtimeIfNeeded() {
        guard SleepTimerPreferences.bedtimeEnabled, !isActive,
              SleepTimerPreferences.isBedtime() else { return }
        DromeDiagnostics.logPlayer("sleep timer: bedtime")
        schedule(minutes: SleepTimerPreferences.bedtimeMinutes)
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
        restoreVolume()
        endShakeWindow()
        endsAt = nil
        mode = nil
        updateShakeDetection()
        DromeDiagnostics.logPlayer("sleep timer → off")
    }

    private func fire() {
        DromeDiagnostics.logPlayer("sleep timer fired → pause")
        let wasCountdown = selectedMinutes != nil
        pauseMusic?()
        pausePodcast?()
        // Back to full volume once paused, ready for the next play.
        restoreVolume()
        task = nil
        endsAt = nil
        mode = nil
        if wasCountdown, SleepTimerPreferences.shakeToExtend {
            firedAt = Date()
            shakeWindowTask?.cancel()
            shakeWindowTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.shakeWindowAfterFire))
                guard !Task.isCancelled else { return }
                self?.endShakeWindow()
                self?.updateShakeDetection()
            }
        }
        updateShakeDetection()
    }

    private func restoreVolume() {
        if isFading { isFading = false }
        setFadeGain?(1)
    }

    private func endShakeWindow() {
        firedAt = nil
        shakeWindowTask?.cancel()
        shakeWindowTask = nil
    }

    // MARK: Shake

    /// The accelerometer runs only while a countdown is on (or just fired).
    private func updateShakeDetection() {
        #if os(iOS)
        let wanted = SleepTimerPreferences.shakeToExtend && (selectedMinutes != nil || firedAt != nil)
        wanted ? shakeDetector.start() : shakeDetector.stop()
        #endif
    }

    private func handleShake() {
        guard SleepTimerPreferences.shakeToExtend, let minutes = lastMinutes else { return }
        if selectedMinutes != nil {
            DromeDiagnostics.logPlayer("sleep timer: shake → restart \(minutes)m")
            schedule(minutes: minutes)
        } else if let firedAt, Date().timeIntervalSince(firedAt) < Self.shakeWindowAfterFire {
            DromeDiagnostics.logPlayer("sleep timer: shake → resume + \(minutes)m")
            resumeAfterSleep?()
            schedule(minutes: minutes)
        } else {
            return
        }
        #if os(iOS)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
    }
}

#if os(iOS)
/// Two sharp jolts within a second = a shake. Uses raw accelerometer updates
/// (no permission needed) so it keeps working with the screen locked while
/// audio plays.
private final class ShakeDetector {
    private let motion = CMMotionManager()
    private let onShake: @MainActor () -> Void
    private var peaks: [Date] = []
    private var cooldownUntil = Date.distantPast
    /// Acceleration magnitude (in g) that counts as a jolt; resting is ~1 g.
    private let threshold = 2.3

    init(onShake: @escaping @MainActor () -> Void) {
        self.onShake = onShake
    }

    func start() {
        guard motion.isAccelerometerAvailable, !motion.isAccelerometerActive else { return }
        motion.accelerometerUpdateInterval = 1.0 / 25.0
        motion.startAccelerometerUpdates(to: .main) { [weak self] data, _ in
            guard let self, let a = data?.acceleration else { return }
            let magnitude = (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot()
            guard magnitude > self.threshold else { return }
            let now = Date()
            guard now >= self.cooldownUntil else { return }
            // One jolt spans a few samples; count it once.
            if let last = self.peaks.last, now.timeIntervalSince(last) < 0.15 { return }
            self.peaks = self.peaks.filter { now.timeIntervalSince($0) < 1.0 } + [now]
            if self.peaks.count >= 2 {
                self.peaks = []
                self.cooldownUntil = now.addingTimeInterval(1.5)
                MainActor.assumeIsolated { self.onShake() }
            }
        }
    }

    func stop() {
        guard motion.isAccelerometerActive else { return }
        motion.stopAccelerometerUpdates()
        peaks = []
    }
}
#endif
