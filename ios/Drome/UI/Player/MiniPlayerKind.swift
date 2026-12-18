import Foundation

/// Which bottom mini player owns chrome when both engines have state.
enum MiniPlayerKind: Equatable {
    case none
    case music
    case podcast
    case audiobook
    case radio
    case meditation

    static func resolve(
        hasMusicCurrent: Bool,
        hasPodcastEpisode: Bool,
        hasAudiobook: Bool = false,
        hasRadio: Bool = false,
        hasMeditation: Bool = false
    ) -> MiniPlayerKind {
        // Spoken / live sessions replace music chrome while loaded. Starting
        // any of them unloads the others, so at most one is set at a time.
        if hasMeditation { return .meditation }
        if hasRadio { return .radio }
        if hasAudiobook { return .audiobook }
        if hasPodcastEpisode { return .podcast }
        if hasMusicCurrent { return .music }
        return .none
    }
}
