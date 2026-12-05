import SwiftUI

/// One book: cover, resume button, chapters and your bookmarks.
struct AudiobookDetailView: View {
    let book: Audiobook

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var library: AudiobookLibrary
    @EnvironmentObject private var player: AudiobookPlayer
    @EnvironmentObject private var downloads: DownloadManager
    @Environment(\.dromeAccent) private var accent
    @State private var loaded: LoadedAudiobook?
    @State private var loadError: String?
    @State private var showAllChapters = false
    /// The EPUB sidecar in this book's folder, if the companion has one.
    @State private var ebook: ShelfBook?
    @State private var openingEbook = false
    @State private var ebookError: String?

    private var isCurrent: Bool { player.loaded?.book.id == book.id }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                    .padding(.horizontal, DromeTheme.Space.screen)
                    .padding(.top, DromeTheme.Space.lg)

                actions
                    .padding(.horizontal, DromeTheme.Space.screen)
                    .padding(.top, DromeTheme.Space.xl)

                let marks = isCurrent ? player.bookmarks : library.store.bookmarks(for: book.id)
                if !marks.isEmpty {
                    bookmarksSection(marks)
                }

                chaptersSection
            }
            .padding(.bottom, DromeTheme.Space.xxl)
        }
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
                    if let loaded {
                        Divider()
                        downloadButton(loaded)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("More")
            }
        }
        .task(id: book.id) { await load() }
        .task(id: book.id) { await loadEbook() }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .top, spacing: DromeTheme.Space.lg) {
            RemoteImage(
                url: session.client.coverArtURL(id: book.coverArt, size: 800),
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
        if let year = book.year, year > 0 { bits.append(String(year)) }
        return bits.joined(separator: " · ")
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

    @ViewBuilder
    private func downloadButton(_ loaded: LoadedAudiobook) -> some View {
        let songs = loaded.parts.map(\.song)
        let done = songs.allSatisfy { downloads.isDownloaded($0.id) }
        if done {
            Label("Downloaded", systemImage: "checkmark.circle")
        } else {
            Button {
                downloads.download(songs, albumId: book.id, albumName: book.title)
            } label: {
                Label("Download for Offline", systemImage: "arrow.down.circle")
            }
        }
    }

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

    // MARK: Bookmarks

    private func bookmarksSection(_ marks: [AudiobookBookmark]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionTitle("Bookmarks")
            ForEach(marks) { mark in
                Button {
                    player.play(book, from: mark.position)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "bookmark.fill")
                            .foregroundStyle(accent)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mark.note.isEmpty ? (mark.chapterTitle ?? "Bookmark") : mark.note)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Text(bookmarkSubtitle(mark))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, DromeTheme.Space.screen)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, DromeTheme.Space.xl)
    }

    private func bookmarkSubtitle(_ mark: AudiobookBookmark) -> String {
        var bits = [Formatters.playbackTime(mark.position)]
        if !mark.note.isEmpty, let chapter = mark.chapterTitle { bits.append(chapter) }
        return bits.joined(separator: " · ")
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
