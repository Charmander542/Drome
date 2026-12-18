#if os(macOS)
import SwiftUI

/// The iPhone moves the karaoke stage onto a TV (AirPlay or a cable) and
/// becomes the mic. The Mac is already the big screen, so the stage never
/// leaves the window: the center only remembers the song being sung.
@MainActor
final class KaraokeStageCenter: ObservableObject {
    static let shared = KaraokeStageCenter()

    /// The song being sung, if any.
    @Published var model: KaraokeGameModel?
}

/// Stands where the iPhone asks iOS for the TV.
struct KaraokeStageHost: View {
    @ObservedObject var model: KaraokeGameModel

    var body: some View {
        Color.clear.allowsHitTesting(false)
    }
}
#endif
