#if os(iOS) || os(macOS)
import SwiftUI
import UniformTypeIdentifiers

/// Read along with an audiobook: the sentence being read, large, with the
/// one before and the next ones dimmed; its words light up as the narrator
/// says them. Opens from the player's tools and from the book page.
struct ReadAlongScreen: View {
    let book: Audiobook
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var player: AudiobookPlayer

    var body: some View {
        ReadAlongContent(book: book, session: session, player: player)
            .environmentObject(session.downloads)
    }
}

private struct ReadAlongContent: View {
    @StateObject private var model: ReadAlongModel
    @ObservedObject private var player: AudiobookPlayer
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dromeAccent) private var accent
    @EnvironmentObject private var session: AppSession
    @AppStorage("readAlong.textSize") private var textSize = 1
    @State private var showSources = false
    @State private var confirmRemove = false

    init(book: Audiobook, session: AppSession, player: AudiobookPlayer) {
        _model = StateObject(wrappedValue: ReadAlongModel(book: book, session: session, player: player))
        _player = ObservedObject(wrappedValue: player)
    }

    private var isThisBook: Bool { player.loaded?.book.id == model.book.id }

    var body: some View {
        VStack(spacing: 0) {
            header
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer
        }
        // Behind, not beside: the tall wash mustn't push the screen past the
        // safe area on shorter phones.
        .background {
            ZStack {
                ArtworkCanvas(coverURL: session.client.coverArtURL(id: model.book.coverArt, size: 800),
                              cacheKey: model.book.coverArt ?? model.book.id, height: 900)
                Color.black.opacity(0.3)
            }
            .ignoresSafeArea()
        }
        .preferredColorScheme(.dark)
        .onAppear { model.start() }
        .onDisappear { model.stop() }
        .onChange(of: scenePhase) { _, phase in
            // Keep the battery for the narrator while the phone is put away.
            if phase == .background { model.stop() }
            if phase == .active { model.start() }
        }
        .sheet(isPresented: $showSources) {
            NavigationStack {
                ScrollView {
                    ReadAlongTextSources(model: model, onAdded: { showSources = false })
                        .padding(DromeTheme.Space.screen)
                }
                .background(DromeTheme.background)
                .navigationTitle("Book Text")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        DromeSheetCloseButton { showSources = false }
                    }
                }
            }
            .environmentObject(session)
            .preferredColorScheme(.dark)
        }
        .confirmationDialog("Remove this book's text?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove Text", role: .destructive) { model.removeText() }
        } message: {
            Text("The text and its timings are deleted from this iPhone. You can add it again any time.")
        }
        .accessibilityIdentifier("drome.readAlong")
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 4) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.down")
                    .font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Close read along")
            Spacer(minLength: 0)
            VStack(spacing: 2) {
                Text(model.book.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Menu {
                Button { textSize = min(3, textSize + 1) } label: {
                    Label("Larger Text", systemImage: "textformat.size.larger")
                }
                .disabled(textSize >= 3)
                Button { textSize = max(0, textSize - 1) } label: {
                    Label("Smaller Text", systemImage: "textformat.size.smaller")
                }
                .disabled(textSize <= 0)
                if model.text != nil {
                    Divider()
                    Button { showSources = true } label: {
                        Label("Change Book Text", systemImage: "book.pages")
                    }
                    Button { model.startOver() } label: {
                        Label("Line Up Again", systemImage: "arrow.clockwise")
                    }
                    Button(role: .destructive) { confirmRemove = true } label: {
                        Label("Remove Book Text", systemImage: "trash")
                    }
                    if let source = model.source {
                        Divider()
                        Text(source.label + (source.title.map { " · \($0)" } ?? ""))
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Read along options")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.top, 4)
        // Like the player's header: it grows only so far, leaving the room
        // to the book's text, which keeps growing.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private var subtitle: String {
        if isThisBook, let chapter = player.currentChapter, (player.loaded?.chapters.count ?? 0) > 1 {
            return chapter.title
        }
        return model.book.displayAuthor
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loading:
            ProgressView().tint(.white)
        case .needsText:
            ScrollView {
                ReadAlongTextSources(model: model, onAdded: nil)
                    .padding(.horizontal, DromeTheme.Space.screen)
                    .padding(.vertical, DromeTheme.Space.lg)
            }
        case .gettingText(let message):
            waiting(message, fraction: nil)
        case .gettingModel(let fraction):
            waiting("Getting the on-device speech model…", fraction: fraction)
        case .unavailable(let message):
            note(symbol: "text.page.slash", title: "Read along isn't available", detail: message)
        case .ready:
            if isThisBook {
                ReadAlongPassage(model: model, player: player, clock: player.clock,
                                 textSize: textSize, accent: accent)
            } else {
                VStack(spacing: 16) {
                    note(symbol: "book.pages", title: "Play the book to read along",
                         detail: "The words follow the narrator, so read along starts with the audio.")
                    Button {
                        player.play(model.book)
                    } label: {
                        Label("Play", systemImage: "play.fill")
                            .font(.headline)
                            .foregroundStyle(DromeTheme.contrastingInk(on: accent))
                            .padding(.horizontal, 28)
                            .padding(.vertical, 12)
                            .background(accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func waiting(_ message: String, fraction: Double?) -> some View {
        VStack(spacing: 14) {
            if let fraction {
                ProgressView(value: fraction)
                    .tint(.white)
                    .frame(width: 180)
            } else {
                ProgressView().tint(.white)
            }
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
        }
        .padding(32)
    }

    private func note(symbol: String, title: String, detail: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(.white.opacity(0.6))
            Text(title)
                .font(.headline)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.7))
                .multilineTextAlignment(.center)
        }
        .padding(32)
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 6) {
            if let notice = model.notice, model.phase == .ready {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .onTapGesture { model.notice = nil }
            }
            HStack(spacing: 40) {
                Button { player.skipBackward() } label: {
                    Image(systemName: skipSymbol("gobackward", player.skipBackSeconds))
                        .font(.title2.weight(.semibold))
                        .frame(width: 52, height: 52)
                }
                .accessibilityLabel("Back \(Int(player.skipBackSeconds)) seconds")
                // The player's white button, a size down.
                Button { player.playPause() } label: {
                    ZStack {
                        Circle().fill(Color.white).frame(width: 60, height: 60)
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(.black)
                            .offset(x: player.isPlaying ? 0 : 2)
                    }
                }
                .buttonStyle(ReadAlongPressStyle())
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                Button { player.skipForward() } label: {
                    Image(systemName: skipSymbol("goforward", player.skipForwardSeconds))
                        .font(.title2.weight(.semibold))
                        .frame(width: 52, height: 52)
                }
                .accessibilityLabel("Forward \(Int(player.skipForwardSeconds)) seconds")
            }
            .foregroundStyle(.white)
            .disabled(!isThisBook)
            .opacity(isThisBook ? 1 : 0.4)
        }
        .padding(.bottom, 14)
    }

    private func skipSymbol(_ base: String, _ seconds: Double) -> String {
        let n = Int(seconds)
        return [5, 10, 15, 30, 45, 60, 75, 90].contains(n) ? "\(base).\(n)" : base
    }
}

// MARK: - Passage

/// The lines around the narrator, redrawn every frame while playing.
private struct ReadAlongPassage: View {
    @ObservedObject var model: ReadAlongModel
    @ObservedObject var player: AudiobookPlayer
    /// Observed so a seek while paused redraws too.
    @ObservedObject var clock: PlaybackClock
    let textSize: Int
    let accent: Color

    @ScaledMetric(relativeTo: .title2) private var baseSize: CGFloat = 24

    /// Lines switch a moment before their first word, as the eye needs.
    private static let lead: TimeInterval = 0.12

    private var fontSize: CGFloat {
        let scale: [CGFloat] = [0.82, 1.0, 1.2, 1.42]
        return baseSize * scale[max(0, min(3, textSize))]
    }

    var body: some View {
        GeometryReader { proxy in
            // Large type gets shorter lines, so the one being read fits whole,
            // and long words that can't fit a line break where a dictionary
            // would break them.
            let lines = model.lines(maxWords: Self.lineWords(fontSize: fontSize, in: proxy.size))
            let hyphenate = fontSize * 8 > proxy.size.width
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !player.isPlaying)) { _ in
                let now = player.livePosition + Self.lead
                passage(at: now, lines: lines, hyphenate: hyphenate)
            }
            // Centred, as the notes were before the reader measured the room.
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .padding(.horizontal, 26)
    }

    /// About the most words a line can have and still fit between the fades
    /// at this size, a little to spare; never more than the text's own lines.
    static func lineWords(fontSize: CGFloat, in size: CGSize) -> Int {
        guard size.width > 0, size.height > 0, fontSize > 0 else { return ReadAlongText.maxLineWords }
        let rows = size.height * 0.7 / (fontSize * 1.38)
        let lettersPerRow = size.width / (fontSize * 0.55)
        let words = (rows * lettersPerRow / 6.5).rounded(.down)
        return Int(min(CGFloat(ReadAlongText.maxLineWords), max(4, words)))
    }

    @ViewBuilder
    private func passage(at time: TimeInterval, lines: ReadAlongText?, hyphenate: Bool) -> some View {
        if let text = lines {
            let tap: (Int) -> Void = { seek($0, in: text) }
            if let position = model.position(at: time) {
                ReadAlongLines(text: text, focus: text.line(containing: position.word),
                               spokenThrough: position.word, caption: nil,
                               fontSize: fontSize, hyphenate: hyphenate, accent: accent, onTap: tap)
            } else if !model.isHeard(time) {
                notYet(at: time)
            } else if let next = model.upcomingLine(after: time, within: 90, in: text) {
                ReadAlongLines(text: text, focus: next, spokenThrough: nil, caption: "Up next",
                               fontSize: fontSize, hyphenate: hyphenate, accent: accent, onTap: tap)
            } else if let previous = model.previousLine(before: time, in: text) {
                ReadAlongLines(text: text, focus: previous, spokenThrough: Int.max, caption: nil,
                               fontSize: fontSize, hyphenate: hyphenate, accent: accent, onTap: tap)
                    .opacity(0.6)
            } else {
                status(symbol: "waveform", title: "The narrator is off the page",
                       detail: "This stretch isn't in the book's text — an intro or credits, maybe.")
            }
        }
    }

    /// This moment hasn't been lined up yet.
    @ViewBuilder
    private func notYet(at time: TimeInterval) -> some View {
        if model.needsAudio {
            VStack(spacing: 16) {
                status(symbol: "arrow.down.circle", title: "Download the book to read along",
                       detail: "Boop lines the words up by listening to the audio on your iPhone, a few minutes ahead of the narrator. Nothing is uploaded.")
                ListenDownloadButton(songs: model.partsToDownload(from: time),
                                     albumID: model.book.id, albumName: model.book.title, tint: accent)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 22)
                    .padding(.vertical, 11)
                    .background(Capsule().fill(Color.white.opacity(0.14)))
            }
        } else {
            VStack(spacing: 14) {
                ProgressView().tint(.white)
                Text("Lining up the text…")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
            }
        }
    }

    private func status(symbol: String, title: String, detail: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.white.opacity(0.55))
            Text(title)
                .font(.headline)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.7))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func seek(_ line: Int, in lines: ReadAlongText) {
        guard let time = model.startTime(ofLine: line, in: lines) else { return }
        player.seek(to: max(0, time - 0.05))
    }
}

/// The line being read and its neighbours, the read line held at a fixed
/// height so the eye doesn't chase it.
private struct ReadAlongLines: View {
    let text: ReadAlongText
    let focus: Int
    /// The last word said; `nil` lights nothing, `Int.max` the whole line.
    let spokenThrough: Int?
    let caption: String?
    let fontSize: CGFloat
    /// Soft hyphens in long words (large type only).
    var hyphenate = false
    let accent: Color
    let onTap: (Int) -> Void

    var body: some View {
        // One more line above than is shown, invisible: as the focus moves
        // on, the line leaving slides up and fades with the rest instead of
        // vanishing where it stood under the one taking its place.
        let first = max(0, focus - 2)
        let last = min(text.lineCount - 1, focus + 3)
        let lines = first <= last ? Array(first...last) : []
        ReadAlongStackLayout(focusIndex: focus - first, anchor: 0.34, spacing: fontSize * 0.85) {
            ForEach(lines, id: \.self) { line in
                let shown = line >= focus - 1
                lineView(line)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { onTap(line) }
                    .opacity(shown ? 1 : 0)
                    .allowsHitTesting(shown)
                    .accessibilityHidden(!shown)
                    .transition(.opacity)
                    .accessibilityAddTraits(line == focus ? .isSelected : [])
            }
        }
        .animation(.easeInOut(duration: 0.4), value: focus)
        .mask(
            LinearGradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: 0.12),
                .init(color: .black, location: 0.86),
                .init(color: .clear, location: 1),
            ], startPoint: .top, endPoint: .bottom))
    }

    @ViewBuilder
    private func lineView(_ line: Int) -> some View {
        let flags = text.lineFlags[line]
        let words = text.words[text.wordRange(ofLine: line)].map {
            hyphenate ? ReadAlongHyphens.soft($0, language: text.language) : $0
        }
        let start = text.lineStarts[line]
        VStack(alignment: .leading, spacing: 6) {
            if line == focus, let caption {
                Text(caption.uppercased())
                    .font(.caption2.weight(.bold))
                    .tracking(1.2)
                    .foregroundStyle(accent)
            }
            if flags.contains(.heading) {
                Text(words.joined(separator: " "))
                    .font(.system(size: fontSize * 0.78, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(accent.opacity(line == focus ? 1 : 0.55))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                styledWords(words, line: line, start: start)
                    .font(.system(size: fontSize, weight: .semibold))
                    .lineSpacing(fontSize * 0.16)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        // A little air before a new paragraph; the same in every state, so a
        // line doesn't change height as it takes the focus.
        .padding(.top, flags.contains(.paragraphStart) ? fontSize * 0.3 : 0)
    }

    private func styledWords(_ words: [String], line: Int, start: Int) -> Text {
        if line != focus {
            let opacity = line < focus ? 0.42 : (line == focus + 1 ? 0.32 : 0.2)
            return Text(words.joined(separator: " ")).foregroundColor(.white.opacity(opacity))
        }
        let lit = spokenThrough ?? (start - 1)
        return words.enumerated().reduce(Text("")) { partial, item in
            let index = start + item.offset
            let piece = Text((item.offset == 0 ? "" : " ") + item.element)
                .foregroundColor(.white.opacity(index <= lit ? 1 : 0.5))
            return partial + piece
        }
    }
}

/// Puts the focus line's top at `anchor` of the height, earlier lines above
/// it and later ones below. A tall focus line moves up so it stays whole.
private struct ReadAlongStackLayout: Layout {
    var focusIndex: Int
    var anchor: CGFloat
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 320, height: proposal.height ?? 560)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let width = bounds.width
        let sizes = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
        let focus = min(max(0, focusIndex), subviews.count - 1)
        // Clear of the fades at the top and bottom (see the mask).
        let highest = bounds.minY + bounds.height * 0.12
        let lowest = bounds.maxY - bounds.height * 0.14
        var top = bounds.minY + bounds.height * anchor
        let overflow = top + sizes[focus].height - lowest
        if overflow > 0 { top = max(highest, top - overflow) }
        func place(_ index: Int, at y: CGFloat) {
            subviews[index].place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading,
                                  proposal: ProposedViewSize(width: width, height: sizes[index].height))
        }
        place(focus, at: top)
        var y = top
        if focus > 0 {
            for index in stride(from: focus - 1, through: 0, by: -1) {
                y -= spacing + sizes[index].height
                place(index, at: y)
            }
        }
        y = top + sizes[focus].height
        if focus + 1 < subviews.count {
            for index in (focus + 1)..<subviews.count {
                y += spacing
                place(index, at: y)
                y += sizes[index].height
            }
        }
    }
}

// MARK: - Getting the text

/// Where a book's text comes from: the EPUB that Find Books keeps beside the
/// audiobook on the companion (picked up by itself, even one that's still
/// downloading there), one picked from the server's EPUBs, or a file.
struct ReadAlongTextSources: View {
    @ObservedObject var model: ReadAlongModel
    /// Shown as "Read Along" once text is in, when set.
    let onAdded: (() -> Void)?

    @EnvironmentObject private var session: AppSession
    @Environment(\.dromeAccent) private var accent
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var importing = false
    @State private var showFinder = false
    @State private var shelf: [ShelfBook]?
    @State private var loadingShelf = false
    @State private var shelfError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: DromeTheme.Space.lg) {
            header
            if let source = model.source, model.text != nil {
                added(source)
            }
            if case .gettingText(let message) = model.phase {
                HStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text(message)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
            }
            if let notice = model.notice {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.text == nil {
                serverCard
            } else if session.wishlist != nil {
                changeCard
            }
            if shelf != nil || loadingShelf || shelfError != nil {
                shelfCard
            }
            fileLink
        }
        .disabled(isBusy)
        .task { await model.watchServer() }
        // A new text closes the list it was picked from.
        .onChange(of: model.source) { _, _ in
            shelf = nil
            shelfError = nil
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.epub, .plainText]) { result in
            if case .success(let url) = result { model.attach(fileAt: url) }
        }
        .sheet(isPresented: $showFinder, onDismiss: { model.checkCompanion() }) {
            NavigationStack {
                BookFinderView(initialQuery: searchQuery, initialKind: .ebook) {
                    // Queued: back to read along, which follows the download.
                    Task {
                        try? await Task.sleep(nanoseconds: 700_000_000)
                        showFinder = false
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        DromeSheetCloseButton { showFinder = false }
                    }
                }
            }
            .environmentObject(session)
            .environmentObject(session.audiobooks)
            .preferredColorScheme(.dark)
        }
    }

    private var isBusy: Bool {
        if case .gettingText = model.phase { return true }
        return false
    }

    private var searchQuery: String {
        [model.book.title, model.book.author ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    // MARK: Pieces

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(model.text == nil ? "Add the book’s text" : "Ready to read along")
                .font(DromeTheme.headlineFont)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if model.text == nil {
                Text("Read along shows this book’s EPUB a sentence at a time, lined up with the narration on your iPhone. Nothing is uploaded.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.72))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func added(_ source: ReadAlongSource) -> some View {
        Label(source.label + (source.title.map { " · \($0)" } ?? ""), systemImage: "checkmark.circle.fill")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(accent)
            .fixedSize(horizontal: false, vertical: true)
        if let onAdded {
            Button(action: onAdded) {
                Text("Read Along")
                    .font(.headline)
                    .foregroundStyle(DromeTheme.contrastingInk(on: accent))
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(Capsule().fill(accent))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    private var serverCard: some View {
        card(symbol: "server.rack", title: "Your server") {
            switch model.server {
            case .unknown, .checking:
                HStack(spacing: 8) {
                    ProgressView().tint(.white)
                    detail("Looking for this book’s EPUB…")
                }
            case .unavailable(let message):
                detail(message ?? "Add your companion server in Settings and Find Books gets EPUBs for your audiobooks.")
            case .unreachable(let message):
                detail(message.map { "Your companion server couldn’t look for this book’s EPUB: \($0)" }
                       ?? "Couldn’t reach your companion server to look for this book’s EPUB.")
                capsule("Try Again", filled: true) { model.checkCompanion() }
                    .padding(.top, 2)
            case .missing:
                detail("No EPUB for this book yet. Find one and your server files it next to the audiobook. Read along picks it up as soon as it lands.")
                actions(("Find the EPUB", { showFinder = true }), ("Choose on Server", loadShelf))
            case .unusable(let format):
                detail("Your server has this book as \(format.uppercased()), which read along can’t use. Find the EPUB and it goes right beside it.")
                actions(("Find the EPUB", { showFinder = true }), ("Choose on Server", loadShelf))
            case .downloading(let job):
                if job.isActive {
                    downloadProgress(job)
                } else {
                    detail("The EPUB download didn’t finish: \(job.error ?? "it failed").")
                    actions(("Try Again", { model.retryServerDownload(job) }), ("Find Another", { showFinder = true }))
                }
            }
        }
    }

    private func downloadProgress(_ job: BookDownload) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Downloading “\(job.book.title)” to your server")
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            ProgressView(value: min(1, max(0, job.progress)))
                .tint(accent)
            Text(job.statusText)
                .font(.footnote.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
            detail("Read along starts as soon as it’s there.")
        }
        .accessibilityElement(children: .combine)
    }

    /// With text in: another EPUB from the server or Find Books.
    private var changeCard: some View {
        card(symbol: "arrow.triangle.2.circlepath", title: "Use a different EPUB") {
            detail("Pick another EPUB on your server, or find a better edition.")
            actions(("Choose on Server", loadShelf), ("Find Books", { showFinder = true }), filledFirst: false)
        }
    }

    private var shelfCard: some View {
        card(symbol: "books.vertical", title: "EPUBs on your server") {
            if loadingShelf {
                HStack(spacing: 8) {
                    ProgressView().tint(.white)
                    detail("Loading…")
                }
            } else if let shelfError {
                Text(shelfError)
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let shelf {
                if shelf.isEmpty {
                    detail("Your server doesn’t have any EPUBs yet.")
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(ranked(shelf).prefix(40)) { item in
                            shelfRow(item)
                        }
                    }
                }
            }
        }
    }

    private func shelfRow(_ item: ShelfBook) -> some View {
        let usable = ["epub", "txt"].contains(item.format.lowercased())
        let current = model.text != nil && model.source?.kind == .companion && model.source?.reference == item.id
        // With large text the mark goes under the name, which gets the width.
        let large = typeSize.isAccessibilitySize
        return Button {
            guard !current else { return }
            model.attach(shelf: item)
        } label: {
            HStack(alignment: large ? .top : .center, spacing: 12) {
                BookCover(url: item.hasCover ? session.wishlist?.shelfCoverURL(id: item.id) : nil)
                    .frame(width: 36, height: 54)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: large ? 4 : 2) {
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(large ? nil : 3)
                    Text(usable ? item.displayAuthor : "\(item.displayAuthor) · \(item.format.uppercased())")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(large ? nil : 2)
                    if large {
                        shelfMark(current: current, usable: usable)
                            .padding(.top, 6)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                if !large {
                    Spacer(minLength: 8)
                    shelfMark(current: current, usable: usable)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Not disabled for the one in use: that would grey it out like the
        // ones read along can't use.
        .disabled(!usable)
        .allowsHitTesting(!current)
        .opacity(usable ? 1 : 0.45)
        .accessibilityAddTraits(current ? .isSelected : [])
        .accessibilityHint(current ? "Read along uses this EPUB now"
                           : usable ? "Uses this EPUB for read along"
                           : "Read along can’t use \(item.format.uppercased())")
    }

    /// "Use", or a check on the one read along has now.
    @ViewBuilder
    private func shelfMark(current: Bool, usable: Bool) -> some View {
        if current {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(accent)
                .accessibilityLabel("In use")
        } else if usable {
            Text("Use")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Capsule().fill(Color.white.opacity(0.14)))
        }
    }

    /// EPUBs first, the ones sharing words with this book's title before
    /// the rest, newest first after that.
    private func ranked(_ books: [ShelfBook]) -> [ShelfBook] {
        let wanted = Set(Self.words(model.book.title))
        func score(_ item: ShelfBook) -> Int {
            let usable = ["epub", "txt"].contains(item.format.lowercased()) ? 1_000 : 0
            return usable + Set(Self.words(item.title)).intersection(wanted).count
        }
        return books.sorted { a, b in
            let (sa, sb) = (score(a), score(b))
            return sa != sb ? sa > sb : a.added > b.added
        }
    }

    private static func words(_ text: String) -> [String] {
        let stop: Set<String> = ["the", "a", "an", "of", "and", "in", "on", "to"]
        return text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && !stop.contains($0) }
    }

    private var fileLink: some View {
        Button {
            importing = true
        } label: {
            Label("Have the EPUB already? Choose a File", systemImage: "folder")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
    }

    private func loadShelf() {
        loadingShelf = true
        shelfError = nil
        Task {
            do {
                shelf = try await model.serverBooks()
            } catch {
                shelfError = error.localizedDescription
            }
            loadingShelf = false
        }
    }

    // MARK: Building blocks

    private func detail(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.white.opacity(0.7))
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Two buttons (the first filled, unless told otherwise), side by side
    /// when they fit.
    private func actions(_ primary: (String, () -> Void), _ secondary: (String, () -> Void),
                         filledFirst: Bool = true) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                capsule(primary.0, filled: filledFirst, action: primary.1)
                capsule(secondary.0, filled: false, action: secondary.1)
            }
            VStack(alignment: .leading, spacing: 10) {
                capsule(primary.0, filled: filledFirst, action: primary.1)
                capsule(secondary.0, filled: false, action: secondary.1)
            }
        }
        .padding(.top, 2)
    }

    private func capsule(_ title: String, filled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(filled ? DromeTheme.contrastingInk(on: accent) : .white)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(minHeight: 36)
                .background(Capsule().fill(filled ? accent : Color.white.opacity(0.14)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func card<Content: View>(symbol: String, title: String,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(title).font(.headline)
            } icon: {
                Image(systemName: symbol).foregroundStyle(accent)
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous)
            .fill(Color.white.opacity(0.08)))
    }
}

/// The book page's "Find EPUB" sheet: the text sources for a book that
/// isn't necessarily playing.
struct ReadAlongSourcesSheet: View {
    let book: Audiobook
    let onReadAlong: () -> Void
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var player: AudiobookPlayer

    var body: some View {
        SourcesSheetBody(book: book, session: session, player: player, onReadAlong: onReadAlong)
    }
}

private struct SourcesSheetBody: View {
    @StateObject private var model: ReadAlongModel
    let onReadAlong: () -> Void
    @Environment(\.dismiss) private var dismiss

    init(book: Audiobook, session: AppSession, player: AudiobookPlayer, onReadAlong: @escaping () -> Void) {
        _model = StateObject(wrappedValue: ReadAlongModel(book: book, session: session, player: player))
        self.onReadAlong = onReadAlong
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                ReadAlongTextSources(model: model, onAdded: onReadAlong)
                    .padding(DromeTheme.Space.screen)
            }
            .background(DromeTheme.background)
            .navigationTitle("Read Along")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    DromeSheetCloseButton { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

/// Soft hyphens for words too long for a line of very large type: they
/// break where a dictionary would ("adver-tise-ment,"), not at whatever
/// letter reached the edge. Punctuation around a word stays whole.
@MainActor
enum ReadAlongHyphens {
    private static var cache: [String: String] = [:]

    static func soft(_ word: String, language: String?) -> String {
        guard word.count >= 8 else { return word }
        if let done = cache[word] { return done }
        let locale = Locale(identifier: language ?? Locale.current.identifier) as CFLocale
        guard CFStringIsHyphenationAvailableForLocale(locale),
              let first = word.firstIndex(where: \.isLetter),
              let last = word.lastIndex(where: \.isLetter), first < last else { return word }
        let core = String(word[first...last])
        let string = core as CFString
        let length = CFStringGetLength(string)
        var units = Array(core.utf16)
        var index = length
        // From the end back, so each insert leaves the earlier places be.
        while index > 0 {
            let at = CFStringGetHyphenationLocationBeforeIndex(
                string, index, CFRange(location: 0, length: length), 0, locale, nil)
            guard at != kCFNotFound, at > 0, at < index else { break }
            units.insert(0x00AD, at: at)
            index = at
        }
        let hyphenated = String(word[..<first]) + String(decoding: units, as: UTF16.self)
            + String(word[word.index(after: last)...])
        if cache.count > 2_000 { cache.removeAll() }
        cache[word] = hyphenated
        return hyphenated
    }
}

/// The audiobook player's press: a quick shrink while held.
private struct ReadAlongPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
#endif
