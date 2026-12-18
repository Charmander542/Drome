import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Find a book (Hardcover / Open Library / Google Books via the companion),
/// pick Audiobook or EPUB, then a release; qBittorrent downloads it and the
/// companion files it into the Audiobooks library. Active downloads show at
/// the top.
struct BookFinderView: View {
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var library: AudiobookLibrary
    @Environment(\.dromeAccent) private var accent
    @AppStorage("books.finder.kind") private var kindRaw = BookKind.audiobook.rawValue

    @State private var query: String
    @State private var results: [BookMeta] = []
    @State private var issues: [BookSearchIssue] = []
    @State private var searching = false
    @State private var searchError: String?
    @State private var lastQuery = ""
    @State private var status: BooksStatus?
    @State private var downloads: [BookDownload] = []

    /// Set when opened for one book (read along's "Find the EPUB"): the
    /// search runs straight away in that format.
    private let initialQuery: String
    private let initialKind: BookKind?
    /// After a download is queued (read along closes Find Books and follows
    /// the download itself).
    private let onQueued: (() -> Void)?

    init(initialQuery: String = "", initialKind: BookKind? = nil, onQueued: (() -> Void)? = nil) {
        self.initialQuery = initialQuery
        self.initialKind = initialKind
        self.onQueued = onQueued
        _query = State(initialValue: initialQuery)
    }

    private var kind: BookKind { BookKind(rawValue: kindRaw) ?? .audiobook }

    var body: some View {
        List {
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

            if let banner = setupBanner {
                Section {
                    Label(banner, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }

            if !downloads.isEmpty {
                Section("Downloads") {
                    ForEach(downloads) { item in
                        BookDownloadRow(item: item, onRetry: { retry(item) })
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    cancel(item)
                                } label: {
                                    Label(item.isActive ? "Cancel" : "Remove", systemImage: "xmark")
                                }
                                .tint(.red)
                            }
                    }
                }
            }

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
                    Text(searchError).font(.footnote).foregroundStyle(.red)
                }
            } else if !results.isEmpty {
                Section {
                    ForEach(results) { book in
                        NavigationLink {
                            BookReleasesView(book: book, kind: kind) {
                                Task { await refreshDownloads() }
                                onQueued?()
                            }
                        } label: {
                            BookMetaRow(book: book, kind: kind)
                        }
                    }
                } header: {
                    Text("Results")
                } footer: {
                    if !issues.isEmpty {
                        Text(issues.map { "\($0.source): \($0.error)" }.joined(separator: "\n"))
                            .font(.caption2)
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
                        Text("Pick a book, then a release. qBittorrent downloads it and Boop files it into your Audiobooks library — EPUBs sit next to the audiobook, like lyrics next to a song.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(DromeTheme.background)
        .navigationTitle("Find Books")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Title, author or ISBN")
        .onSubmit(of: .search) { Task { await search() } }
        .onChange(of: kindRaw) { _, _ in
            if !lastQuery.isEmpty { Task { await search() } }
        }
        .task { await loadStatus() }
        .task { await pollDownloads() }
        .task {
            if let initialKind, kindRaw != initialKind.rawValue { kindRaw = initialKind.rawValue }
            if !initialQuery.isEmpty, lastQuery.isEmpty { await search() }
        }
        .refreshable {
            await loadStatus()
            await refreshDownloads()
        }
    }

    private var setupBanner: String? {
        guard let status else { return nil }
        if !status.enabled {
            return "Book downloads aren't set up on the companion server yet (DROME_BOOKS_DIR)."
        }
        if status.qbittorrent?.ok == false {
            return "qBittorrent: " + (status.qbittorrent?.error ?? "unreachable")
        }
        if !status.hasUsableSource {
            let details = (status.sources ?? []).compactMap(\.detail).joined(separator: "; ")
            return "No release sources ready. Enable search plugins in qBittorrent or add Prowlarr/Jackett/Torznab."
                + (details.isEmpty ? "" : " (\(details))")
        }
        return nil
    }

    // MARK: Actions

    private func search() async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let client = session.wishlist else { return }
        searching = true
        searchError = nil
        defer { searching = false }
        do {
            let response = try await client.searchBooks(query: q, kind: kind)
            results = response.results
            issues = response.issues
            lastQuery = q
        } catch {
            results = []
            searchError = error.localizedDescription
        }
    }

    private func loadStatus() async {
        guard let client = session.wishlist else { return }
        status = try? await client.booksStatus()
    }

    private func refreshDownloads() async {
        guard let client = session.wishlist else { return }
        if let list = try? await client.bookDownloads() {
            let finishedNow = list.contains { item in
                item.status == "done" && downloads.first(where: { $0.id == item.id })?.status != "done"
            }
            downloads = list
            if finishedNow { await library.refresh() }
        }
    }

    /// Poll every 3 s while something is in flight, every 20 s otherwise.
    private func pollDownloads() async {
        while !Task.isCancelled {
            await refreshDownloads()
            let busy = downloads.contains { $0.isActive }
            try? await Task.sleep(nanoseconds: (busy ? 3 : 20) * 1_000_000_000)
        }
    }

    private func cancel(_ item: BookDownload) {
        Task {
            try? await session.wishlist?.cancelBookDownload(id: item.id)
            await refreshDownloads()
        }
    }

    private func retry(_ item: BookDownload) {
        Task {
            _ = try? await session.wishlist?.retryBookDownload(id: item.id)
            await refreshDownloads()
        }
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

private struct BookDownloadRow: View {
    let item: BookDownload
    let onRetry: () -> Void
    @Environment(\.dromeAccent) private var accent

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            BookCover(url: item.book.coverURL)
                .frame(width: 40, height: 60)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: item.kind.symbol)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(item.book.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                if item.status == "downloading" || item.status == "importing" {
                    ProgressView(value: min(1, max(0, item.progress)))
                        .tint(accent)
                }
                Text(item.statusText)
                    .font(.caption)
                    .foregroundStyle(item.status == "failed" ? Color.red : (item.status == "done" ? accent : .secondary))
                    .lineLimit(3)
                if item.status == "failed" {
                    Button("Try Again", action: onRetry)
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderless)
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
