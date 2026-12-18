#if os(iOS) || os(macOS)
import Combine
import Foundation

/// Read-along for one audiobook: the book's text (the EPUB the companion's
/// Find Books keeps beside the audiobook, or a file) and the word timings,
/// found by transcribing
/// the downloaded audio on the phone a few minutes ahead of the narrator
/// while the read-along screen is open. Timings are saved per book, so a
/// stretch is only ever listened to once.
@MainActor
final class ReadAlongModel: ObservableObject {
    enum Phase: Equatable {
        case loading
        /// No text yet: pick where it comes from.
        case needsText
        case gettingText(String)
        /// The on-device speech model is downloading (fraction when known).
        case gettingModel(Double?)
        case ready
        case unavailable(String)
    }

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var text: ReadAlongText? {
        didSet { shorterLines = nil }
    }
    @Published private(set) var source: ReadAlongSource?
    /// Bumped whenever timings change.
    @Published private(set) var revision = 0
    /// Transcribing right now.
    @Published private(set) var isListening = false
    /// The next stretch to line up is in a part that isn't on the phone.
    @Published private(set) var needsAudio = false
    /// What the companion has for this book.
    @Published private(set) var server: ServerState = .unknown
    /// Something worth telling the listener (shown once, then cleared).
    @Published var notice: String?

    /// The book's EPUB on the companion (Find Books files EPUBs beside the
    /// audiobooks; read along takes it from there).
    enum ServerState: Equatable {
        case unknown
        /// No companion, or one without book downloads set up.
        case unavailable(String?)
        case checking
        /// The companion didn't answer (offline, or an error of its own).
        case unreachable(String?)
        /// No EPUB for this book there yet.
        case missing
        /// Only a format read along can't use (PDF, MOBI, AZW3).
        case unusable(format: String)
        /// The EPUB is downloading on the server, or that download failed.
        case downloading(BookDownload)
    }

    let book: Audiobook
    /// The text cut into shorter lines for large type, kept for the last
    /// line length asked for.
    private var shorterLines: (maxWords: Int, text: ReadAlongText)?
    private let session: AppSession
    private let player: AudiobookPlayer
    private let store: ReadAlongStore
    private(set) var sync: ReadAlongSync?
    private var index: ReadAlongIndex?
    private var runner: Task<Void, Never>?
    private var generation = 0
    private var running = false
    private var saveTask: Task<Void, Never>?
    private var failedReads: [String: Int] = [:]
    // The listening run in progress.
    private var follower: ReadAlongFollower?
    private var heardThrough: TimeInterval = 0
    private var runStart: TimeInterval = 0

    /// How far ahead of the narrator timings are kept.
    static let lookahead: TimeInterval = 10 * 60

    init(book: Audiobook, session: AppSession, player: AudiobookPlayer) {
        self.book = book
        self.session = session
        self.player = player
        store = ReadAlongStore(serverKey: session.account.serverKey)
    }

    // MARK: Running

    /// The screen is up: load the text, then keep the timings ahead.
    func start() {
        guard runner == nil else { return }
        generation += 1
        let mine = generation
        running = true
        runner = Task { [weak self] in
            await self?.run()
            if let self, self.generation == mine { self.runner = nil }
        }
    }

    /// The screen went away (or the app to the background).
    func stop() {
        running = false
        generation += 1
        runner?.cancel()
        runner = nil
        saveNow()
    }

    private func restart() {
        stop()
        start()
    }

    private func run() async {
        if text == nil {
            await loadSaved()
            if text == nil { await fetchFromCompanion(automatic: true) }
        }
        guard text != nil, running, !Task.isCancelled else { return }
        guard #available(iOS 26.0, *) else {
            phase = .unavailable("Read-along needs iOS 26 or later — it lines the words up with the iPhone's on-device transcription.")
            return
        }
        await listen()
    }

    private func loadSaved() async {
        phase = .loading
        let store = store, id = book.id
        let saved = await Task.detached(priority: .userInitiated) {
            () -> (ReadAlongText, ReadAlongIndex, ReadAlongSync?, ReadAlongSource?)? in
            guard let text = store.loadText(bookID: id) else { return nil }
            return (text, ReadAlongIndex(text: text), store.loadSync(bookID: id), store.source(bookID: id))
        }.value
        guard let (text, index, sync, source) = saved else {
            phase = .needsText
            return
        }
        self.text = text
        self.index = index
        self.source = source
        self.sync = sync?.textSignature == text.signature ? sync : nil
        revision += 1
    }

    @available(iOS 26.0, *)
    private func listen() async {
        guard let text else { return }
        phase = .gettingModel(nil)
        let locale: Locale
        do {
            locale = try await ReadAlongSpeech.prepare(language: text.language) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, case .gettingModel = self.phase else { return }
                    self.phase = .gettingModel(fraction)
                }
            }
        } catch {
            #if DEBUG && os(iOS)
            // The simulator has no speech model: its screenshots use timings
            // made on a Mac with the same code.
            if ReadAlongUITestFixture.isActive, sync != nil {
                phase = .ready
                return
            }
            #endif
            phase = .unavailable(error.localizedDescription)
            return
        }
        guard running, !Task.isCancelled else { return }
        phase = .ready
        while running, !Task.isCancelled {
            guard let stretch = nextStretch() else {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            await transcribe(stretch, locale: locale)
        }
    }

    private struct Stretch {
        let file: URL
        let part: AudiobookPart
        /// Book time to start listening from.
        let from: TimeInterval
    }

    /// The first stretch within the lookahead that hasn't been listened to,
    /// if its audio is on the phone.
    private func nextStretch() -> Stretch? {
        guard let loaded = player.loaded, loaded.book.id == book.id,
              let text, index != nil else { return nil }
        let signature = ReadAlongStore.audioSignature(
            parts: loaded.parts.map { (id: $0.song.id, duration: $0.duration) })
        if sync == nil || sync?.audioSignature != signature || sync?.textSignature != text.signature {
            sync = ReadAlongSync(textSignature: text.signature, audioSignature: signature)
            revision += 1
        }
        let now = player.livePosition
        let horizon = min(loaded.duration, now + Self.lookahead)
        guard let gap = sync?.firstGap(from: max(0, now - 2), before: horizon) else {
            needsAudio = false
            return nil
        }
        let part = loaded.parts[loaded.locate(gap).part]
        guard let file = session.downloads.localURL(songId: part.song.id) else {
            needsAudio = true
            return nil
        }
        needsAudio = false
        if failedReads[part.song.id, default: 0] >= 2 {
            // Don't retry a file that won't read forever: leave it out.
            sync?.markCovered(.init(start: part.start, end: part.end))
            notice = "Boop couldn't read the audio of “\(part.song.title)”, so it has no read-along."
            revision += 1
            return nil
        }
        return Stretch(file: file, part: part, from: gap)
    }

    @available(iOS 26.0, *)
    private func transcribe(_ stretch: Stretch, locale: Locale) async {
        guard let index else { return }
        let part = stretch.part
        let hintWord = sync?.lastWord(before: stretch.from, within: 45)
        follower = ReadAlongFollower(aligner: ReadAlongAligner(index: index),
                                     hint: hintWord.map { index.keyPosition(ofWord: $0 + 1) })
        runStart = stretch.from
        heardThrough = stretch.from
        isListening = true
        defer {
            isListening = false
            follower = nil
        }
        do {
            try await ReadAlongSpeech.transcribe(
                file: stretch.file,
                from: stretch.from - part.start,
                to: part.duration,
                locale: locale,
                offset: part.start
            ) { [weak self] words, heard in
                guard let self else { return false }
                return await self.absorb(words, heard: heard)
            }
            failedReads[part.song.id] = nil
        } catch is CancellationError {
        } catch {
            DromeDiagnostics.log("read-along transcription failed: \(error.localizedDescription)")
            failedReads[part.song.id, default: 0] += 1
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
        scheduleSave()
    }

    /// A batch of heard words: line them up, and say whether to keep going.
    private func absorb(_ words: [SpokenWord], heard: TimeInterval) -> Bool {
        guard running, var follower, sync != nil else { return false }
        let step = follower.add(words, heardFrom: heardThrough, through: heard)
        self.follower = follower
        heardThrough = max(heardThrough, heard)
        sync?.merge(step.anchors, heard: step.span)
        revision += 1
        scheduleSave()
        guard let loaded = player.loaded, loaded.book.id == book.id else { return false }
        let now = player.livePosition
        // Far enough ahead for now; the loop picks up again as the narrator nears.
        if heard > now + Self.lookahead + 60 { return false }
        // The listener jumped somewhere with no timings that this run won't
        // reach soon (back before it, or well past it): start over there.
        let lost = !(sync?.isCovered(now) ?? false)
        if lost, now < runStart - 5 || now > heard + 120 { return false }
        return true
    }

    // MARK: Saving

    private func scheduleSave() {
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    private func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        guard let sync else { return }
        let store = store, id = book.id
        Task.detached(priority: .utility) {
            try? store.saveSync(sync, bookID: id)
        }
    }

    // MARK: Getting the text

    /// The EPUB the companion keeps beside this audiobook, if it has one;
    /// otherwise notes what it has (a download on the way, another format).
    /// `quiet` is the background check while the sources are on screen: it
    /// leaves the screen alone unless the EPUB has landed.
    private func fetchFromCompanion(automatic: Bool, quiet: Bool = false) async {
        guard let client = session.wishlist else {
            server = .unavailable(nil)
            if text == nil { phase = .needsText }
            return
        }
        if !quiet { server = .checking }
        let lookup: DromeWishlistClient.ShelfLookup
        do {
            lookup = try await client.shelfLookup(title: book.title, author: book.author ?? "")
        } catch {
            if text == nil { phase = .needsText }
            // Put away mid-look: it simply runs again next time.
            guard !Self.isCancellation(error) else { return }
            if case DromeWishlistClient.WishlistError.server(let message) = error {
                server = message.contains("DROME_BOOKS_DIR")
                    ? .unavailable("Book downloads aren’t set up on your companion server yet.")
                    : .unreachable(message)
            } else if !quiet || server == .checking {
                server = .unreachable(nil)
            }
            return
        }
        guard let shelf = lookup.book else {
            server = lookup.pending.map { .downloading($0) } ?? .missing
            if text == nil { phase = .needsText }
            return
        }
        // One that wouldn't read isn't fetched again and again by the watcher.
        if automatic, brokenShelfBooks.contains(shelf.id) {
            server = .missing
            if text == nil { phase = .needsText }
            return
        }
        do {
            try await install(shelf: shelf, client: client)
        } catch {
            if text == nil { phase = .needsText }
            guard !Self.isCancellation(error) else { return }
            brokenShelfBooks.insert(shelf.id)
            server = .missing
            notice = "Couldn’t use the EPUB on your server: \(error.localizedDescription)"
        }
    }

    /// Shelf EPUBs that failed to download or read.
    private var brokenShelfBooks: Set<String> = []

    private static func isCancellation(_ error: Error) -> Bool {
        Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    /// Downloads a shelf EPUB and makes it this book's text.
    private func install(shelf: ShelfBook, client: DromeWishlistClient) async throws {
        let format = shelf.format.lowercased()
        guard format == "epub" || format == "txt" else {
            server = .unusable(format: format)
            if text == nil { phase = .needsText }
            return
        }
        phase = .gettingText("Getting the EPUB from your server…")
        let file = try await client.downloadShelfFile(shelf)
        let data = try Data(contentsOf: file)
        try? FileManager.default.removeItem(at: file)
        try await install(data, fileExtension: format, source: ReadAlongSource(
            kind: .companion, reference: shelf.id, title: shelf.title, added: Date()))
        server = .unknown
    }

    private func install(_ data: Data, fileExtension: String, source: ReadAlongSource) async throws {
        phase = .gettingText("Reading the book…")
        let store = store, id = book.id, title = book.title
        let (text, index) = try await Task.detached(priority: .userInitiated) {
            () throws -> (ReadAlongText, ReadAlongIndex) in
            let text = try ReadAlongStore.makeText(from: data, fileExtension: fileExtension, title: title)
            guard text.words.count >= 30 else { throw EpubReader.Failure.noText }
            try store.saveText(text, source: source, original: data,
                               fileExtension: fileExtension, bookID: id)
            return (text, ReadAlongIndex(text: text))
        }.value
        self.text = text
        self.index = index
        self.source = source
        sync = nil
        failedReads = [:]
        notice = nil
        revision += 1
        // On the read-along screen the run starts over and moves on from
        // here; elsewhere (the book page) the text is simply ready.
        phase = running ? .loading : .ready
    }

    /// Checks the companion again (after finding the book there, say).
    func checkCompanion() {
        Task {
            await fetchFromCompanion(automatic: false)
            if text != nil, running { restart() }
        }
    }

    /// The background look while the text sources are on screen, so an EPUB
    /// that finishes downloading on the server turns into read along by
    /// itself.
    func watchServer() async {
        var first = true
        while !Task.isCancelled, text == nil {
            let busy: Bool
            if case .gettingText = phase { busy = true } else { busy = false }
            let unavailable: Bool
            if case .unavailable = server { unavailable = true } else { unavailable = false }
            // The first look is the screen's own (unless nobody has asked
            // yet); after that, quiet ones.
            if !busy, !unavailable, session.wishlist != nil, server == .unknown || !first {
                await fetchFromCompanion(automatic: true, quiet: server != .unknown)
                if text != nil {
                    if running { restart() }
                    return
                }
            }
            first = false
            // Often while the EPUB is downloading there, now and then otherwise.
            let downloading: Bool
            if case .downloading(let job) = server, job.isActive { downloading = true } else { downloading = false }
            try? await Task.sleep(nanoseconds: (downloading ? 4 : 15) * 1_000_000_000)
        }
    }

    /// Sends a failed EPUB download back to the server's queue.
    func retryServerDownload(_ job: BookDownload) {
        guard let client = session.wishlist else { return }
        Task {
            do {
                server = .downloading(try await client.retryBookDownload(id: job.id))
            } catch {
                notice = error.localizedDescription
            }
        }
    }

    /// Every EPUB on the companion, for picking this book's by hand (when
    /// its title there doesn't match the audiobook's).
    func serverBooks() async throws -> [ShelfBook] {
        guard let client = session.wishlist else { return [] }
        return try await client.bookShelf()
    }

    func attach(shelf item: ShelfBook) {
        guard let client = session.wishlist else { return }
        Task {
            do {
                try await install(shelf: item, client: client)
                if text != nil, running { restart() }
            } catch {
                notice = "Couldn’t get that EPUB: \(error.localizedDescription)"
                phase = text == nil ? .needsText : .ready
            }
        }
    }

    /// An EPUB or text file picked in Files.
    func attach(fileAt url: URL) {
        Task {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                phase = .gettingText("Reading the book…")
                let data = try Data(contentsOf: url)
                try await install(data, fileExtension: url.pathExtension, source: ReadAlongSource(
                    kind: .file, reference: url.lastPathComponent,
                    title: url.deletingPathExtension().lastPathComponent, added: Date()))
                if running { restart() }
            } catch {
                notice = error.localizedDescription
                phase = text == nil ? .needsText : .ready
            }
        }
    }

    /// Throws the timings away and lines the book up again.
    func startOver() {
        stop()
        sync = nil
        failedReads = [:]
        store.removeSync(bookID: book.id)
        revision += 1
        start()
    }

    /// Forgets the text (and its timings).
    func removeText() {
        stop()
        store.remove(bookID: book.id)
        text = nil
        index = nil
        sync = nil
        source = nil
        revision += 1
        // What the server had may be long out of date: look again first
        // thing, rather than show it until the next quiet check.
        server = .unknown
        phase = .needsText
    }

    // MARK: Reading the timings

    func position(at time: TimeInterval) -> ReadAlongSync.Position? {
        sync?.position(at: time)
    }

    func isHeard(_ time: TimeInterval) -> Bool {
        sync?.isCovered(time) ?? false
    }

    /// The text with no line over `maxWords` (the text itself when that's
    /// no shorter than its lines already are).
    func lines(maxWords: Int) -> ReadAlongText? {
        guard let text else { return nil }
        guard maxWords < ReadAlongText.maxLineWords else { return text }
        if let shorterLines, shorterLines.maxWords == maxWords { return shorterLines.text }
        let relined = text.relined(maxWords: maxWords)
        shorterLines = (maxWords, relined)
        return relined
    }

    /// When a line of `lines` (the text, by default) starts: its first word
    /// with a time.
    func startTime(ofLine line: Int, in lines: ReadAlongText? = nil) -> TimeInterval? {
        guard let text = lines ?? text, let sync, text.lineStarts.indices.contains(line) else { return nil }
        for word in text.wordRange(ofLine: line) {
            if let time = sync.time(ofWord: word) { return time }
        }
        return nil
    }

    /// The next line the narrator reaches after `time`, if it's coming up soon.
    func upcomingLine(after time: TimeInterval, within window: TimeInterval,
                      in lines: ReadAlongText? = nil) -> Int? {
        guard let text = lines ?? text, let next = sync?.nextStart(after: time),
              next.start - time <= window else { return nil }
        return text.line(containing: next.word)
    }

    /// The last line read before `time`.
    func previousLine(before time: TimeInterval, in lines: ReadAlongText? = nil) -> Int? {
        guard let text = lines ?? text, let word = sync?.lastWord(before: time, within: .infinity) else { return nil }
        return text.line(containing: word)
    }

    /// Seconds already lined up from `time` to the lookahead.
    func readyAhead(from time: TimeInterval) -> TimeInterval {
        sync?.coveredSeconds(from: time, to: time + Self.lookahead) ?? 0
    }

    /// The book's parts, the one at `time` first: what "Download" should
    /// fetch to get read-along going soonest.
    func partsToDownload(from time: TimeInterval) -> [Song] {
        guard let loaded = player.loaded, loaded.book.id == book.id else { return [] }
        let current = loaded.locate(time).part
        let songs = loaded.parts.map(\.song)
        return Array(songs[current...] + songs[..<current])
    }
}
#endif
