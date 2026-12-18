import Foundation

// The pure half of CloudSync: what syncs, and how two devices' copies merge.
// No app dependencies, so ios/scripts/run-cloud-sync-tests.sh compiles it alone.

/// Which UserDefaults keys follow the listener to their other devices.
/// An allowlist: anything not named here (account list, caches, served-mix
/// history, this device's Bluetooth lyric lag, layout state) stays local.
enum CloudSettingsPolicy {
    static let keys: Set<String> = [
        "drome.accent.customRGB", "drome.accent.preset",
        "drome.autoDownloadStarred", "drome.autoplay", "drome.autoplayRecencyHours",
        "drome.cleanMode", "drome.compressOnCellular", "drome.crossfadeSeconds",
        "drome.downloadQuality", "drome.wifiOnlyDownloads",
        "drome.eqBands", "drome.eqEnabled", "drome.eqPreset", "drome.eqSavedSlots",
        "drome.eqHeadphoneAutoApply", "drome.eqHeadphoneProfiles",
        "drome.genreAliases", "drome.hideCreditOnlyArtists",
        "drome.jam.streamQuality", "drome.karaoke.vocalLevel", "drome.mixTransitionMode",
        "drome.recentSearches", "drome.recentSearchItems",
        "drome.replayGainEnabled", "drome.replayGainFallback", "drome.resilientStreaming",
        "drome.skipLowRatedEverywhere", "drome.stationSteering", "drome.taste.learnsFromSkips",
        "drome.sleep.bedtime.enabled", "drome.sleep.bedtime.endHour",
        "drome.sleep.bedtime.minutes", "drome.sleep.bedtime.startHour",
        "drome.sleep.fadeOut", "drome.sleep.shakeToExtend",
        "audiobook.skipBack", "audiobook.skipForward", "audiobook.wholeBookScrubber",
        "audiobooks.sort", "audiobooks.hideFinished", "podcast.playbackSpeed",
        "readAlong.textSize", "karaoke.guide", "karaoke.difficulty",
        "arcade.useChoices", "arcade.partyNames",
        "concerts.ticketmaster.apiKey", "concerts.setupCardHidden",
    ]

    /// Per-account library choices, keyed by account (and playlist / vibe / song).
    static let prefixes: [String] = [
        "drome.playlistOrder.", "drome.playlistHidden.", "drome.playlistHiddenNames.",
        "drome.playlistBulkOOR.", "drome.playlistBulkOORSongs.", "drome.playlistCustomCover.",
        "drome.taste.tunePromptDismissed.", "drome.vibeFeedback.", "drome.lyricsSyncOffset.",
    ]

    static func syncs(_ key: String) -> Bool {
        keys.contains(key) || prefixes.contains { key.hasPrefix($0) }
    }
}

/// Tune Your Taste picks (whole set, newest save wins) and recent early
/// skips (merged; a clear on any device wipes the skips before it).
struct CloudTaste: Codable, Equatable, Sendable {
    struct Pick: Codable, Equatable, Sendable {
        var kind: String
        var key: String
        var name: String?
        var value: Int
        var at: Double
    }

    struct Skip: Codable, Equatable, Hashable, Sendable {
        var songId: String
        var artistId: String?
        var artistName: String?
        var genre: String?
        var at: Double
    }

    var picksSavedAt: Double = 0
    var picks: [Pick] = []
    var skipsClearedAt: Double = 0
    var skips: [Skip] = []

    static let maxSkips = 300

    /// Merges two sides. Pure, so both devices reach the same answer.
    static func merge(_ a: CloudTaste, _ b: CloudTaste) -> CloudTaste {
        var out = CloudTaste()
        let newer = a.picksSavedAt >= b.picksSavedAt ? a : b
        out.picksSavedAt = newer.picksSavedAt
        out.picks = newer.picks
        out.skipsClearedAt = max(a.skipsClearedAt, b.skipsClearedAt)
        var seen = Set<String>()
        var skips: [Skip] = []
        for skip in (a.skips + b.skips).sorted(by: { $0.at > $1.at })
        where skip.at > out.skipsClearedAt {
            let id = skip.songId + "|" + String(Int(skip.at))
            if seen.insert(id).inserted { skips.append(skip) }
            if skips.count == maxSkips { break }
        }
        out.skips = skips.reversed()
        return out
    }
}

/// Podcast subscriptions (with unsubscribe tombstones) and episode positions.
struct CloudPodcasts: Codable, Equatable, Sendable {
    struct Show: Codable, Equatable, Sendable {
        var title: String
        var at: Double
    }

    struct Position: Codable, Equatable, Sendable {
        var episodeID: String
        var feedURL: String
        var position: Double
        var completed: Bool
        var at: Double
    }

    var shows: [String: Show] = [:]
    var removed: [String: Double] = [:]
    var positions: [String: Position] = [:]

    static let maxPositions = 200

    static func positionKey(feedURL: String, episodeID: String) -> String {
        feedURL + "|" + episodeID
    }
}
