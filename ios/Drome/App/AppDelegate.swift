import UIKit
import CarPlay
import Intents
import AppIntents

final class AppDelegate: NSObject, UIApplicationDelegate {
    /// Stored so the background download session can tell the system when all
    /// events for a background launch have been handled.
    static var backgroundSessionCompletionHandler: (() -> Void)?
    /// Same, for the podcast-episode download session.
    static var podcastSessionCompletionHandler: (() -> Void)?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        DromeDiagnostics.install()
        DromeDiagnostics.log("didFinishLaunching")
        DromeShortcuts.updateAppShortcutParameters()
        PhoneWatchSession.shared.activate()
        // Control Center / Siri "Identify Song" while Drome is running.
        IdentifySongBridge.inAppHandler = { IdentifyCenter.shared.present() }
        return true
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        DromeDiagnostics.log("didEnterBackground")
        Task { @MainActor in
            if let player = AppEnvironment.shared?.session?.player {
                DromeDiagnostics.snapshotPlayer(player, note: "background")
            }
            DromeDiagnostics.flush()
        }
    }

    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        if identifier == PodcastDownloadManager.sessionIdentifier {
            Self.podcastSessionCompletionHandler = completionHandler
        } else {
            Self.backgroundSessionCompletionHandler = completionHandler
        }
    }

    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if connectingSceneSession.role == .carTemplateApplication {
            let config = UISceneConfiguration(
                name: "Drome-CarPlay",
                sessionRole: connectingSceneSession.role)
            config.delegateClass = CarPlaySceneDelegate.self
            return config
        }
        // A TV or monitor (AirPlay screen mirroring, a cable): mirrors the
        // phone unless a karaoke game puts its stage there.
        if connectingSceneSession.role == .windowExternalDisplayNonInteractive {
            let config = UISceneConfiguration(name: "Boop-KaraokeStage", sessionRole: connectingSceneSession.role)
            config.delegateClass = KaraokeStageSceneDelegate.self
            return config
        }
        return UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
    }

    func application(
        _ app: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        Task { @MainActor in
            DeepLink.open(url, env: AppEnvironment.shared)
        }
        return true
    }

    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        if intent is INPlayMediaIntent {
            return PlayMediaIntentHandler()
        }
        return nil
    }
}
