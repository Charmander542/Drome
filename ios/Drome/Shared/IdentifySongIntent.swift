import AppIntents
import Foundation

/// "Identify Song": opens Drome and starts listening. Shared by the app
/// (Siri, Shortcuts, Action button) and the widget extension (Control
/// Center button).
struct IdentifySongIntent: AppIntent {
    static var title: LocalizedStringResource = "Identify Song"
    static var description = IntentDescription(
        "Listen to the music around you, then play it from your library or add it to your wishlist.")
    static var openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        IdentifySongBridge.request()
        return .result()
    }
}

/// Hands an "Identify Song" request to the app, whichever process the
/// intent ran in: an App Group flag the app reads when it becomes active,
/// plus a direct call when the intent runs inside the app.
enum IdentifySongBridge {
    private static let key = "identify-song-requested-at"
    /// A request older than this (the app never opened) is dropped.
    private static let freshness: TimeInterval = 90

    /// Set by the app at launch; nil in the widget extension.
    @MainActor static var inAppHandler: (() -> Void)?

    static func request() {
        UserDefaults(suiteName: WidgetRecentStore.appGroupID)?
            .set(Date().timeIntervalSince1970, forKey: key)
        Task { @MainActor in
            if let handler = inAppHandler {
                _ = consumePending()
                handler()
            }
        }
    }

    /// True once per fresh request.
    static func consumePending() -> Bool {
        guard let defaults = UserDefaults(suiteName: WidgetRecentStore.appGroupID) else { return false }
        let at = defaults.double(forKey: key)
        guard at > 0 else { return false }
        defaults.removeObject(forKey: key)
        return Date().timeIntervalSince1970 - at < freshness
    }
}
