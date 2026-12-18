import AppKit
import SwiftUI

/// The Mac menu bar: a Playback menu with Music's shortcuts, Settings on ⌘,
/// opening the sidebar's Settings page, and no "New Window" (Boop has one).
struct BoopCommands: Commands {
    @ObservedObject var env: AppEnvironment

    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                NotificationCenter.default.post(name: .boopOpenSettings, object: nil)
            }
            .keyboardShortcut(",", modifiers: .command)
        }
        CommandMenu("Playback") {
            if let session = env.session {
                PlaybackMenuItems(player: session.player)
            } else {
                Button("Play") {}.disabled(true)
            }
        }
    }
}

private struct PlaybackMenuItems: View {
    @ObservedObject var player: PlayerEngine

    var body: some View {
        // Space plays and pauses too (MacSpaceKey), except while typing.
        Button(player.isPlaying ? "Pause" : "Play") { player.playPause() }
            .disabled(player.current == nil)
        Button("Next") { player.next() }
            .keyboardShortcut(.rightArrow, modifiers: .command)
            .disabled(player.current == nil)
        Button("Previous") { player.previous() }
            .keyboardShortcut(.leftArrow, modifiers: .command)
            .disabled(player.current == nil)
        Divider()
        Toggle("Shuffle", isOn: Binding(
            get: { player.shuffleMode != .off },
            set: { player.shuffleMode = $0 ? .smart : .off }))
        Button(repeatTitle) { player.cycleRepeatMode() }
    }

    private var repeatTitle: String {
        switch player.repeatMode {
        case .off: return "Repeat: Off"
        case .all: return "Repeat: All"
        case .one: return "Repeat: One"
        }
    }
}

/// Space plays and pauses, as in Music, unless a text field has the keyboard
/// or a sheet is up.
@MainActor
enum MacSpaceKey {
    private static var monitor: Any?

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
            guard event.charactersIgnoringModifiers == " ", flags.isEmpty else { return event }
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let window = NSApp.keyWindow,
                      window.attachedSheet == nil,
                      !(window.firstResponder is NSText),
                      let player = AppEnvironment.shared?.session?.player,
                      player.current != nil
                else { return false }
                player.playPause()
                return true
            }
            return handled ? nil : event
        }
    }
}
