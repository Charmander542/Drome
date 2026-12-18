#if os(iOS) || os(macOS)
import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

// MARK: - Saved picks

/// Recommendations kept between visits (for a day: Apple's charts move
/// daily) and the ones the listener waved off.
enum ListenRecsStore {
    enum Kind: String {
        case podcasts, books
    }

    struct Saved<Value: Codable>: Codable {
        var savedAt: Date
        var signature: String
        var value: Value
    }

    static let freshFor: TimeInterval = 24 * 60 * 60

    private static var folder: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ListenRecs", isDirectory: true)
    }

    static func load<Value: Codable>(_ kind: Kind, as type: Value.Type) -> Saved<Value>? {
        guard let url = folder?.appendingPathComponent("\(kind.rawValue).json"),
              let data = try? Data(contentsOf: url)
        else { return nil }
        return try? JSONDecoder().decode(Saved<Value>.self, from: data)
    }

    static func save<Value: Codable>(_ kind: Kind, _ saved: Saved<Value>) {
        guard let folder, let data = try? JSONEncoder().encode(saved) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: folder.appendingPathComponent("\(kind.rawValue).json"), options: .atomic)
    }

    private static func dismissedKey(_ kind: Kind) -> String {
        "listen.recs.dismissed.\(kind.rawValue)"
    }

    static func dismissed(_ kind: Kind) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: dismissedKey(kind)) ?? [])
    }

    static func dismiss(_ id: String, kind: Kind) {
        var list = UserDefaults.standard.stringArray(forKey: dismissedKey(kind)) ?? []
        list.removeAll { $0 == id }
        list.append(id)
        UserDefaults.standard.set(Array(list.suffix(400)), forKey: dismissedKey(kind))
    }
}

// MARK: - Podcasts

/// "Shows You Might Like": Apple's charts in the genres of the shows the
/// listener follows, minus those shows. With nothing followed, popular shows.
struct PodcastRecsRail: View {
    @EnvironmentObject private var podcastManager: PodcastManager
    @EnvironmentObject private var podcastPlayer: PodcastPlayer
    @State private var picks: ListenRecs.PodcastPicks?
    @State private var loading = false
    @State private var dismissed = ListenRecsStore.dismissed(.podcasts)

    var body: some View {
        let shows = podcastManager.subscribedShows
        let following = shows.map {
            ListenRecs.FollowedShow(title: $0.title, feedURL: $0.feedURL, category: $0.category)
        }
        let country = ListenRecs.storefront()
        let signature = ListenRecs.podcastSignature(following, country: country)
        // Subscribing from the rail (or anywhere) drops the show at once.
        let feeds = Set(shows.map { ListenRecs.feedKey($0.feedURL) })
        let titles = Set(shows.map { ListenRecs.titleKey($0.title) })
        let visible = (picks?.shows ?? []).filter {
            !dismissed.contains($0.appleID)
                && !feeds.contains(ListenRecs.feedKey($0.feedURL))
                && !titles.contains(ListenRecs.titleKey($0.title))
        }
        VStack(spacing: 0) {
            if !visible.isEmpty || (loading && picks == nil) {
                RecRail(
                    title: (picks?.personal ?? !shows.isEmpty) ? "Shows You Might Like" : "Popular Shows",
                    items: visible
                ) { rec in
                    card(rec)
                }
            }
        }
        .task(id: signature) { await load(signature: signature, country: country) }
    }

    private func card(_ rec: ListenRecs.Podcast) -> some View {
        let show = podcastShow(rec)
        return NavigationLink {
            PodcastShowView(show: show)
                .environmentObject(podcastManager)
                .environmentObject(podcastPlayer)
        } label: {
            RecCard(artworkURL: show.imageURL, title: rec.title, reason: rec.reason, placeholderSymbol: "headphones")
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                Task { await subscribe(show) }
            } label: {
                Label("Subscribe", systemImage: "plus.circle")
            }
            Button(role: .destructive) {
                notInterested(rec)
            } label: {
                Label("Not Interested", systemImage: "hand.thumbsdown")
            }
        }
    }

    private func podcastShow(_ rec: ListenRecs.Podcast) -> PodcastShow {
        PodcastShow(
            id: rec.feedURL, title: rec.title, author: rec.author, description: rec.summary,
            imageURL: rec.artworkURL.flatMap { URL(string: $0) }, category: rec.genre,
            link: rec.link.flatMap { URL(string: $0) }, feedURL: rec.feedURL)
    }

    private func subscribe(_ show: PodcastShow) async {
        let haptics = UINotificationFeedbackGenerator()
        do {
            try await podcastManager.subscribe(to: show.feedURL)
            haptics.notificationOccurred(.success)
        } catch {
            haptics.notificationOccurred(.error)
        }
    }

    private func notInterested(_ rec: ListenRecs.Podcast) {
        withAnimation(.snappy) { _ = dismissed.insert(rec.appleID) }
        ListenRecsStore.dismiss(rec.appleID, kind: .podcasts)
    }

    private func load(signature: String, country: String) async {
        if let saved = ListenRecsStore.load(.podcasts, as: ListenRecs.PodcastPicks.self),
           saved.signature == signature {
            picks = saved.value
            if Date().timeIntervalSince(saved.savedAt) < ListenRecsStore.freshFor { return }
        }
        loading = true
        defer { loading = false }
        // Shows played lately count twice toward their genre.
        let active = Set(podcastManager.inProgressEpisodes().map(\.showFeedURL))
        let following = podcastManager.subscribedShows.map {
            ListenRecs.FollowedShow(
                title: $0.title, feedURL: $0.feedURL, category: $0.category,
                active: active.contains($0.feedURL))
        }
        guard let fresh = await ListenRecs.podcasts(following: following, dismissed: dismissed, country: country),
              !Task.isCancelled
        else { return }
        withAnimation(.easeOut(duration: 0.2)) { picks = fresh }
        ListenRecsStore.save(.podcasts, .init(savedAt: Date(), signature: signature, value: fresh))
    }
}

// MARK: - Books

/// "Books You Might Like": more by the authors the listener plays most, then
/// Apple's charts in their genres, minus what's already on the shelf.
struct BookRecsRail: View {
    @EnvironmentObject private var library: AudiobookLibrary
    @State private var picks: ListenRecs.BookPicks?
    @State private var loading = false
    @State private var dismissed = ListenRecsStore.dismissed(.books)

    var body: some View {
        let owned = ownedBooks
        let country = ListenRecs.storefront()
        let signature = ListenRecs.bookSignature(owned, country: country)
        // A book that lands on the shelf leaves the rail.
        let shelf = ListenRecs.OwnedTitles(owned.map(\.title))
        let visible = (picks?.books ?? []).filter {
            !dismissed.contains($0.appleID) && !shelf.contains($0.title)
        }
        VStack(spacing: 0) {
            if !visible.isEmpty || (loading && picks == nil) {
                RecRail(title: "Books You Might Like", items: visible) { book in
                    NavigationLink {
                        RecommendedBookView(book: book, onNotInterested: { notInterested(book) })
                    } label: {
                        RecCard(
                            artworkURL: book.artworkURL.flatMap { URL(string: $0) },
                            title: ListenRecs.stripBrackets(book.title),
                            reason: book.reason,
                            placeholderSymbol: "book.closed.fill")
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) {
                            notInterested(book)
                        } label: {
                            Label("Not Interested", systemImage: "hand.thumbsdown")
                        }
                    }
                }
            }
        }
        .task(id: signature) { await load(owned: owned, signature: signature, country: country) }
    }

    private var ownedBooks: [ListenRecs.OwnedBook] {
        let finished = library.finishedBooks
        return library.books.map { book in
            let progress = library.progress(for: book)
            return ListenRecs.OwnedBook(
                title: book.title, author: book.author, genre: book.genre,
                listened: progress?.fraction ?? 0,
                finished: finished.contains(book.id) || progress?.finished == true)
        }
    }

    private func notInterested(_ book: ListenRecs.Book) {
        withAnimation(.snappy) { _ = dismissed.insert(book.appleID) }
        ListenRecsStore.dismiss(book.appleID, kind: .books)
    }

    private func load(owned: [ListenRecs.OwnedBook], signature: String, country: String) async {
        guard !owned.isEmpty else { return }
        if let saved = ListenRecsStore.load(.books, as: ListenRecs.BookPicks.self),
           saved.signature == signature {
            picks = saved.value
            if Date().timeIntervalSince(saved.savedAt) < ListenRecsStore.freshFor { return }
        }
        loading = true
        defer { loading = false }
        guard let fresh = await ListenRecs.books(owned: owned, dismissed: dismissed, country: country),
              !Task.isCancelled
        else { return }
        withAnimation(.easeOut(duration: 0.2)) { picks = fresh }
        ListenRecsStore.save(.books, .init(savedAt: Date(), signature: signature, value: fresh))
    }
}

/// A recommended audiobook: its cover over its own colour, why it's here,
/// Apple's blurb, and a button that adds it to the companion's book wishlist.
struct RecommendedBookView: View {
    let book: ListenRecs.Book
    var onNotInterested: () -> Void = {}

    @EnvironmentObject private var session: AppSession
    @Environment(\.dromeAccent) private var accent
    @Environment(\.dismiss) private var dismiss
    @State private var wished = false
    @State private var wishing = false
    @State private var wishError: String?
    @State private var showFullBlurb = false

    private var coverURL: URL? { book.artworkURL.flatMap { URL(string: $0) } }
    private var title: String { ListenRecs.stripBrackets(book.title) }
    private var blurb: String? { ListenText.plainText(book.summary, keepParagraphs: true) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                    .padding(.horizontal, DromeTheme.Space.screen)
                    .padding(.top, DromeTheme.Space.lg)

                actions
                    .padding(.horizontal, DromeTheme.Space.screen)
                    .padding(.top, DromeTheme.Space.xl)

                if let blurb {
                    about(blurb)
                }
            }
            .padding(.bottom, DromeTheme.Space.xxl)
        }
        .background(ArtworkCanvas(coverURL: coverURL, cacheKey: "apple-book-\(book.appleID)"))
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadWished() }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: DromeTheme.Space.lg) {
            RemoteImage(url: coverURL, placeholderSymbol: "book.closed.fill", holdImageWhileLoading: true)
                .aspectRatio(1, contentMode: .fill)
                .frame(width: 140, height: 140)
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
                .shadow(color: .black.opacity(0.4), radius: 14, y: 8)

            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.title3.weight(.bold))
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                Text(book.author)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                let meta = [book.genre, book.year.map(String.init)].compactMap { $0 }.joined(separator: " · ")
                if !meta.isEmpty {
                    Text(meta)
                        .font(.caption)
                        .foregroundStyle(DromeTheme.muted)
                        .padding(.top, 2)
                }
                Text(book.reason)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
                    .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var wantButton: some View {
        Button {
            Task { await want() }
        } label: {
            HStack(spacing: 8) {
                if wishing {
                    ProgressView()
                        .tint(DromeTheme.contrastingInk(on: accent))
                } else {
                    Image(systemName: wished ? "checkmark.circle.fill" : "plus.circle.fill")
                }
                Text(wished ? "On Your Wishlist" : "Want This Book")
            }
            .font(.headline)
            .foregroundStyle(DromeTheme.contrastingInk(on: accent))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(accent, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(wished || wishing)
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 12) {
            if session.wishlist != nil {
                wantButton
                if let wishError {
                    Text(wishError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Add your companion server in Settings ▸ Connections to keep a book wishlist.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                onNotInterested()
                dismiss()
            } label: {
                Label("Not Interested", systemImage: "hand.thumbsdown")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.white.opacity(0.08), in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    private func about(_ text: String) -> some View {
        let long = text.count > 320 || text.contains("\n")
        return VStack(alignment: .leading, spacing: DromeTheme.Space.sm) {
            Text("About")
                .font(DromeTheme.sectionFont)
                .accessibilityAddTraits(.isHeader)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.8))
                .lineLimit(showFullBlurb || !long ? nil : 6)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if long {
                Button(showFullBlurb ? "Less" : "More") {
                    withAnimation(DromeTheme.Motion.expand) { showFullBlurb.toggle() }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(accent)
            }
        }
        .padding(.horizontal, DromeTheme.Space.screen)
        .padding(.top, DromeTheme.Space.xl)
    }

    /// The book as the companion's book wishlist takes it: a title and the authors.
    private var bookMeta: BookMeta {
        let authors = book.author
            .components(separatedBy: " & ")
            .flatMap { $0.components(separatedBy: ", ") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return BookMeta(
            id: "apple:\(book.appleID)", provider: "apple", providerId: book.appleID,
            title: title, authors: authors.isEmpty ? [book.author] : authors, year: book.year,
            coverUrl: book.artworkURL, description: blurb, url: book.link)
    }

    /// Shows "On Your Wishlist" when this audiobook is already wished for.
    private func loadWished() async {
        guard !wished, let client = session.wishlist,
              let wishes = try? await client.bookWishes() else { return }
        let meta = bookMeta
        let lowered = meta.title.lowercased()
        wished = wishes.contains { wish in
            wish.kind == .audiobook
                && (wish.book.id == meta.id || wish.book.title.lowercased() == lowered)
        }
    }

    private func want() async {
        guard let client = session.wishlist, !wishing, !wished else { return }
        wishing = true
        wishError = nil
        defer { wishing = false }
        do {
            _ = try await client.wantBook(bookMeta, kind: .audiobook)
            wished = true
        } catch {
            wishError = CompanionNetworkError.shortReason(for: error)
        }
    }
}

// MARK: - Rail pieces

/// A headed horizontal rail of recommendation cards, or their outlines while
/// the first answer is on its way.
private struct RecRail<Item: Identifiable, Card: View>: View {
    let title: String
    let items: [Item]
    @ViewBuilder let card: (Item) -> Card

    var body: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            Text(title)
                .font(DromeTheme.headlineFont)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.top, DromeTheme.Space.lg)

            if items.isEmpty {
                RecRailPlaceholder()
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: DromeTheme.Space.rail) {
                        ForEach(items) { item in
                            card(item)
                        }
                    }
                    .padding(.horizontal, DromeTheme.Space.screen)
                }
                .dromeIgnoreMiniPlayerScrollMargin()
            }
        }
    }
}

/// A cover, a title and why it's here.
private struct RecCard: View {
    let artworkURL: URL?
    let title: String
    let reason: String
    let placeholderSymbol: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            RemoteImage(url: artworkURL, placeholderSymbol: placeholderSymbol, holdImageWhileLoading: true)
                .aspectRatio(1, contentMode: .fill)
                .frame(width: 140, height: 140)
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous)
                        .stroke(Color.white.opacity(0.08), lineWidth: 1)
                }
            Text(title)
                .font(.caption.weight(.semibold))
                .lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.leading)
                .frame(width: 140, alignment: .topLeading)
            Text(reason)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(DromeTheme.muted)
                .lineLimit(1)
                .frame(width: 140, alignment: .leading)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct RecRailPlaceholder: View {
    var body: some View {
        HStack(alignment: .top, spacing: DromeTheme.Space.rail) {
            ForEach(0..<3, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 8) {
                    RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous)
                        .fill(DromeTheme.elevated2)
                        .frame(width: 140, height: 140)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(DromeTheme.elevated2)
                        .frame(width: 100, height: 11)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(DromeTheme.elevated2)
                        .frame(width: 64, height: 9)
                }
            }
        }
        .padding(.horizontal, DromeTheme.Space.screen)
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .accessibilityHidden(true)
    }
}
#endif
