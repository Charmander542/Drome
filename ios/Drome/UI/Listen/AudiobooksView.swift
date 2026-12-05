import SwiftUI

/// Books shelf: "Continue listening" up top, then the whole library.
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
                    let resume = library.continueListening
                    if query.isEmpty, !resume.isEmpty {
                        continueSection(resume)
                    }
                    if query.isEmpty {
                        EbookShelfRail()
                    }
                    allBooksSection
                }
            }
            .padding(.bottom, DromeTheme.Space.xl)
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
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel("Find books to download")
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
                setupStep(3, "Pull down here to refresh. Drome keeps books out of your music automatically.")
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
                Label("Find Books", systemImage: "magnifyingglass")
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
