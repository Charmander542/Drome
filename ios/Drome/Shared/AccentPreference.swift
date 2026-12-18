import SwiftUI
import Combine

/// Ready-made accents plus a system colour picker (Aura-style).
enum DromeAccentColor: String, CaseIterable, Identifiable {
    case amber = "Amber"
    case pink = "Pink"
    case red = "Red"
    case orange = "Orange"
    case yellow = "Yellow"
    case green = "Green"
    case teal = "Teal"
    case blue = "Blue"
    case indigo = "Indigo"
    case purple = "Purple"
    case custom = "Custom"

    var id: String { rawValue }

    /// Presets shown as swatches (excludes custom).
    static var presets: [DromeAccentColor] { allCases.filter { $0 != .custom } }

    static let `default`: DromeAccentColor = .amber

    /// First-open custom picker colour — warm amber, matching Drome’s default.
    static let defaultCustomRGB: [Double] = [0.95, 0.65, 0.22]

    func color(customRGB: [Double]) -> Color {
        switch self {
        case .custom:
            let rgb = customRGB.count == 3 ? customRGB : Self.defaultCustomRGB
            return Color(.sRGB, red: rgb[0], green: rgb[1], blue: rgb[2])
        case .amber: return Color(red: 0.95, green: 0.65, blue: 0.22)
        case .pink: return .pink
        case .red: return .red
        case .orange: return .orange
        case .yellow: return .yellow
        case .green: return .green
        case .teal: return .teal
        case .blue: return .blue
        case .indigo: return .indigo
        case .purple: return .purple
        }
    }
}

/// Persisted accent selection. `RootView` / chrome observe this for live tint;
/// `DromeTheme.accent` reads `cachedColor`. Never remount the signed-in tree for
/// colour changes — only account switches should rebuild session UI.
final class AccentStore: ObservableObject {
    static let shared = AccentStore()

    private static let presetKey = "drome.accent.preset"
    private static let rgbKey = "drome.accent.customRGB"

    /// Snapshot for `DromeTheme.accent` from any isolation domain.
    nonisolated(unsafe) private(set) static var cachedColor: Color =
        DromeAccentColor.default.color(customRGB: DromeAccentColor.defaultCustomRGB)

    @Published private(set) var preset: DromeAccentColor
    @Published private(set) var customRGB: [Double]

    var color: Color { preset.color(customRGB: customRGB) }

    private init() {
        let raw = UserDefaults.standard.string(forKey: Self.presetKey) ?? DromeAccentColor.default.rawValue
        preset = DromeAccentColor(rawValue: raw) ?? .default
        if let stored = UserDefaults.standard.array(forKey: Self.rgbKey) as? [Double], stored.count == 3 {
            customRGB = stored.map { min(max($0, 0), 1) }
        } else {
            customRGB = DromeAccentColor.defaultCustomRGB
        }
        Self.cachedColor = color
        #if os(iOS) || os(macOS) || os(tvOS)
        // A colour picked on another device, through iCloud.
        NotificationCenter.default.addObserver(
            forName: .boopCloudSettingsChanged, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { AccentStore.shared.reloadFromDefaults() }
        }
        #endif
    }

    private func reloadFromDefaults() {
        let raw = UserDefaults.standard.string(forKey: Self.presetKey) ?? DromeAccentColor.default.rawValue
        let nextPreset = DromeAccentColor(rawValue: raw) ?? .default
        var nextRGB = customRGB
        if let stored = UserDefaults.standard.array(forKey: Self.rgbKey) as? [Double], stored.count == 3 {
            nextRGB = stored.map { min(max($0, 0), 1) }
        }
        guard nextPreset != preset || nextRGB != customRGB else { return }
        preset = nextPreset
        customRGB = nextRGB
        Self.cachedColor = color
        AccentSignal.shared.color = color
    }

    func setPreset(_ value: DromeAccentColor) {
        guard value != .custom else {
            if preset != .custom {
                preset = .custom
                persist()
            }
            return
        }
        guard value != preset else { return }
        preset = value
        persist()
    }

    func setCustomRGB(_ rgb: [Double]) {
        guard rgb.count == 3 else { return }
        let next = rgb.map { min(max($0, 0), 1) }
        guard next != customRGB || preset != .custom else { return }
        customRGB = next
        if preset != .custom { preset = .custom }
        persist()
        objectWillChange.send()
    }

    private func persist() {
        UserDefaults.standard.set(preset.rawValue, forKey: Self.presetKey)
        UserDefaults.standard.set(customRGB, forKey: Self.rgbKey)
        Self.cachedColor = color
        AccentSignal.shared.color = color
    }
}

/// Observation hook for `DromeTheme.accent`. Any view body that reads the
/// accent registers a dependency here, so it redraws when the colour changes
/// even though it never observes `AccentStore` itself. Written on the main
/// thread only (from `AccentStore`).
@Observable
final class AccentSignal {
    nonisolated(unsafe) static let shared = AccentSignal()
    // Seeded from the saved choice (not the amber default) whichever of the
    // two is touched first. AccentStore's init never touches this type.
    var color: Color = AccentStore.shared.color
}

private struct DromeAccentKey: EnvironmentKey {
    static let defaultValue: Color = DromeAccentColor.default.color(
        customRGB: DromeAccentColor.defaultCustomRGB)
}

extension EnvironmentValues {
    var dromeAccent: Color {
        get { self[DromeAccentKey.self] }
        set { self[DromeAccentKey.self] = newValue }
    }
}
