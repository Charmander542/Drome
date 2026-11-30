import Intents

/// Lets Siri route generic “Play …” requests to Drome when it is the default
/// music app, or when the user says “in Drome” / taps the CarPlay assistant cell.
final class PlayMediaIntentHandler: NSObject, INPlayMediaIntentHandling {
    func resolveMediaItems(for intent: INPlayMediaIntent,
                           with completion: @escaping ([INPlayMediaMediaItemResolutionResult]) -> Void) {
        Task { @MainActor in
            if AppEnvironment.shared?.session == nil {
                completion([INPlayMediaMediaItemResolutionResult.unsupported(forReason: .loginRequired)])
                return
            }

            // “Play music on Drome” / CarPlay assistant with no spoken query →
            // surprise-and-delight shuffle (WWDC20: >50% of media requests).
            if Self.isGenericPlayRequest(intent) {
                completion([
                    INPlayMediaMediaItemResolutionResult.success(with: DromeSiriPlayback.libraryShuffleItem)
                ])
                return
            }

            if intent.resumePlayback == true {
                completion([
                    INPlayMediaMediaItemResolutionResult.success(with: DromeSiriPlayback.resumeItem)
                ])
                return
            }

            let query = Self.query(from: intent)
            guard !query.isEmpty else {
                completion([INPlayMediaMediaItemResolutionResult.needsValue()])
                return
            }

            let mediaType = intent.mediaSearch?.mediaType
            let items = await DromeSiriPlayback.resolveMediaItems(
                query: query,
                artist: intent.mediaSearch?.artistName,
                album: intent.mediaSearch?.albumName,
                mediaType: mediaType,
                genre: intent.mediaSearch?.genreNames?.first)
            if items.isEmpty {
                completion([INPlayMediaMediaItemResolutionResult.unsupported()])
                return
            }
            // Cap candidates — CarPlay/Siri expect a short disambiguation list.
            completion(items.prefix(5).map { INPlayMediaMediaItemResolutionResult.success(with: $0) })
        }
    }

    func confirm(intent: INPlayMediaIntent,
                 completion: @escaping (INPlayMediaIntentResponse) -> Void) {
        // CarPlay is aggressive about timeouts — confirm immediately so handle can play.
        completion(INPlayMediaIntentResponse(code: .ready, userActivity: nil))
    }

    func handle(intent: INPlayMediaIntent, completion: @escaping (INPlayMediaIntentResponse) -> Void) {
        Task { @MainActor in
            let items = intent.mediaItems ?? []
            let outcome = await DromeSiriPlayback.handle(mediaItems: items)
            let code: INPlayMediaIntentResponseCode
            switch outcome {
            case .played, .wishlisted:
                code = .success
            case .notSignedIn:
                code = .failureRequiringAppLaunch
            default:
                code = .failure
            }
            completion(INPlayMediaIntentResponse(code: code, userActivity: nil))
        }
    }

    /// Empty search, or only a media type like “music” with no name.
    private static func isGenericPlayRequest(_ intent: INPlayMediaIntent) -> Bool {
        if intent.resumePlayback == true { return false }
        guard let search = intent.mediaSearch else { return true }
        let name = (search.mediaName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = (search.artistName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let album = (search.albumName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let genre = search.genreNames?.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !name.isEmpty || !artist.isEmpty || !album.isEmpty || !genre.isEmpty {
            return false
        }
        // mediaType alone (`.music`, `.unknown`, …) still counts as generic.
        return true
    }

    private static func query(from intent: INPlayMediaIntent) -> String {
        // Playlist requests put the playlist title in `mediaName` with type `.playlist`.
        if let name = intent.mediaSearch?.mediaName, !name.isEmpty { return name }
        if let item = intent.mediaItems?.first, let title = item.title, !title.isEmpty { return title }
        if let artist = intent.mediaSearch?.artistName, !artist.isEmpty { return artist }
        if let album = intent.mediaSearch?.albumName, !album.isEmpty { return album }
        if let genre = intent.mediaSearch?.genreNames?.first, !genre.isEmpty { return genre }
        return ""
    }
}
