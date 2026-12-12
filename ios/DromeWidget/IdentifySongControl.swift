import AppIntents
import SwiftUI
import WidgetKit

/// Control Center / Lock Screen / Action button control: opens Drome and
/// starts listening for the song that's playing.
struct IdentifySongControl: ControlWidget {
    static let kind = "drome.identifySong"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: IdentifySongIntent()) {
                Label("Identify Song", systemImage: "waveform.and.magnifyingglass")
            }
        }
        .displayName("Identify Song")
        .description("Find the song that's playing in your library, or add it to your wishlist.")
    }
}
