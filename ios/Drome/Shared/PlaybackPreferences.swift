import Foundation

/// Spotify-style offline download quality. Compressed tiers use Navidrome's
/// `stream` transcode; `original` keeps the library file as-is (often FLAC).
enum DownloadQuality: String, CaseIterable, Identifiable {
    case normal
    case high
    case veryHigh
    case original

    var id: String { rawValue }

    var title: String {
        switch self {
        case .normal: return "Normal"
        case .high: return "High"
        case .veryHigh: return "Very High"
        case .original: return "Original"
        }
    }

    var detail: String {
        switch self {
        case .normal: return "≈96 kbps · smallest"
        case .high: return "≈160 kbps · balanced"
        case .veryHigh: return "≈320 kbps · near-CD"
        case .original: return "Lossless library file"
        }
    }

    /// `nil` means use the Subsonic `download` endpoint (no transcode).
    var maxBitRate: Int? {
        switch self {
        case .normal: return 96
        case .high: return 160
        case .veryHigh: return 320
        case .original: return nil
        }
    }

    var usesTranscode: Bool { maxBitRate != nil }
}

/// User-tunable playback preferences persisted in UserDefaults.
@MainActor
enum PlaybackPreferences {
    private static let skipLowRatedKey = "drome.skipLowRatedEverywhere"
    private static let recencyHoursKey = "drome.autoplayRecencyHours"
    private static let compressCellularKey = "drome.compressOnCellular"
    private static let resilientStreamingKey = "drome.resilientStreaming"
    private static let treatAsRemoteVPNKey = "drome.treatServerAsRemoteVPN"
    private static let downloadQualityKey = "drome.downloadQuality"
    private static let wifiOnlyDownloadsKey = "drome.wifiOnlyDownloads"
    private static let jamStreamQualityKey = "drome.jam.streamQuality"
    /// Posted when stream-format prefs change so the player can rebuild.
    static let streamPreferenceDidChange = Notification.Name("drome.streamPreferenceDidChange")
    /// Posted when offline download quality / Wi‑Fi-only prefs change.
    static let downloadPreferenceDidChange = Notification.Name("drome.downloadPreferenceDidChange")

    static var skipLowRatedEverywhere: Bool {
        get { UserDefaults.standard.bool(forKey: skipLowRatedKey) }
        set { UserDefaults.standard.set(newValue, forKey: skipLowRatedKey) }
    }

    /// Hard exclusion window for Infinite Shuffle (hours). Default 72.
    static var autoplayRecencyHours: Double {
        get {
            let stored = UserDefaults.standard.double(forKey: recencyHoursKey)
            return stored > 0 ? stored : 72
        }
        set { UserDefaults.standard.set(newValue, forKey: recencyHoursKey) }
    }

    /// On cellular, request a server-side MP3 transcode instead of raw FLAC.
    /// Defaults on — saves data; turn off for lossless over LTE.
    static var compressOnCellular: Bool {
        get {
            if UserDefaults.standard.object(forKey: compressCellularKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: compressCellularKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: compressCellularKey)
            NotificationCenter.default.post(name: streamPreferenceDidChange, object: nil)
        }
    }

    /// Prefer compressed + disk-cached streams when the Navidrome host is not on
    /// the local LAN (Tailscale / public URL). Survives Wi‑Fi ↔ LTE handoffs.
    /// Defaults on — turn off only if you want lossless over VPN.
    static var resilientRemoteStreaming: Bool {
        get {
            if UserDefaults.standard.object(forKey: resilientStreamingKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: resilientStreamingKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: resilientStreamingKey)
            NotificationCenter.default.post(name: streamPreferenceDidChange, object: nil)
        }
    }

    /// Force resilient (compressed) streaming even when the configured host
    /// looks like LAN — for Wi‑Fi over VPN to a home Navidrome. Auto-detect
    /// from utun/ipsec path summaries also sets this path at runtime.
    static var treatServerAsRemoteVPN: Bool {
        get { UserDefaults.standard.bool(forKey: treatAsRemoteVPNKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: treatAsRemoteVPNKey)
            NotificationCenter.default.post(name: streamPreferenceDidChange, object: nil)
        }
    }

    /// Cellular stream bitrate (kbps) when on LTE/5G against a LAN Navidrome.
    nonisolated static var cellularMaxBitRate: Int { 256 }

    /// Funnel / Tailscale / public-host stream bitrate (kbps). Lower than cellular
    /// to spare home upload when resilient streaming is on.
    nonisolated static var remoteMaxBitRate: Int { 192 }

    /// Cap getCoverArt `size=` over Funnel/remote. Kept high enough that album /
    /// playlist heroes stay sharp — 200px looked soft on modern phones.
    /// `nonisolated`: pure constant; called from nonisolated `SubsonicClient`.
    nonisolated static var remoteCoverMaxSize: Int { 800 }

    /// Never ask the server for a cover smaller than this. Song rows and
    /// search hits are about 96 pt, which is ~288 px on a 3× phone, so 160
    /// looked soft and made Navidrome resize a size nothing else uses.
    /// 300 is the size grids and Home rails already request.
    nonisolated static var minimumCoverSize: Int { 300 }

    /// Offline download quality. Defaults to High — Spotify-sized storage instead
    /// of shipping full FLAC onto the phone.
    static var downloadQuality: DownloadQuality {
        get {
            let raw = UserDefaults.standard.string(forKey: downloadQualityKey) ?? ""
            return DownloadQuality(rawValue: raw) ?? .high
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: downloadQualityKey)
            NotificationCenter.default.post(name: downloadPreferenceDidChange, object: nil)
        }
    }

    /// When on, background download tasks refuse cellular (Spotify-style).
    /// Defaults on so large offline syncs don't burn LTE.
    static var wifiOnlyDownloads: Bool {
        get {
            if UserDefaults.standard.object(forKey: wifiOnlyDownloadsKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: wifiOnlyDownloadsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: wifiOnlyDownloadsKey)
            NotificationCenter.default.post(name: downloadPreferenceDidChange, object: nil)
        }
    }

    /// Jam-only stream quality for this phone. Other listeners keep their own.
    static var jamStreamQuality: JamStreamQuality {
        get {
            let raw = UserDefaults.standard.string(forKey: jamStreamQualityKey) ?? ""
            return JamStreamQuality(rawValue: raw) ?? .auto
        }
        set {
            guard newValue != jamStreamQuality else { return }
            UserDefaults.standard.set(newValue.rawValue, forKey: jamStreamQualityKey)
            NotificationCenter.default.post(name: streamPreferenceDidChange, object: nil)
        }
    }

    /// Bitrate for compressed streams given the configured Navidrome host.
    nonisolated static func preferredMaxBitRate(serverHost: String?) -> Int {
        if !isLocalNetworkHost(serverHost) { return remoteMaxBitRate }
        return cellularMaxBitRate
    }

    /// The only cover sizes the app asks the server for. Navidrome resizes and
    /// caches each (cover, size) pair separately, so a cover seen at 200, 300
    /// and 500 cost three cold resizes; rounding up to a few shared sizes
    /// turns most of those into server cache hits, and lets ImageLoader scale
    /// a small thumb from a bigger copy it already has. 160 stays in the list
    /// so a leftover request still rounds cleanly; `minimumCoverSize` keeps
    /// new requests at 300 or above.
    nonisolated static let coverSizeBuckets = [160, 300, 400, 600, 800, 1200]

    /// Round a requested cover size up to a shared bucket, enforce a floor so
    /// we never pull muddy thumbs, and cap it when the server host is remote.
    /// `nonisolated`: pure (host + constant); safe off the main actor.
    nonisolated static func clampedCoverSize(_ requested: Int, serverHost: String?) -> Int {
        guard requested > 0 else { return requested }
        let floored = max(requested, minimumCoverSize)
        let bucketed = coverSizeBuckets.first { $0 >= floored } ?? coverSizeBuckets[coverSizeBuckets.count - 1]
        if isLocalNetworkHost(serverHost) { return bucketed }
        return min(bucketed, remoteCoverMaxSize)
    }

    /// True when `host` looks like a LAN address (not Tailscale CGNAT / public).
    /// `nonisolated`: pure string classification; no shared mutable state.
    nonisolated static func isLocalNetworkHost(_ host: String?) -> Bool {
        guard let host, !host.isEmpty else { return false }
        let lower = host.lowercased()
        if lower == "localhost" || lower.hasSuffix(".local") { return true }
        // Tailscale MagicDNS / CGNAT — treat as remote.
        if lower.hasSuffix(".ts.net") || lower.hasSuffix(".tailscale.net") { return false }
        if lower.hasPrefix("100.") { return false } // Tailscale CGNAT 100.64/10 (approx)

        let parts = lower.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        if parts[0] == 127 { return true }
        return false
    }
}

/// Karaoke timing prefs — global route lag plus helpers for lyrics UI.
@MainActor
enum LyricsPreferences {
    private static let routeLagKey = "drome.lyricsRouteLagMs"
    /// Posted when the global lag changes so open lyrics sheets refresh.
    static let routeLagDidChange = Notification.Name("drome.lyricsRouteLagDidChange")

    /// Extra milliseconds added to the karaoke clock for Bluetooth / speakers /
    /// TVs when the heard vocal still lags `AVPlayer.currentTime`. Positive
    /// advances the highlight. AirPods usually want 0 (currentTime already
    /// includes route delay). Clamped 0…500 ms.
    static var routeLagMs: Int {
        get {
            let raw = UserDefaults.standard.integer(forKey: routeLagKey)
            return min(500, max(0, raw))
        }
        set {
            let clamped = min(500, max(0, newValue))
            UserDefaults.standard.set(clamped, forKey: routeLagKey)
            NotificationCenter.default.post(name: routeLagDidChange, object: nil)
        }
    }
}

/// One credited artist under a song — optionally linked to a Navidrome artist id.
struct ArtistCredit: Hashable, Identifiable {
    var id: String { artistId ?? name }
    var name: String
    var artistId: String?
}

/// Formats multi-artist credits for display and navigation.
enum ArtistCredits {
    /// Prefer OpenSubsonic `artists[]` when present; otherwise parse common
    /// separators in the single `artist` string.
    static func display(for song: Song) -> String {
        credits(for: song).map(\.name).joined(separator: ", ")
    }

    static func display(albumArtist: String?, artists: [ArtistRef]?) -> String {
        if let artists, !artists.isEmpty {
            return artists.map(\.name).filter { !$0.isEmpty }.joined(separator: ", ")
        }
        return split(albumArtist ?? "").joined(separator: ", ")
    }

    /// Individual credits for tappable artist names.
    static func credits(for song: Song) -> [ArtistCredit] {
        if let artists = song.artists, !artists.isEmpty {
            let mapped = artists.compactMap { ref -> ArtistCredit? in
                let name = ref.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return nil }
                let id = ref.artistId?.trimmingCharacters(in: .whitespacesAndNewlines)
                return ArtistCredit(name: name, artistId: (id?.isEmpty == false) ? id : nil)
            }
            if !mapped.isEmpty { return mapped }
        }
        let names = split(song.artist ?? "")
        if names.isEmpty { return [] }
        // Single primary artistId only attaches to the first parsed name.
        return names.enumerated().map { index, name in
            ArtistCredit(
                name: name,
                artistId: index == 0 ? song.artistId.flatMap { $0.isEmpty ? nil : $0 } : nil
            )
        }
    }

    static func split(_ raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        // Song rows call this from body and Equatable. Most credits are a
        // single name — don't compile or run the separator regex for those.
        guard needsSplit(trimmed) else { return [trimmed] }
        cacheLock.lock()
        if let cached = splitCache[trimmed] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()
        let parts = splitWithRegex(trimmed)
        cacheLock.lock()
        if splitCache.count > 2048 {
            splitCache.removeAll(keepingCapacity: true)
        }
        splitCache[trimmed] = parts
        cacheLock.unlock()
        return parts
    }

    private static let cacheLock = NSLock()
    private static var splitCache: [String: [String]] = [:]
    private static let separatorRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\s*(?:,|;|/|\s+&(?:amp;)?\s+|\s+feat\.?\s+|\s+ft\.?\s+|\s+with\s+)\s*"#,
        options: .caseInsensitive)

    private static func needsSplit(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        if lower.contains(",") || lower.contains(";") || lower.contains("/") { return true }
        if lower.contains(" & ") || lower.contains("&amp;") { return true }
        if lower.contains(" feat") || lower.contains(" ft.") || lower.contains(" ft ") { return true }
        if lower.contains(" with ") { return true }
        return false
    }

    private static func splitWithRegex(_ trimmed: String) -> [String] {
        guard let regex = separatorRegex else { return [trimmed] }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        let parts = regex.stringByReplacingMatches(in: trimmed, range: range, withTemplate: "\u{1F}")
            .split(separator: "\u{1F}")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? [trimmed] : parts
    }
}
