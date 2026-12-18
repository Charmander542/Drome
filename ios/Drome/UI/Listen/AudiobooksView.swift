import SwiftUI

/// Books shelf: "Continue Listening", cover-coloured "Audiobooks for You"
/// cards, a "Quick Listens" rail of short books, books to try, then the
/// whole library.
struct AudiobooksView: View {
    enum Sort: String, CaseIterable, Identifiable {
        case title, author, recent

        var id: String { rawValue }
        var label: String {
            switch self {
            case .title: return "Title"
            case .author: return "Author"
            case .recent: return "Recently added"
            }
        }
    }

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var library: AudiobookLibrary
    @EnvironmentObject private var player: AudiobookPlayer
    @Environment(\.dromeAccent) private var accent
    @AppStorage("audiobooks.sort") private var sortRaw = Sort.title.rawValue
    @AppStorage("audiobooks.hideFinished") private var hideFinished = false
    @State private var query = ""
    /// Opened from a card (its body or its "…" menu).
    @State private var openedBook: Audiobook?
    /// The card whose Play was tapped, so only that pill spins while the book loads.
    @State private var startingBook: String?

    private var sort: Sort { Sort(rawValue: sortRaw) ?? .title }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let message = player.errorMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.horizontal, DromeTheme.Space.screen)
                        .padding(.top, 8)
                }

                if library.books.isEmpty {
                    EbookShelfRail()
                    if library.isRefreshing || library.source == .unknown {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 80)
                    } else {
                        setupState
                    }
                } else {
                    if query.isEmpty {
                        let resume = library.continueListening
                        if !resume.isEmpty {
                            continueSection(resume)
                        }
                        let picks = shelfPicks
                        if !picks.forYou.isEmpty {
                            forYouSection(picks.forYou)
                        }
                        if !picks.quick.isEmpty {
                            quickListensSection(picks.quick)
                        }
                        BookRecsRail()
                        EbookShelfRail()
                    }
                    allBooksSection
                }
            }
            .padding(.bottom, DromeTheme.Space.xl)
        }
        .navigationDestination(item: $openedBook) { book in
            AudiobookDetailView(book: book)
        }
        // A shared book opened from a link.
        .onAppear {
            if let book = ListenRoutes.takeBook() { openedBook = book }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dromeOpenListenItem)) { _ in
            if let book = ListenRoutes.takeBook() { openedBook = book }
        }
        .onChange(of: player.isLoading) { _, loading in
            if !loading { startingBook = nil }
        }
        .refreshable { await library.refresh() }
        .modifier(BookSearch(enabled: library.books.count > 6, query: $query))
        .navigationTitle("Audiobooks")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    BookFinderView()
                } label: {
                    Image(systemName: "text.badge.plus")
                }
                .accessibilityLabel("Want a book")
                .accessibilityIdentifier("drome.books.find")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Sort", selection: $sortRaw) {
                        ForEach(Sort.allCases) { option in
                            Text(option.label).tag(option.rawValue)
                        }
                    }
                    Toggle("Hide finished", isOn: $hideFinished)
                } label: {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                }
                .accessibilityLabel("Sort and filter")
            }
        }
        .onAppear { library.refreshIfNeeded() }
    }

    // MARK: Continue listening

    private func continueSection(_ books: [Audiobook]) -> some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            Text("Continue Listening")
                .font(DromeTheme.headlineFont)
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.top, DromeTheme.Space.lg)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DromeTheme.Space.rail) {
                    ForEach(books.prefix(12)) { book in
                        continueCard(book)
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
            }
            .dromeIgnoreMiniPlayerScrollMargin()
        }
    }

    private func continueCard(_ book: Audiobook) -> some View {
        let progress = library.progress(for: book)
        let isCurrent = player.loaded?.book.id == book.id
        return VStack(alignment: .leading, spacing: 10) {
            ZStack {
                NavigationLink {
                    AudiobookDetailView(book: book)
                } label: {
                    cover(book, side: 156)
                }
                .buttonStyle(.plain)

                Button {
                    if isCurrent { player.playPause() } else { player.play(book) }
                } label: {
                    Circle()
                        .fill(.ultraThinMaterial)
                        .frame(width: 46, height: 46)
                        .overlay {
                            Image(systemName: isCurrent && player.isPlaying ? "pause.fill" : "play.fill")
                                .font(.body.weight(.bold))
                                .foregroundStyle(.white)
                                .offset(x: isCurrent && player.isPlaying ? 0 : 1)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isCurrent && player.isPlaying ? "Pause \(book.title)" : "Resume \(book.title)")
            }
            .frame(width: 156, height: 156)

            ProgressCapsule(fraction: progress?.fraction ?? 0, tint: accent)
                .frame(width: 156, height: 4)

            Text(book.title)
                .font(.caption.weight(.semibold))
                .lineLimit(2)
                .frame(width: 156, height: 32, alignment: .topLeading)

            Text(progress.map { AudiobookFormat.remaining($0.remaining) } ?? book.displayAuthor)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(accent)
                .lineLimit(1)
                .frame(width: 156, alignment: .leading)
        }
    }

    // MARK: For you / Quick listens

    /// Worked out together so a book is on one card or the rail, not both.
    /// Started books are left to Continue Listening; finished ones are done.
    private var shelfPicks: (forYou: [Audiobook], quick: [Audiobook]) {
        let finished = library.finishedBooks
        let facts = library.books.map { book -> ListenPicks.Book in
            let progress = library.progress(for: book)
            return ListenPicks.Book(
                id: book.id,
                created: book.created,
                duration: TimeInterval(book.duration ?? 0),
                position: progress?.position ?? 0,
                finished: finished.contains(book.id) || progress?.finished == true)
        }
        let byID = Dictionary(library.books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let forYou = ListenPicks.booksForYou(facts, now: Date(), limit: 4)
        let quick = ListenPicks.quickListens(facts, excluding: Set(forYou))
        return (forYou.compactMap { byID[$0] }, quick.compactMap { byID[$0] })
    }

    private func forYouSection(_ books: [Audiobook]) -> some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            Text("Audiobooks for You")
                .font(DromeTheme.headlineFont)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.top, DromeTheme.Space.lg)

            VStack(spacing: DromeTheme.Space.lg) {
                ForEach(books) { book in
                    ForYouBookCard(
                        book: book,
                        isStarting: player.isLoading && startingBook == book.id,
                        onPlay: {
                            startingBook = book.id
                            player.play(book)
                        },
                        onOpen: { openedBook = book })
                }
            }
            .padding(.horizontal, DromeTheme.Space.screen)
        }
    }

    private func quickListensSection(_ books: [Audiobook]) -> some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            Text("Quick Listens")
                .font(DromeTheme.headlineFont)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, DromeTheme.Space.screen)
                .padding(.top, DromeTheme.Space.lg)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: DromeTheme.Space.rail) {
                    ForEach(books) { book in
                        quickCard(book)
                    }
                }
                .padding(.horizontal, DromeTheme.Space.screen)
            }
            .dromeIgnoreMiniPlayerScrollMargin()
        }
    }

    private func quickCard(_ book: Audiobook) -> some View {
        NavigationLink {
            AudiobookDetailView(book: book)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                cover(book, side: 140)
                Text(book.title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
                    .frame(width: 140, alignment: .topLeading)
                Text(ListenText.length(TimeInterval(book.duration ?? 0)) ?? book.displayAuthor)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(1)
                    .frame(width: 140, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .contextMenu { contextMenu(for: book, finished: false) }
    }

    // MARK: All books

    private var visibleBooks: [Audiobook] {
        let finished = library.finishedBooks
        var list = library.books
        if hideFinished { list = list.filter { !finished.contains($0.id) } }
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty {
            list = list.filter {
                $0.title.localizedCaseInsensitiveContains(trimmed)
                    || ($0.author ?? "").localizedCaseInsensitiveContains(trimmed)
            }
        }
        switch sort {
        case .title:
            return list
        case .author:
            return list.sorted {
                let a = $0.author ?? "", b = $1.author ?? ""
                if a != b { return a.localizedStandardCompare(b) == .orderedAscending }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        case .recent:
            return list.sorted { ($0.created ?? "") > ($1.created ?? "") }
        }
    }

    private var allBooksSection: some View {
        let books = visibleBooks
        let finished = library.finishedBooks
        return VStack(alignment: .leading, spacing: DromeTheme.Space.md) {
            HStack(alignment: .firstTextBaseline) {
                Text(query.isEmpty ? "Library" : "Results")
                    .font(DromeTheme.headlineFont)
                Spacer()
                Text("\(books.count) \(books.count == 1 ? "book" : "books")")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(DromeTheme.muted)
            }
            .padding(.horizontal, DromeTheme.Space.screen)
            .padding(.top, DromeTheme.Space.lg)

            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: DromeTheme.Space.lg),
                    GridItem(.flexible(), spacing: DromeTheme.Space.lg),
                ],
                spacing: DromeTheme.Space.lg
            ) {
                ForEach(books) { book in
                    NavigationLink {
                        AudiobookDetailView(book: book)
                    } label: {
                        gridCard(book, finished: finished.contains(book.id))
                    }
                    .buttonStyle(.plain)
                    .contextMenu { contextMenu(for: book, finished: finished.contains(book.id)) }
                }
            }
            .padding(.horizontal, DromeTheme.Space.screen)
        }
    }

    private func gridCard(_ book: Audiobook, finished: Bool) -> some View {
        let progress = library.progress(for: book)
        return VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topTrailing) {
                cover(book, side: nil)
                if finished {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.heavy))
                        .foregroundStyle(DromeTheme.contrastingInk(on: accent))
                        .padding(6)
                        .background(accent, in: Circle())
                        .padding(8)
                        .accessibilityLabel("Finished")
                }
            }
            if let progress, !finished, progress.position > 30 {
                ProgressCapsule(fraction: progress.fraction, tint: accent)
                    .frame(height: 3)
            }
            Text(book.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Text(book.displayAuthor)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func contextMenu(for book: Audiobook, finished: Bool) -> some View {
        Button {
            player.play(book)
        } label: {
            Label(library.progress(for: book).map { $0.position > 30 && !$0.finished } == true
                  ? "Resume" : "Play", systemImage: "play.fill")
        }
        Button {
            library.markFinished(book, finished: !finished)
        } label: {
            Label(finished ? "Mark as Unfinished" : "Mark as Finished",
                  systemImage: finished ? "arrow.uturn.backward" : "checkmark.circle")
        }
        Button {
            BoopShare.present(.book(book))
        } label: {
            Label("Share Book", systemImage: "square.and.arrow.up")
        }
    }

    private func cover(_ book: Audiobook, side: CGFloat?) -> some View {
        RemoteImage(
            url: session.client.coverArtURL(id: book.coverArt, size: 600),
            placeholderSymbol: "book.closed.fill",
            holdImageWhileLoading: true)
            .aspectRatio(1, contentMode: .fit)
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous)
                    .stroke(Color.white.opacity(0.06), lineWidth: 1)
            }
    }

    // MARK: Setup

    private var setupState: some View {
        VStack(spacing: 16) {
            Image(systemName: "books.vertical.fill")
                .font(.system(size: 56))
                .foregroundStyle(.secondary)
            Text("No Audiobooks Yet")
                .font(.title2.weight(.bold))
            VStack(alignment: .leading, spacing: 10) {
                setupStep(1, "Put each book in its own folder (one .m4b, or one file per chapter).")
                setupStep(2, "In Navidrome → Settings → Libraries, add that folder as a library named “Audiobooks”.")
                setupStep(3, "Pull down here to refresh. Boop keeps books out of your music automatically.")
            }
            .padding(.horizontal, 28)
            Text("Or tag books with the genre “Audiobook” in your music library.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            if let error = library.lastError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red.opacity(0.85))
                    .padding(.horizontal, 32)
            }
            NavigationLink {
                BookFinderView()
            } label: {
                Label("Add Books to Your Wishlist", systemImage: "text.badge.plus")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DromeTheme.contrastingInk(on: accent))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(accent))
            }
            .buttonStyle(.plain)
            Button {
                Task { await library.refresh() }
            } label: {
                Text("Check Again")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Color.white.opacity(0.12)))
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    private func setupStep(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)")
                .font(.caption.weight(.heavy))
                .foregroundStyle(DromeTheme.contrastingInk(on: accent))
                .frame(width: 20, height: 20)
                .background(accent, in: Circle())
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// One "Audiobooks for You" card. A view of its own so each card fetches its
/// own blurb (cached on disk after the first time).
private struct ForYouBookCard: View {
    let book: Audiobook
    let isStarting: Bool
    let onPlay: () -> Void
    let onOpen: () -> Void

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var library: AudiobookLibrary
    @EnvironmentObject private var player: AudiobookPlayer
    @State private var fetched: BookBlurb?
    @State private var askedForBlurb = false

    var body: some View {
        let blurb = fetched ?? BookBlurbs.shared.cached(title: book.title, author: book.author)
        let progress = library.progress(for: book)
        let started = progress.map { !$0.finished && $0.position > ListenPicks.startedAfter } ?? false
        let isCurrent = player.loaded?.book.id == book.id
        let playing = isCurrent && player.isPlaying
        let action = playing ? "Pause" : (started || isCurrent ? "Resume" : "Play")
        CoverTintedCard(
            title: book.title,
            meta: ListenText.bookMeta(
                author: book.author,
                year: book.year ?? blurb?.year,
                duration: book.duration.map { TimeInterval($0) }),
            description: blurb?.text.map(ListenText.blurbSummary),
            isDescriptionLoading: blurb == nil && !askedForBlurb,
            coverURL: session.client.coverArtURL(id: book.coverArt, size: 600),
            cacheKey: book.coverArt ?? book.id,
            placeholderSymbol: "book.closed.fill",
            progress: started ? progress?.fraction : nil,
            progressNote: started ? progress.map { AudiobookFormat.remaining($0.remaining) } : nil,
            primary: CoverCardAction(
                title: action,
                systemImage: playing ? "pause.fill" : "play.fill",
                isBusy: isStarting,
                accessibilityLabel: "\(action) \(book.title)",
                perform: {
                    if isCurrent { player.playPause() } else { onPlay() }
                }),
            onOpen: onOpen,
            openHint: "Opens the book",
            menuItems: {
                Button(action: onOpen) {
                    Label("Open Book", systemImage: "book")
                }
                Button {
                    library.markFinished(book, finished: true)
                } label: {
                    Label("Mark as Finished", systemImage: "checkmark.circle")
                }
                Button {
                    BoopShare.present(.book(book))
                } label: {
                    Label("Share Book", systemImage: "square.and.arrow.up")
                }
            },
            trailing: {
                BookDownloadCircle(book: book)
            })
            .task(id: book.id) {
                guard BookBlurbs.shared.cached(title: book.title, author: book.author) == nil else { return }
                fetched = await BookBlurbs.shared.blurb(title: book.title, author: book.author)
                askedForBlurb = true
            }
    }
}

/// Saves a whole book from its card. The parts list is fetched on tap, so the
/// shelf only needs the download records to draw this.
private struct BookDownloadCircle: View {
    let book: Audiobook

    @EnvironmentObject private var library: AudiobookLibrary
    @EnvironmentObject private var downloads: DownloadManager
    /// Between the tap and the manager's first record for this book.
    @State private var preparing = false
    @State private var confirmRemove = false

    var body: some View {
        let records = downloads.records.filter { $0.albumId == book.id }
        let done = records.filter { $0.state == "done" }
        let pending = records.filter { $0.state != "done" && $0.state != "failed" }
        let total = max(book.partCount ?? 0, records.count)
        let complete = !done.isEmpty && pending.isEmpty && done.count >= total

        Group {
            if preparing || !pending.isEmpty {
                Button {
                    downloads.cancel(songIds: pending.map(\.songId))
                } label: {
                    BookDownloadRing(
                        songIDs: pending.map(\.songId),
                        doneCount: done.count,
                        total: total,
                        progress: downloads.liveProgress)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(pending.isEmpty)
                .accessibilityLabel("Downloading \(book.title). Stop download")
            } else if complete {
                CoverCardIconButton(
                    systemImage: "arrow.down.circle.fill",
                    accessibilityLabel: "\(book.title) downloaded. Remove download") {
                    confirmRemove = true
                }
            } else {
                CoverCardIconButton(
                    systemImage: "arrow.down.circle",
                    accessibilityLabel: "Download \(book.title)") {
                    download()
                }
            }
        }
        .onChange(of: pending.count) { _, count in
            if count > 0 { preparing = false }
        }
        .confirmationDialog("Remove the download?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove from Phone", role: .destructive) {
                for record in done { downloads.remove(songId: record.songId) }
            }
        } message: {
            Text("It will stream from your server instead.")
        }
    }

    private func download() {
        guard !preparing else { return }
        preparing = true
        Task {
            guard let songs = try? await library.songs(for: book.id), !songs.isEmpty else {
                preparing = false
                return
            }
            downloads.download(songs, albumId: book.id, albumName: book.title)
            // The manager looks each part up before it records it; keep the
            // ring until the first record lands, or give up quietly.
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            preparing = false
        }
    }
}

/// Book-wide download progress with a stop square, like the podcast ring.
private struct BookDownloadRing: View {
    let songIDs: [String]
    let doneCount: Int
    let total: Int
    @ObservedObject var progress: DownloadProgressStore

    var body: some View {
        let inFlight = songIDs.reduce(0.0) { $0 + (progress.values[$1] ?? 0) }
        let fraction = total > 0 ? min(1, (Double(doneCount) + inFlight) / Double(total)) : 0
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.25), lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: max(0.03, fraction))
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(Color.white)
                .frame(width: 8, height: 8)
        }
        .frame(width: 24, height: 24)
        .animation(.linear(duration: 0.25), value: fraction)
        .accessibilityValue("\(Int((fraction * 100).rounded())) percent")
    }
}

/// Search only once the shelf is big enough to need it (and never on the
/// empty setup screen, where the field floated behind the mini player).
private struct BookSearch: ViewModifier {
    let enabled: Bool
    @Binding var query: String

    func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $query,
                               placement: .navigationBarDrawer(displayMode: .automatic),
                               prompt: "Title or author")
        } else {
            content
        }
    }
}

/// Thin rounded progress bar used on book cards.
struct ProgressCapsule: View {
    var fraction: Double
    var tint: Color

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.14))
                Capsule()
                    .fill(tint)
                    .frame(width: max(geo.size.height, geo.size.width * min(1, max(0, fraction))))
            }
        }
        .accessibilityElement()
        .accessibilityLabel("\(Int((fraction * 100).rounded())) percent listened")
    }
}
