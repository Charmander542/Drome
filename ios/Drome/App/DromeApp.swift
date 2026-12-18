import SwiftUI

@main
struct DromeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var env = AppEnvironment()
    /// Cold launch only — App state survives backgrounding, so this stays false after.
    @State private var showSplash = LaunchSplash.shouldShow

    var body: some Scene {
        WindowGroup {
            // System `UILaunchScreen` hands off to the `LaunchSplash` intro, which
            // starts on the identical frame and fades out after ~2.9s (tap skips).
            ZStack {
                RootView()
                    .environmentObject(env)
                    .environmentObject(env.accounts)
                    .onOpenURL { DeepLink.open($0, env: env) }
                    .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                        if let url = activity.webpageURL {
                            DeepLink.open(url, env: env)
                        }
                    }
                    .onChange(of: scenePhase) { _, phase in
                        switch phase {
                        case .active:
                            DromeDiagnostics.log("scene active")
                            DeepLink.consumePending(env: env)
                            IdentifyCenter.shared.consumePendingRequest()
                            PodcastFeedSync.refreshIfNeeded(manager: env.podcastManager)
                            CleanMode.refreshIfNeeded(env.session?.wishlist)
                            if let session = env.session {
                                // Stamp no-op when corpus is fresh (Aura refreshIfNeeded).
                                LibraryMirrorSync.refreshIfNeeded(session: session)
                            }
                        case .inactive:
                            DromeDiagnostics.log("scene inactive")
                        case .background:
                            DromeDiagnostics.log("scene background")
                        @unknown default:
                            break
                        }
                    }
                if showSplash {
                    LaunchSplash { showSplash = false }
                        .ignoresSafeArea()
                        .zIndex(1)
                }
            }
        }
    }
}
