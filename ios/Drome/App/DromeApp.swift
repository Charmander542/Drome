import SwiftUI

@main
struct DromeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var env = AppEnvironment()
    @State private var showSplash = !ProcessInfo.processInfo.arguments.contains("-UITestPodcastMini")
        && !ProcessInfo.processInfo.arguments.contains("-UITestShowOnboarding")

    var body: some Scene {
        WindowGroup {
            ZStack {
                RootView()
                    .environmentObject(env)
                    .environmentObject(env.accounts)

                if showSplash {
                    SplashScreenView {
                        showSplash = false
                    }
                    .zIndex(1)
                }
            }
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
                    PodcastFeedSync.refreshIfNeeded(manager: env.podcastManager)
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
        }
    }
}
