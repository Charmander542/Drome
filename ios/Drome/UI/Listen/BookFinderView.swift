import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Want a book: search the companion's book catalogues, pick Audiobook or
/// EPUB, and add it to your book wishlist. A wish shows "In your library" once
/// a matching book is in the audiobook folder.
struct BookFinderView: View {
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var library: AudiobookLibrary
    @Environment(\.dromeAccent) private var accent
    @AppStorage("books.finder.kind") private var kindRaw = BookKind.audiobook.rawValue

    @State private var query: String
    @State private var results: [BookMeta] = []
    @State private var searching = false
    @State private var searchError: String?
    @State private var lastQuery = ""
    @State private var wishes: [BookWish] = []
    @State private var adding: Set<String> = []
    @State private var actionError: String?

    /// `initialQuery` runs a search as soon as the page opens.
    init(initialQuery: String = "") {
        _query = State(initialValue: initialQuery)
    }

    private var kind: BookKind { BookKind(rawValue: kindRaw) ?? .audiobook }

    var body: some View {
        List {
            formatSection
            if let actionError {
                Section {
                    Text(actionError).font(.footnote).foregroundStyle(.red)
                }
            }
            searchSection
            wishlistSection
        }
        .scrollContentBackground(.hidden)
        .background(DromeTheme.background)
        .navigationTitle("Want a Book")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Title, author or ISBN")
        .onSubmit(of: .search) { Task { await search() } }
        .onChange(of: kindRaw) { _, _ in
            if !lastQuery.isEmpty { Task { await search() } }
        }
        .task { await start() }
        .refreshable { await loadWishes() }
    }

    private var formatSection: some View {
        Section {
            Picker("Format", selection: $kindRaw) {
                ForEach(BookKind.allCases) { k in
                    Label(k.label, systemImage: k.symbol).tag(k.rawValue)
                }
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
        }
    }

    @ViewBuilder
    private var searchSection: some View {
        if searching {
            Section {
                HStack {
                    Spacer()
                    ProgressView("Searching…")
                    Spacer()
                }
                .listRowBackground(Color.clear)
            }
        } else if let searchError {
            Section {
                Text(searchError).font(.footnote).foregroundStyle(.secondary)
            }
        } else if !results.isEmpty {
            Section("Results") {
                ForEach(results) { book in
                    HStack(alignment: .center, spacing: 8) {
                        BookMetaRow(book: book, kind: kind)
                        Spacer(minLength: 4)
                        wantControl(book)
                    }
                }
            }
        } else if !lastQuery.isEmpty {
            Section {
                Text("No books found for “\(lastQuery)”.")
                    .foregroundStyle(.secondary)
            }
        } else {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Search by title, author or ISBN.")
                        .font(.subheadline.weight(.semibold))
                    Text("Pick Audiobook or EPUB and tap Want to add a book to your wishlist. Once it's in your library it shows up in Audiobooks.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
        }
    }

    @ViewBuilder
    private var wishlistSection: some View {
        if !wishes.isEmpty {
            Section {
                ForEach(wishes) { wish in
                    BookWishRow(wish: wish)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                remove(wish)
                            } label: {
                                Label("Remove", systemImage: "trash")
                            }
                            .tint(.red)
                        }
                }
            } header: {
                Text("Your book wishlist")
            } footer: {
                Text("Books you want but don't have yet. A book shows In your library once it's in your audiobook folder.")
            }
        }
    }

    @ViewBuilder
    private func wantControl(_ book: BookMeta) -> some View {
        if book.owns(kind) {
            Text("In your library")
                .font(.caption.weight(.semibold))
                .foregroundStyle(accent)
        } else if isWanted(book) {
            Label("Wanted", systemImage: "checkmark")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
        } else if adding.contains(book.id) {
            ProgressView()
        } else {
            Button("Want") { want(book) }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderedProminent)
                .tint(accent)
                .controlSize(.small)
                .accessibilityLabel("Want \(book.title)")
        }
    }

    /// Already on the book wishlist in the chosen format.
    private func isWanted(_ book: BookMeta) -> Bool {
        let title = book.title.lowercased()
        return wishes.contains { wish in
            wish.kind == kind
                && (wish.book.id == book.id
                    || (wish.book.title.lowercased() == title && wish.book.displayAuthor == book.displayAuthor))
        }
    }

    // MARK: Actions

    private func start() async {
        await loadWishes()
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty, lastQuery.isEmpty { await search() }
    }

    private func search() async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let client = session.wishlist else { return }
        searching = true
        searchError = nil
        defer { searching = false }
        do {
            results = try await client.searchBooks(query: q, kind: kind).results
            lastQuery = q
        } catch DromeWishlistClient.WishlistError.server(_) {
            results = []
            searchError = "Book search isn't available on this companion server."
        } catch {
            results = []
            searchError = CompanionNetworkError.shortReason(for: error)
        }
    }

    private func loadWishes() async {
        guard let client = session.wishlist, let list = try? await client.bookWishes() else { return }
        let newlyInLibrary = list.contains { wish in
            wish.inLibrary && wishes.first(where: { $0.id == wish.id })?.inLibrary == false
        }
        wishes = list
        if newlyInLibrary { await library.refresh() }
    }

    private func want(_ book: BookMeta) {
        guard let client = session.wishlist, !adding.contains(book.id) else { return }
        let format = kind
        adding.insert(book.id)
        actionError = nil
        Task {
            defer { adding.remove(book.id) }
            do {
                let wish = try await client.wantBook(book, kind: format)
                wishes.removeAll { $0.id == wish.id }
                wishes.insert(wish, at: 0)
            } catch {
                actionError = CompanionNetworkError.shortReason(for: error)
            }
        }
    }

    private func remove(_ wish: BookWish) {
        wishes.removeAll { $0.id == wish.id }
        Task { try? await session.wishlist?.deleteBookWish(id: wish.id) }
    }
}

// MARK: - Rows

private struct BookMetaRow: View {
    let book: BookMeta
    let kind: BookKind
    @Environment(\.dromeAccent) private var accent

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            BookCover(url: book.coverURL)
                .frame(width: 52, height: 78)
            VStack(alignment: .leading, spacing: 3) {
                Text(book.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                Text(book.displayAuthor)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if let year = book.year, year > 0 {
                        Text(String(year))
                    }
                    if let series = book.seriesLine {
                        Text(series).lineLimit(1)
                    }
                }
                .font(.caption2)
                .foregroundStyle(DromeTheme.muted)
                if book.owns(.audiobook) || book.owns(.ebook) {
                    HStack(spacing: 6) {
                        if book.owns(.audiobook) { OwnedBadge(text: "Audiobook in library", tint: accent) }
                        if book.owns(.ebook) { OwnedBadge(text: "EPUB in library", tint: accent) }
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

private struct OwnedBadge: View {
    let text: String
    let tint: Color

    var body: some View {
        Label(text, systemImage: "checkmark.circle.fill")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .labelStyle(.titleAndIcon)
    }
}

struct BookCover: View {
    let url: URL?

    var body: some View {
        RemoteImage(url: url, placeholderSymbol: "book.closed.fill", holdImageWhileLoading: true)
            .aspectRatio(contentMode: .fill)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .stroke(Color.white.opacity(0.08), lineWidth: 1)
            }
    }
}

private struct BookWishRow: View {
    let wish: BookWish
    @Environment(\.dromeAccent) private var accent

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            BookCover(url: wish.book.coverURL)
                .frame(width: 40, height: 60)
            VStack(alignment: .leading, spacing: 4) {
                Text(wish.book.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                Text(wish.book.displayAuthor)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Label(wish.kind.label, systemImage: wish.kind.symbol)
                        .font(.caption2)
                        .foregroundStyle(DromeTheme.muted)
                    if wish.inLibrary {
                        OwnedBadge(text: "In your library", tint: accent)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - EPUB opening

/// Downloads a shelf ebook and offers it to Apple Books / Files.
@MainActor
enum EbookOpener {
    static func open(_ book: ShelfBook, client: DromeWishlistClient) async throws {
        let file = try await client.downloadShelfFile(book)
        #if os(macOS)
        // Books opens EPUBs straight from the downloaded file.
        NSWorkspace.shared.open(file)
        #else
        guard let presenter = SongShare.topViewController() else { return }
        let activity = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        if let popover = activity.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        presenter.present(activity, animated: true)
        #endif
    }
}

// MARK: - EPUB shelf rail (Books tab)

/// EPUBs in the Audiobooks library that have no audiobook beside them.
/// Tapping one downloads it and offers it to Apple Books / Files.
struct EbookShelfRail: View {
    @EnvironmentObject private var session: AppSession
    @State private var books: [ShelfBook] = []
    @State private var opening: String?
    @State private var errorText: String?

    var body: some View {
        Group {
            if !books.isEmpty {
                VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("EPUBs")
                            .font(DromeTheme.headlineFont)
                        Spacer()
                        Text("\(books.count)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(DromeTheme.muted)
                    }
                    .padding(.horizontal, DromeTheme.Space.screen)
                    .padding(.top, DromeTheme.Space.lg)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: DromeTheme.Space.rail) {
                            ForEach(books) { book in
                                Button {
                                    open(book)
                                } label: {
                                    card(book)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Open \(book.title) in Books")
                            }
                        }
                        .padding(.horizontal, DromeTheme.Space.screen)
                    }
                    .dromeIgnoreMiniPlayerScrollMargin()

                    if let errorText {
                        Text(errorText)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .padding(.horizontal, DromeTheme.Space.screen)
                    }
                }
            }
        }
        .task { await load() }
    }

    private func card(_ book: ShelfBook) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                BookCover(url: book.hasCover ? session.wishlist?.shelfCoverURL(id: book.id) : nil)
                    .frame(width: 104, height: 156)
                if opening == book.id {
                    ProgressView()
                        .padding(10)
                        .background(.ultraThinMaterial, in: Circle())
                }
            }
            Text(book.title)
                .font(.caption.weight(.semibold))
                .lineLimit(2)
                .frame(width: 104, alignment: .leading)
            Text(book.displayAuthor)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 104, alignment: .leading)
        }
    }

    private func load() async {
        guard let client = session.wishlist else { return }
        if let all = try? await client.bookShelf() {
            books = all.filter { !$0.hasAudio }
        }
    }

    private func open(_ book: ShelfBook) {
        guard opening == nil, let client = session.wishlist else { return }
        opening = book.id
        errorText = nil
        Task {
            do {
                try await EbookOpener.open(book, client: client)
            } catch {
                errorText = error.localizedDescription
            }
            opening = nil
        }
    }
}
