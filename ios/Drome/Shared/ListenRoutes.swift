#if os(iOS) || os(macOS)
import Foundation

/// Opens a podcast show, a book or the radio from outside the Listen tab
/// (a shared link). The Listen tab switches to the right section, and the
/// section picks up what's waiting when it appears or hears the notice.
@MainActor
enum ListenRoutes {
    enum Destination {
        case podcast(PodcastShow)
        case book(Audiobook)
        case radio
    }

    private(set) static var pending: Destination?

    static func open(_ destination: Destination) {
        pending = destination
        let section: ListenView.Section
        switch destination {
        case .podcast: section = .podcasts
        case .book: section = .books
        case .radio: section = .radio
        }
        UserDefaults.standard.set(section.rawValue, forKey: "listen.section")
        NotificationCenter.default.post(name: .dromeOpenListenSection, object: section.rawValue)
        NotificationCenter.default.post(name: .dromeOpenListenItem, object: nil)
    }

    static func takePodcast() -> PodcastShow? {
        guard case .podcast(let show) = pending else { return nil }
        pending = nil
        return show
    }

    static func takeBook() -> Audiobook? {
        guard case .book(let book) = pending else { return nil }
        pending = nil
        return book
    }
}

extension Notification.Name {
    /// Something in Listen was opened from a link: show the Listen tab.
    static let dromeOpenListenItem = Notification.Name("drome.openListenItem")
}
#endif
