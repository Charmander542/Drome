import Foundation

/// Shares what this person plays with housemates, when they've opted in.
///
/// A play counts once the song is still current 30s after it started, so
/// skips don't show up as "been playing". Counted plays go into a small
/// outbox (per account) and upload right away; anything that fails to send
/// retries on the next play or when the app becomes active.
@MainActor
final class HousemateSync {
    static let shared = HousemateSync()

    /// Seconds a song has to stay on before it counts.
    static let countsAfter: TimeInterval = 30
    private static let outboxLimit = 50

    private var isFlushing = false

    // MARK: Sharing flag (mirrors the companion; read before every upload)

    func isSharing(_ session: AppSession) -> Bool {
        UserDefaults.standard.bool(forKey: Self.key("sharing", session))
    }

    /// Keep the upload gate in step with the companion (another device may have changed it).
    func setLocalSharing(_ on: Bool, _ session: AppSession) {
        UserDefaults.standard.set(on, forKey: Self.key("sharing", session))
        if !on { saveOutbox([], session) }
    }

    /// Ask the companion; keeps the local flag honest if it changed elsewhere.
    func refreshSettings(_ session: AppSession) async -> HousemateSettings? {
        guard let client = session.wishlist,
              let settings = try? await client.housemateSettings() else { return nil }
        setLocalSharing(settings.sharing, session)
        return settings
    }

    func setSharing(_ on: Bool, _ session: AppSession) async throws -> HousemateSettings {
        guard let client = session.wishlist else { throw DromeWishlistClient.WishlistError.notConfigured }
        let settings = try await client.setHousemateSharing(on)
        setLocalSharing(settings.sharing, session)
        return settings
    }

    // MARK: Plays

    /// Called when a track starts. Counts it after `countsAfter` if it's still on.
    func noteStarted(_ song: Song, session: AppSession) {
        guard !song.isPreview, session.wishlist != nil, isSharing(session) else { return }
        let started = Date()
        Task { [weak session] in
            try? await Task.sleep(for: .seconds(Self.countsAfter))
            guard let session, session.player.current?.song.id == song.id else { return }
            self.enqueue(song, playedAt: started, session: session)
            await self.flush(session)
        }
    }

    private func enqueue(_ song: Song, playedAt: Date, session: AppSession) {
        guard isSharing(session) else { return }
        var shared = song
        // Rating, like and play count are this person's own business.
        shared.userRating = nil
        shared.starred = nil
        shared.playCount = nil
        var outbox = loadOutbox(session)
        outbox.append(SharedPlay(song: shared, playedAt: ISO8601DateFormatter().string(from: playedAt)))
        saveOutbox(Array(outbox.suffix(Self.outboxLimit)), session)
    }

    func flush(_ session: AppSession) async {
        guard !isFlushing, let client = session.wishlist, isSharing(session) else { return }
        let pending = loadOutbox(session)
        guard !pending.isEmpty else { return }
        isFlushing = true
        defer { isFlushing = false }
        do {
            try await client.uploadPlays(pending)
            // Keep anything counted while the upload was in flight.
            let now = loadOutbox(session)
            saveOutbox(Array(now.dropFirst(min(pending.count, now.count))), session)
        } catch {
            // Leave the outbox; next play or app activation retries.
        }
    }

    // MARK: Storage

    private static func key(_ name: String, _ session: AppSession) -> String {
        "drome.housemates.\(name).\(session.account.userKey)"
    }

    private func loadOutbox(_ session: AppSession) -> [SharedPlay] {
        guard let data = UserDefaults.standard.data(forKey: Self.key("outbox", session)) else { return [] }
        return (try? JSONDecoder().decode([SharedPlay].self, from: data)) ?? []
    }

    private func saveOutbox(_ plays: [SharedPlay], _ session: AppSession) {
        let data = try? JSONEncoder().encode(plays)
        UserDefaults.standard.set(data, forKey: Self.key("outbox", session))
    }
}

/// Home's "What Sam's been playing" shelves. Cached so they don't pop in late.
@MainActor
final class HousematesShelf: ObservableObject {
    @Published private(set) var housemates: [Housemate] = []
    /// One daily "You + Sam" mixtape per housemate who's played enough this week.
    @Published private(set) var mixtapes: [Mixtape] = []

    private var loadedFor: String?

    func refresh(_ session: AppSession) async {
        let key = session.account.userKey
        guard let client = session.wishlist else {
            housemates = []
            mixtapes = []
            loadedFor = nil
            return
        }
        if loadedFor != key {
            housemates = Self.cached(key)
            mixtapes = Self.cachedMixtapes(key)
            loadedFor = key
        }
        guard let page = try? await client.housemates() else { return }
        HousemateSync.shared.setLocalSharing(page.sharing, session)
        await HousemateSync.shared.flush(session)
        housemates = page.sharing ? page.housemates.filter { !$0.plays.isEmpty } : []
        mixtapes = page.sharing ? (page.mixtapes ?? []).filter { !$0.songs.isEmpty } : []
        Self.store(housemates, key)
        Self.storeMixtapes(mixtapes, key)
    }

    private static func cacheKey(_ userKey: String) -> String { "drome.housemates.shelf.\(userKey)" }

    private static func cached(_ userKey: String) -> [Housemate] {
        guard let data = UserDefaults.standard.data(forKey: cacheKey(userKey)) else { return [] }
        return (try? JSONDecoder().decode([Housemate].self, from: data)) ?? []
    }

    private static func store(_ value: [Housemate], _ userKey: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: cacheKey(userKey))
    }

    private static func mixtapeKey(_ userKey: String) -> String { "drome.housemates.mixtapes.\(userKey)" }

    private static func cachedMixtapes(_ userKey: String) -> [Mixtape] {
        guard let data = UserDefaults.standard.data(forKey: mixtapeKey(userKey)) else { return [] }
        return (try? JSONDecoder().decode([Mixtape].self, from: data)) ?? []
    }

    private static func storeMixtapes(_ value: [Mixtape], _ userKey: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: mixtapeKey(userKey))
    }
}

extension Mixtape {
    static let cardPrefix = "mfy.mixtape."

    var title: String { "You + \(displayName)" }

    var card: DailyMix {
        let subtitle: String
        switch inCommon {
        case 0: subtitle = "Your plays and \(displayName)'s, mixed"
        case 1: subtitle = "1 song you've both played, and more"
        default: subtitle = "\(inCommon) songs you've both played, and more"
        }
        var covers: [String] = []
        for song in songs {
            if let c = song.coverArt, !covers.contains(c) { covers.append(c) }
            if covers.count == 4 { break }
        }
        return DailyMix(
            id: Self.cardPrefix + username,
            index: 0,
            title: title,
            subtitle: subtitle,
            colors: [],
            coverArtIds: covers,
            songs: songs)
    }

    /// Playlist name for "Save as Playlist" — dated by the tape's day, so each
    /// day's tape is its own playlist and saving twice updates it.
    var playlistName: String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        let date = f.date(from: day) ?? Date()
        return "\(title) · \(date.formatted(.dateTime.month(.abbreviated).day()))"
    }
}
