import SwiftUI

/// One book: cover over its own colour, resume button, blurb and chapters.
struct AudiobookDetailView: View {
    let book: Audiobook

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var library: AudiobookLibrary
    @EnvironmentObject private var player: AudiobookPlayer
    @Environment(\.dromeAccent) private var accent
    @State private var loaded: LoadedAudiobook?
    @State private var loadError: String?
    @State private var showAllChapters = false
    /// The EPUB sidecar in this book's folder, if the companion has one.
    @State private var ebook: ShelfBook?
    @State private var openingEbook = false
    @State private var ebookError: String?
    /// The EPUB wish for this book, when the listener has asked for one.
    @State private var ebookWish: BookWish?
    @State private var wishingEbook = false
    @State private var fetchedBlurb: BookBlurb?
    @State private var showFullBlurb = false

    private var isCurrent: Bool { player.loaded?.book.id == book.id }
    private var coverURL: URL? { session.client.coverArtURL(id: book.coverArt, size: 800) }
    private var blurb: BookBlurb? {
        fetchedBlurb ?? BookBlurbs.shared.cached(title: book.title, author: book.author)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                    .padding(.horizontal, DromeTheme.Space.screen)
                    .padding(.top, DromeTheme.Space.lg)

                actions
                    .padding(.horizontal, DromeTheme.Space.screen)
                    .padding(.top, DromeTheme.Space.xl)

                if let text = blurb?.text {
                    aboutSection(text)
                }

                chaptersSection
            }
            .padding(.bottom, DromeTheme.Space.xxl)
        }
        // Same cover URL and cache key as the shelf, so the colour is usually ready.
        .background(ArtworkCanvas(coverURL: coverURL, cacheKey: book.coverArt ?? book.id))
        .navigationTitle(book.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    let finished = library.finishedBooks.contains(book.id)
                    Button {
                        library.markFinished(book, finished: !finished)
                    } label: {
                        Label(finished ? "Mark as Unfinished" : "Mark as Finished",
                              systemImage: finished ? "arrow.uturn.backward" : "checkmark.circle")
                    }
                    Button {
                        player.play(book, from: 0)
                    } label: {
                        Label("Start Over", systemImage: "backward.end.fill")
                    }
                    Divider()
                    Button {
                        BoopShare.present(.book(book))
                    } label: {
                        Label("Share Book", systemImage: "square.and.arrow.up")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("More")
            }
        }
        .task(id: book.id) { await load() }
        .task(id: book.id) { await loadEbook() }
        .task(id: book.id) {
            guard blurb == nil else { return }
            fetchedBlurb = await BookBlurbs.shared.blurb(title: book.title, author: book.author)
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .top, spacing: DromeTheme.Space.lg) {
            RemoteImage(
                url: coverURL,
                placeholderSymbol: "book.closed.fill",
                holdImageWhileLoading: true)
                .frame(width: 140, height: 140)
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
                .shadow(color: .black.opacity(0.4), radius: 14, y: 8)

            VStack(alignment: .leading, spacing: 6) {
                Text(book.title)
                    .font(.title3.weight(.bold))
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                Text(book.displayAuthor)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Text(metaLine)
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
                    .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var metaLine: String {
        var bits: [String] = []
        let total = loaded?.duration ?? TimeInterval(book.duration ?? 0)
        if total > 0 { bits.append(AudiobookFormat.length(total)) }
        if let chapters = loaded?.chapters.count, chapters > 1 { bits.append("\(chapters) chapters") }
        if let year = book.year ?? blurb?.year, year > 0 { bits.append(String(year)) }
        return bits.joined(separator: " · ")
    }

    // MARK: About

    /// The blurb, a few lines at first. The whole text is a tap away.
    private func aboutSection(_ text: String) -> some View {
        let long = text.count > 320 || text.contains("\n")
        return VStack(alignment: .leading, spacing: DromeTheme.Space.sm) {
            Text("About")
                .font(DromeTheme.sectionFont)
                .accessibilityAddTraits(.isHeader)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.8))
                .lineLimit(showFullBlurb || !long ? nil : 5)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if long {
                Button(showFullBlurb ? "Less" : "More") {
                    withAnimation(DromeTheme.Motion.expand) { showFullBlurb.toggle() }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(accent)
                .accessibilityLabel(showFullBlurb ? "Show less of the description" : "Show the whole description")
            }
        }
        .padding(.horizontal, DromeTheme.Space.screen)
        .padding(.top, DromeTheme.Space.xl)
    }

    // MARK: Actions

    private var actions: some View {
        let progress = library.progress(for: book)
        let started = (progress?.position ?? 0) > 30 && progress?.finished != true
        let playing = isCurrent && player.isPlaying
        return VStack(alignment: .leading, spacing: 12) {
            Button {
                if isCurrent { player.playPause() } else { player.play(book) }
            } label: {
                HStack(spacing: 10) {
                    if player.isLoading && !isCurrent {
                        ProgressView().tint(DromeTheme.contrastingInk(on: accent))
                    } else {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                    }
                    Text(playing ? "Pause" : (started ? "Resume" : "Play"))
                }
                .font(.headline)
                .foregroundStyle(DromeTheme.contrastingInk(on: accent))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("drome.audiobook.play")

            if let loaded {
                ListenDownloadButton(
                    songs: loaded.parts.map(\.song),
                    albumID: book.id,
                    albumName: book.title,
                    tint: accent)
            }

            if let ebook {
                Button {
                    openEbook(ebook)
                } label: {
                    HStack(spacing: 10) {
                        if openingEbook {
                            ProgressView()
                        } else {
                            Image(systemName: "book.pages")
                        }
                        Text("Read \(ebook.format.uppercased())")
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Capsule().fill(Color.white.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .disabled(openingEbook)
                .accessibilityIdentifier("drome.audiobook.readEbook")
                if let ebookError {
                    Text(ebookError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } else if session.wishlist != nil {
                wantEbookButton
            }

            if let progress, started {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressCapsule(fraction: progress.fraction, tint: accent)
                        .frame(height: 4)
                    HStack {
                        Text("\(Int((progress.fraction * 100).rounded(.down)))% listened")
                        Spacer()
                        Text(AudiobookFormat.remaining(progress.remaining))
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(DromeTheme.muted)
                }
            } else if library.finishedBooks.contains(book.id) {
                Label("Finished", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
            }
        }
    }

    // MARK: EPUB sidecar

    private func loadEbook() async {
        guard let client = session.wishlist else { return }
        ebook = try? await client.shelfMatch(title: book.title, author: book.author ?? "")
        if ebook == nil, let wishes = try? await client.bookWishes() {
            let meta = ebookMeta
            ebookWish = wishes.first { $0.kind == .ebook && Self.sameBook($0.book, meta) }
        }
    }

    /// "Want the EPUB": asks the companion for this book's EPUB. Once it turns
    /// up next to the audio, the button becomes "Read EPUB".
    private var wantEbookButton: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                Task { await wantEbook() }
            } label: {
                HStack(spacing: 10) {
                    if wishingEbook {
                        ProgressView()
                    } else {
                        Image(systemName: ebookWish == nil ? "plus" : "checkmark")
                    }
                    Text(ebookWish == nil ? "Want the EPUB" : "EPUB on Your Wishlist")
                }
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Capsule().fill(Color.white.opacity(0.12)))
            }
            .buttonStyle(.plain)
            .disabled(wishingEbook || ebookWish != nil)
            .accessibilityIdentifier("drome.audiobook.wantEbook")
            if let ebookError {
                Text(ebookError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private var ebookMeta: BookMeta {
        let authors = (book.author ?? "")
            .components(separatedBy: " & ")
            .flatMap { $0.components(separatedBy: ", ") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return BookMeta(
            id: "library:\(book.id)", provider: "library", providerId: book.id,
            title: book.title, authors: authors, year: book.year)
    }

    private static func sameBook(_ a: BookMeta, _ b: BookMeta) -> Bool {
        if a.id == b.id { return true }
        guard a.title.lowercased() == b.title.lowercased() else { return false }
        let left = Set(a.authors.map { $0.lowercased() })
        let right = Set(b.authors.map { $0.lowercased() })
        return left.isEmpty || right.isEmpty || !left.isDisjoint(with: right)
    }

    private func wantEbook() async {
        guard let client = session.wishlist, !wishingEbook, ebookWish == nil else { return }
        wishingEbook = true
        ebookError = nil
        defer { wishingEbook = false }
        do {
            let wish = try await client.wantBook(ebookMeta, kind: .ebook)
            ebookWish = wish
            // The EPUB was already there (the shelf just hadn't been asked).
            if wish.inLibrary {
                ebook = try? await client.shelfMatch(title: book.title, author: book.author ?? "")
            }
        } catch {
            ebookError = CompanionNetworkError.shortReason(for: error)
        }
    }

    private func openEbook(_ item: ShelfBook) {
        guard let client = session.wishlist else { return }
        openingEbook = true
        ebookError = nil
        Task {
            do {
                try await EbookOpener.open(item, client: client)
            } catch {
                ebookError = error.localizedDescription
            }
            openingEbook = false
        }
    }

    // MARK: Chapters

    private var chaptersSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionTitle("Chapters")
            if let loaded {
                let chapters = loaded.chapters
                let currentIndex = isCurrent ? player.chapterIndex : nil
                let limit = showAllChapters ? chapters.count : min(chapters.count, 40)
                ForEach(chapters.prefix(limit)) { chapter in
                    chapterRow(chapter, isCurrent: chapter.index == currentIndex)
                }
                if chapters.count > limit {
                    Button("Show all \(chapters.count) chapters") { showAllChapters = true }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, DromeTheme.Space.screen)
                        .padding(.vertical, 12)
                }
            } else if let loadError {
                Text(loadError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, DromeTheme.Space.screen)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            }
        }
        .padding(.top, DromeTheme.Space.xl)
    }

    private func chapterRow(_ chapter: AudiobookChapter, isCurrent: Bool) -> some View {
        let progress = library.progress(for: book)
        let listened = (progress?.position ?? 0) >= chapter.end - 1 && !isCurrent
        return Button {
            player.play(book, from: chapter.start)
        } label: {
            HStack(spacing: 12) {
                Text("\(chapter.index + 1)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(isCurrent ? accent : DromeTheme.muted)
                    .frame(width: 28, alignment: .trailing)
                VStack(alignment: .leading, spacing: 2) {
                    Text(chapter.title)
                        .font(.body.weight(isCurrent ? .semibold : .regular))
                        .foregroundStyle(isCurrent ? accent : (listened ? .secondary : .primary))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(AudiobookFormat.length(chapter.duration))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if isCurrent {
                    Image(systemName: player.isPlaying ? "waveform" : "pause.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(accent)
                        .symbolEffect(.variableColor.iterative, isActive: player.isPlaying)
                } else if listened {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(DromeTheme.muted)
                }
            }
            .padding(.horizontal, DromeTheme.Space.screen)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(DromeTheme.sectionFont)
            .padding(.horizontal, DromeTheme.Space.screen)
            .padding(.bottom, 6)
    }

    private func load() async {
        if isCurrent, let current = player.loaded {
            loaded = current
            return
        }
        do {
            loaded = try await library.load(book)
        } catch {
            loadError = error.localizedDescription
        }
    }
}
