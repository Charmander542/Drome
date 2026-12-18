import AppKit
import CoreText
import SwiftUI

/// Boop for the Mac. Everything under the interface (the player, the
/// library, downloads, lyrics, the companion client) is the iPhone app's
/// code; the window is the iPad's sidebar layout, sized for a desktop. The
/// app's shape (one main window, a menu-bar player, a Playback menu) follows
/// Aura's Mac app (adrbn/aura, GPL-3.0; see NOTICE).
@main
struct DromeMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var env = AppEnvironment()

    init() {
        // Before any view: a font registered after the first window draws
        // left the sidebar's "boop" in the system font.
        BoopFonts.register()
    }

    var body: some Scene {
        // One window, as Music has: a WindowGroup reopens extra windows on
        // relaunch, which macOS then shows as tabs.
        Window("Boop", id: "main") {
            RootView()
                .environmentObject(env)
                .environmentObject(env.accounts)
                .frame(minWidth: 940, minHeight: 600)
                // The band under the toolbar shows the page, as Home's does;
                // a page with a navigation title otherwise got a grey strip.
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .onOpenURL { DeepLink.open($0, env: env) }
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    if let url = activity.webpageURL {
                        DeepLink.open(url, env: env)
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    guard phase == .active else { return }
                    DromeDiagnostics.log("scene active")
                    DeepLink.consumePending(env: env)
                    IdentifyCenter.shared.consumePendingRequest()
                    PodcastFeedSync.refreshIfNeeded(manager: env.podcastManager)
                    CleanMode.refreshIfNeeded(env.session?.wishlist)
                    if let session = env.session {
                        LibraryMirrorSync.refreshIfNeeded(session: session)
                    }
                }
        }
        .defaultSize(width: 1280, height: 820)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands { BoopCommands(env: env) }

        // What's playing, from the menu bar, with the window closed or behind others.
        MenuBarExtra {
            MacMenuBarPlayer(env: env)
        } label: {
            Image(nsImage: Self.menuBarMark)
        }
        .menuBarExtraStyle(.window)
    }

    /// Boop's six pills as a template image, so the menu bar tints it like its neighbours.
    private static let menuBarMark: NSImage = {
        let height: CGFloat = 14
        let renderer = ImageRenderer(content: BoopMark()
            .fill(.black)
            .frame(width: height * BoopMark.aspectRatio, height: height))
        renderer.scale = 2
        let image = renderer.nsImage ?? NSImage()
        image.isTemplate = true
        image.accessibilityDescription = "Boop"
        return image
    }()
}

/// The Mac half of what the iPhone's app delegate does.
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Kept for the shared download managers, which hand these back when a
    /// background session finishes. The Mac never sets them.
    static var backgroundSessionCompletionHandler: (() -> Void)?
    static var podcastSessionCompletionHandler: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        DromeDiagnostics.install()
        DromeDiagnostics.log("didFinishLaunching (Mac)")
        BoopFonts.register()
        // Boop is dark on every device (the iPhone sets UIUserInterfaceStyle):
        // menus, alerts, sheets and scroll bars match the window.
        NSApp.appearance = NSAppearance(named: .darkAqua)
        MacSpaceKey.install()
        Task { @MainActor in
            // "Identify Song" from Shortcuts while Boop is running.
            IdentifySongBridge.inAppHandler = { IdentifyCenter.shared.present() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        DromeDiagnostics.log("willTerminate (Mac)")
        DromeDiagnostics.flush()
    }

    /// Music keeps playing with the window closed; the menu bar and the Dock
    /// icon bring it back.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// The Dock icon's menu, as Music's: what's playing, then play / pause
    /// and the track buttons.
    @MainActor
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard let player = AppEnvironment.shared?.session?.player,
              let song = player.current?.song else { return nil }
        let menu = NSMenu()
        let title = NSMenuItem(title: song.title.isEmpty ? "Unknown Title" : song.title,
                               action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        if !song.displayArtist.isEmpty {
            let artist = NSMenuItem(title: song.displayArtist, action: nil, keyEquivalent: "")
            artist.isEnabled = false
            menu.addItem(artist)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: player.isPlaying ? "Pause" : "Play",
                                action: #selector(dockPlayPause), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Next", action: #selector(dockNext), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Previous", action: #selector(dockPrevious), keyEquivalent: ""))
        for item in menu.items where item.action != nil {
            item.target = self
        }
        return menu
    }

    @MainActor @objc private func dockPlayPause() {
        AppEnvironment.shared?.session?.player.playPause()
    }

    @MainActor @objc private func dockNext() {
        AppEnvironment.shared?.session?.player.next()
    }

    @MainActor @objc private func dockPrevious() {
        AppEnvironment.shared?.session?.player.previous()
    }
}

/// The app's fonts (the iPhone lists them under UIAppFonts).
enum BoopFonts {
    private static var registered = false

    static func register() {
        guard !registered else { return }
        registered = true
        let names = ["ArchivoXCondBlack", "ArchivoExpBlack", "ArchivoExpBold", "Comfortaa-Bold"]
        for name in names {
            guard let url = Bundle.main.url(forResource: name, withExtension: "ttf") else { continue }
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }
}
