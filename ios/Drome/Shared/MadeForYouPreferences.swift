import Foundation

/// Settings for the on-device Made for you shelf (Home).
///
/// Defaults: time-of-day mix, season mix, numbered Daily Mix packs.
/// The weather mix waits to be turned on (it needs location).
/// New Picks appears automatically when the wishlist companion is attached.
/// Vibe Tuner stays a separate Home control — not shelf cards.
enum MadeForYouPreferences {
    private static let prefix = "drome.mfy."

    static let daypartKey = prefix + "daypart"
    static let seasonalKey = prefix + "seasonal"
    static let weatherKey = prefix + "weather"
    static let dailyMixesKey = prefix + "dailyMixes"
    static let lengthKey = prefix + "length"
    static let excludedGenresKey = prefix + "excludedGenres"

    /// Legacy keys kept so old installs don’t crash; unused by the shelf.
    static let discoveryKey = prefix + "discovery"
    static let nonstopKey = prefix + "nonstop"
    static let genreMixesKey = prefix + "genreMixes"

    private static func flag(_ key: String, default defaultValue: Bool) -> Bool {
        guard UserDefaults.standard.object(forKey: key) != nil else { return defaultValue }
        return UserDefaults.standard.bool(forKey: key)
    }

    /// Morning / Afternoon / Evening / Late Night card.
    static var daypartEnabled: Bool {
        get { flag(daypartKey, default: true) }
        set { UserDefaults.standard.set(newValue, forKey: daypartKey) }
    }

    /// Christmas, Halloween… when one's near; otherwise the season.
    static var seasonalEnabled: Bool {
        get { flag(seasonalKey, default: true) }
        set { UserDefaults.standard.set(newValue, forKey: seasonalKey) }
    }

    /// Rainy Day, Snow Day, Heat Wave… from approximate location and Apple
    /// Weather. Off until turned on in Settings (that's when location is asked for).
    static var weatherEnabled: Bool {
        get { flag(weatherKey, default: false) }
        set { UserDefaults.standard.set(newValue, forKey: weatherKey) }
    }

    /// Numbered Daily Mix 1…N from listening clusters.
    static var dailyMixesEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: dailyMixesKey) != nil {
                return UserDefaults.standard.bool(forKey: dailyMixesKey)
            }
            return true
        }
        set { UserDefaults.standard.set(newValue, forKey: dailyMixesKey) }
    }

    static var length: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: lengthKey)
            return v > 0 ? v : 40
        }
        set { UserDefaults.standard.set(newValue, forKey: lengthKey) }
    }

    /// Lowercased genre display names left out of Made for you cards.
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
        daypartEnabled || dailyMixesEnabled || seasonalEnabled || weatherEnabled
    }

    /// Fingerprint so Settings can rebuild when the user leaves the page.
    static var signature: String {
        let excluded = excludedGenres.sorted().joined(separator: ",")
        let cards = [daypartEnabled, dailyMixesEnabled, seasonalEnabled, weatherEnabled]
            .map { $0 ? "1" : "0" }
            .joined()
        return "\(cards)|\(length)|\(excluded)|mfy-v3"
    }
}
