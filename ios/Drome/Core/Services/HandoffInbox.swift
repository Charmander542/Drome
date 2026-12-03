import Foundation

/// Songs other people on the server sent this user (companion hand-offs).
/// Owned by Home; the inbox page gets it passed in.
@MainActor
final class HandoffInbox: ObservableObject {
    @Published private(set) var items: [Handoff] = []
    @Published private(set) var unseen = 0

    private var loadedFor: String?

    /// Fetch the inbox. Failures keep whatever was showing — the card just
    /// stays as it was until the next Home load.
    func refresh(_ client: DromeWishlistClient?, sessionKey: String) async {
        guard let client else {
            items = []
            unseen = 0
            loadedFor = nil
            return
        }
        if loadedFor != sessionKey {
            items = []
            unseen = 0
        }
        guard let page = try? await client.handoffInbox() else { return }
        items = page.handoffs
        unseen = page.unseen
        loadedFor = sessionKey
    }

    func markAllSeen(_ client: DromeWishlistClient?) async {
        let ids = items.filter { !$0.seen }.map(\.id)
        guard let client, !ids.isEmpty else { return }
        // The card's badge clears now; per-row "new" dots stay for this visit
        // and go on the next refresh.
        unseen = 0
        try? await client.markHandoffsSeen(ids: ids)
    }

    func dismiss(_ handoff: Handoff, client: DromeWishlistClient?) async {
        guard let client else { return }
        let before = items
        items.removeAll { $0.id == handoff.id }
        if !handoff.seen { unseen = max(0, unseen - 1) }
        do {
            try await client.dismissHandoff(id: handoff.id)
        } catch {
            items = before
            unseen = before.filter { !$0.seen }.count
        }
    }

    /// The Made for you card for this inbox, or nil when it's empty.
    var card: DailyMix? {
        guard !items.isEmpty else { return nil }
        var senders: [String] = []
        for h in items where !senders.contains(h.fromName) { senders.append(h.fromName) }
        let subtitle: String
        switch senders.count {
        case 1: subtitle = "From \(senders[0])"
        case 2: subtitle = "From \(senders[0]) and \(senders[1])"
        default: subtitle = "From \(senders[0]) and \(senders.count - 1) others"
        }
        var covers: [String] = []
        for h in items {
            if let c = h.song.coverArt, !covers.contains(c) { covers.append(c) }
            if covers.count == 4 { break }
        }
        return DailyMix(
            id: Self.cardId,
            index: 0,
            title: "Sent to You",
            subtitle: subtitle,
            colors: [],
            coverArtIds: covers,
            songs: items.map(\.song))
    }

    static let cardId = "mfy.handoffs"
}
