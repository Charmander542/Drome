import SwiftUI

/// One book: cover over its own colour, resume button, blurb and chapters.
struct AudiobookDetailView: View {
    let book: Audiobook

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var library: AudiobookLibrary
    @EnvironmentObject private var player: AudiobookPlayer
    @Environment(\.dromeAccent) private var accent
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var loaded: LoadedAudiobook?
    @State private var loadError: String?
    @State private var showAllChapters = false
    /// The EPUB sidecar in this book's folder, if the companion has one.
    @State private var ebook: ShelfBook?
    @State private var openingEbook = false
    @State private var ebookError: String?
    @State private var fetchedBlurb: BookBlurb?
    @State private var showFullBlurb = false
    @State private var showReadAlong = false
    @State private var showFindEbook = false
    /// Read-along text already saved on this iPhone.
    @State private var hasReadAlongText = false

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
        #if os(iOS)
        .task(id: book.id) { refreshReadAlongText() }
        .fullScreenCover(isPresented: $showReadAlong) {
            ReadAlongScreen(book: book)
                .environmentObject(session)
                .environmentObject(player)
        }
        .sheet(isPresented: $showFindEbook, onDismiss: {
            refreshReadAlongText()
            Task { await loadEbook() }
        }) {
            ReadAlongSourcesSheet(book: book) {
                showFindEbook = false
                Task { @MainActor in
                    // Let the sheet finish closing before the cover opens.
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    openReadAlong()
                }
            }
            .environmentObject(session)
            .environmentObject(player)
        }
        #endif
        .task(id: book.id) {
            guard blurb == nil else { return }
            fetchedBlurb = await BookBlurbs.shared.blurb(title: book.title, author: book.author)
        }
    }

    // MARK: Header

    private var header: some View {
        // The cover goes above with large text, so the title gets the width.
        let large = typeSize.isAccessibilitySize
        let layout = large
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: DromeTheme.Space.lg))
            : AnyLayout(HStackLayout(alignment: .top, spacing: DromeTheme.Space.lg))
        return layout {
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
                    .lineLimit(large ? nil : 4)
                    .fixedSize(horizontal: false, vertical: true)
                Text(book.displayAuthor)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(large ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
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

            #if os(iOS)
            // Side by side, or stacked when large text would cut the labels off.
            let pair = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 10))
                : AnyLayout(HStackLayout(spacing: 10))
            pair {
                capsuleButton("Read Along", symbol: "book.pages") { openReadAlong() }
                    .accessibilityIdentifier("drome.audiobook.readAlong")
                if let ebook {
                    ebookButton(ebook)
                } else if !hasReadAlongText {
                    capsuleButton("Find EPUB", symbol: "magnifyingglass") { showFindEbook = true }
                        .accessibilityIdentifier("drome.audiobook.findEbook")
                }
            }
            #else
            if let ebook { ebookButton(ebook) }
            #endif
            if let ebookError {
                Text(ebookError)
                    .font(.caption)
                    .foregroundStyle(.red)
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

    private func ebookButton(_ ebook: ShelfBook) -> some View {
        capsuleButton("Read \(ebook.format.uppercased())", symbol: "book.closed", busy: openingEbook) {
            openEbook(ebook)
        }
        .disabled(openingEbook)
        .accessibilityIdentifier("drome.audiobook.readEbook")
    }

    private func capsuleButton(_ title: String, symbol: String, busy: Bool = false,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if busy {
                    ProgressView()
                } else {
                    Image(systemName: symbol)
                }
                Text(title)
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    .minimumScaleFactor(0.85)
            }
            .font(.subheadline.weight(.semibold))
            .padding(.vertical, 8)
            // The same height side by side, whatever the icons.
            .frame(maxWidth: .infinity, minHeight: 46)
            .background(Capsule().fill(Color.white.opacity(0.12)))
        }
        .buttonStyle(.plain)
    }

    #if os(iOS)
    // MARK: Read along

    /// Read along follows the narrator, so the book starts playing first.
    private func openReadAlong() {
        if !isCurrent { player.play(book) }
        showReadAlong = true
    }

    private func refreshReadAlongText() {
        hasReadAlongText = ReadAlongStore(serverKey: session.account.serverKey).hasText(bookID: book.id)
    }
    #endif

    // MARK: EPUB sidecar

    private func loadEbook() async {
        guard let client = session.wishlist else { return }
        ebook = try? await client.shelfMatch(title: book.title, author: book.author ?? "")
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
