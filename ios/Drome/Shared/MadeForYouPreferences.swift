import Foundation

/// Settings for the on-device Daily Mixes shelf (Home).
///
/// Defaults: numbered Daily Mixes from listening. Optional Nonstop / Fresh Finds.
/// Vibe Tuner stays a separate Home control — not shelf cards.
enum MadeForYouPreferences {
    private static let prefix = "drome.mfy."

    static let dailyMixesKey = prefix + "dailyMixes"
    static let discoveryKey = prefix + "discovery"
    static let nonstopKey = prefix + "nonstop"
    static let lengthKey = prefix + "length"
    static let excludedGenresKey = prefix + "excludedGenres"

    /// Legacy keys — still read so old installs don't explode; no longer drive the shelf.
    static let daypartKey = prefix + "daypart"
    static let genreMixesKey = prefix + "genreMixes"

    private static func flag(_ key: String, default defaultValue: Bool) -> Bool {
        guard UserDefaults.standard.object(forKey: key) != nil else { return defaultValue }
        return UserDefaults.standard.bool(forKey: key)
    }

    /// Numbered Daily Mix 1…N from listening clusters.
    static var dailyMixesEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: dailyMixesKey) != nil {
                return UserDefaults.standard.bool(forKey: dailyMixesKey)
            }
            // Migrate: old daypart toggle was the main shelf switch.
            if UserDefaults.standard.object(forKey: daypartKey) != nil {
                return UserDefaults.standard.bool(forKey: daypartKey)
            }
            return true
        }
        set { UserDefaults.standard.set(newValue, forKey: dailyMixesKey) }
    }

    static var discoveryEnabled: Bool {
        get { flag(discoveryKey, default: false) }
        set { UserDefaults.standard.set(newValue, forKey: discoveryKey) }
    }

    /// Endless liked + nearby + unheard station card.
    static var nonstopEnabled: Bool {
        get { flag(nonstopKey, default: false) }
        set { UserDefaults.standard.set(newValue, forKey: nonstopKey) }
    }

    static var length: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: lengthKey)
            return v > 0 ? v : 40
        }
        set { UserDefaults.standard.set(newValue, forKey: lengthKey) }
    }

    /// Lowercased genre display names left out of every Daily Mix card.
    static var excludedGenres: Set<String> {
        get {
            Set((UserDefaults.standard.string(forKey: excludedGenresKey) ?? "")
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty })
        }
        set {
            UserDefaults.standard.set(
                newValue.sorted().joined(separator: "\n"),
                forKey: excludedGenresKey)
        }
    }

    static var anyShelfEnabled: Bool {
        dailyMixesEnabled || discoveryEnabled || nonstopEnabled
    }

    /// Fingerprint so Settings can rebuild when the user leaves the page.
    static var signature: String {
        let excluded = excludedGenres.sorted().joined(separator: ",")
        return "\(dailyMixesEnabled ? 1 : 0)\(discoveryEnabled ? 1 : 0)\(nonstopEnabled ? 1 : 0)|\(length)|\(excluded)|daily-v2"
    }
}
