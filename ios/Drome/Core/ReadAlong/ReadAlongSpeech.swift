#if canImport(Speech) && (os(iOS) || os(macOS))
import AVFoundation
import Foundation
import Speech

/// On-device transcription for read-along (iOS 26's SpeechAnalyzer): reads an
/// audio file from a point, and hands back every word with its time, in
/// batches, as the model settles on them. Nothing leaves the phone.
@available(iOS 26.0, macOS 26.0, *)
enum ReadAlongSpeech {
    enum Failure: Error, LocalizedError {
        case unsupportedLanguage(String)
        case modelUnavailable
        case unreadableAudio

        var errorDescription: String? {
            switch self {
            case .unsupportedLanguage(let language):
                return "On-device transcription doesn't support this book's language (\(language)) yet."
            case .modelUnavailable:
                return "The speech model for this language isn't available on this iPhone yet."
            case .unreadableAudio:
                return "Boop couldn't read this part's audio."
            }
        }
    }

    /// The transcription locale for a book language ("en", "en-GB"…), with
    /// its model downloaded and installed. `progress` reports the download.
    static func prepare(language: String?,
                        progress: (@Sendable (Double) -> Void)? = nil) async throws -> Locale {
        let wanted = language.map { Locale(identifier: $0) } ?? Locale.current
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wanted) else {
            throw Failure.unsupportedLanguage(language ?? wanted.identifier)
        }
        let module = makeTranscriber(locale: locale)
        // Reserving the locale is what lets this app use the model; one the
        // system already has turns "installed" right away.
        try await reserve(locale)
        if await AssetInventory.status(forModules: [module]) != .installed {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                let watcher = progress.map { report in
                    request.progress.observe(\.fractionCompleted, options: [.new]) { item, _ in
                        report(item.fractionCompleted)
                    }
                }
                defer { watcher?.invalidate() }
                try await request.downloadAndInstall()
            }
        }
        guard await AssetInventory.status(forModules: [module]) >= .installed else {
            throw Failure.modelUnavailable
        }
        return locale
    }

    /// Transcribes `file` from `start` to `end` (seconds into the file).
    /// Word times come back shifted by `offset`, i.e. on the book timeline.
    /// `deliver` gets each batch plus how far (book time) the model has
    /// finished listening; return false to stop early.
    static func transcribe(
        file url: URL,
        from start: TimeInterval,
        to end: TimeInterval,
        locale: Locale,
        offset: TimeInterval,
        batchWords: Int = 120,
        deliver: @escaping @Sendable (_ words: [SpokenWord], _ heardThrough: TimeInterval) async -> Bool
    ) async throws {
        let audio: AVAudioFile
        do {
            audio = try AVAudioFile(forReading: url)
        } catch {
            throw Failure.unreadableAudio
        }
        let module = makeTranscriber(locale: locale)
        guard let target = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [module], considering: audio.processingFormat) else {
            throw Failure.modelUnavailable
        }
        let analyzer = SpeechAnalyzer(
            modules: [module],
            options: SpeechAnalyzer.Options(priority: .utility, modelRetention: .lingering))
        let (inputs, feed) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let progress = Progress()
        try await analyzer.prepareToAnalyze(in: target)
        try await analyzer.start(inputSequence: inputs)

        // Results: words with times, handed over in batches.
        let collector = Task { () throws -> Void in
            var batch: [SpokenWord] = []
            var heard = start
            for try await result in module.results {
                // Times count from the first buffer fed, i.e. from `start`.
                heard = max(heard, start + result.resultsFinalizationTime.seconds)
                batch.append(contentsOf: words(in: result.text, offset: offset + start))
                progress.heardThrough = heard
                if batch.count >= batchWords {
                    let keepGoing = await deliver(batch, heard + offset)
                    batch.removeAll(keepingCapacity: true)
                    if !keepGoing {
                        progress.stopped = true
                        return
                    }
                }
            }
            // A run that got through all its audio has heard every bit of
            // it, words or not (music and silence have none). One that was
            // stopped or failed says nothing more.
            guard progress.fedAll, !progress.stopped else { return }
            _ = await deliver(batch, max(heard, end) + offset)
        }

        // Audio: read, resample to what the model wants, and feed it, never
        // more than a minute ahead of what it has finished. The model says
        // nothing through music or silence and waits for more audio there,
        // so when it goes quiet it's asked to settle what it has.
        do {
            try await feedAudio(audio, from: start, to: end, target: target,
                                feed: feed, progress: progress) {
                // Through what it has received: an explicit time at the very
                // end of the audio never returns (even when cancelled).
                try await analyzer.finalize(through: nil)
            }
            if !progress.stopped { progress.fedAll = true }
            feed.finish()
            if progress.stopped {
                await analyzer.cancelAndFinishNow()
            } else {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            }
        } catch {
            feed.finish()
            await analyzer.cancelAndFinishNow()
            collector.cancel()
            throw error
        }
        try await collector.value
    }

    // MARK: Pieces

    /// Apps get a handful of reserved locales; drop the oldest other one
    /// when they're all taken.
    private static func reserve(_ locale: Locale) async throws {
        let reserved = await AssetInventory.reservedLocales
        if reserved.contains(where: { $0.identifier == locale.identifier }) { return }
        if reserved.count >= AssetInventory.maximumReservedLocales,
           let oldest = reserved.first(where: { $0.identifier != locale.identifier }) {
            await AssetInventory.release(reservedLocale: oldest)
        }
        try await AssetInventory.reserve(locale: locale)
    }

    private static func makeTranscriber(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale,
                          transcriptionOptions: [],
                          reportingOptions: [],
                          attributeOptions: [.audioTimeRange])
    }

    /// Shared between the feeding loop and the result reader.
    private final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var _heard: TimeInterval = 0
        private var _stopped = false
        private var _fedAll = false

        /// How far the model has finished (only ever moves forward).
        var heardThrough: TimeInterval {
            get { lock.lock(); defer { lock.unlock() }; return _heard }
            set { lock.lock(); _heard = max(_heard, newValue); lock.unlock() }
        }

        var stopped: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _stopped }
            set { lock.lock(); _stopped = newValue; lock.unlock() }
        }

        /// All the audio asked for went in.
        var fedAll: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _fedAll }
            set { lock.lock(); _fedAll = newValue; lock.unlock() }
        }
    }

    private static func feedAudio(
        _ audio: AVAudioFile,
        from start: TimeInterval,
        to end: TimeInterval,
        target: AVAudioFormat,
        feed: AsyncStream<AnalyzerInput>.Continuation,
        progress: Progress,
        settle: () async throws -> Void
    ) async throws {
        let source = audio.processingFormat
        guard let converter = AVAudioConverter(from: source, to: target) else {
            throw Failure.unreadableAudio
        }
        let rate = source.sampleRate
        let firstFrame = AVAudioFramePosition(max(0, start) * rate)
        let lastFrame = min(audio.length, AVAudioFramePosition(end * rate))
        guard firstFrame < lastFrame else { return }
        audio.framePosition = firstFrame
        progress.heardThrough = start
        let chunk: AVAudioFrameCount = 16_384
        guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: chunk) else {
            throw Failure.unreadableAudio
        }
        var produced: AVAudioFramePosition = 0
        var finished = false
        var lastHeard = progress.heardThrough
        var quietSince = Date()
        while !finished {
            try Task.checkCancellation()
            if progress.stopped { return }
            let fedThrough = start + Double(produced) / target.sampleRate
            let heard = progress.heardThrough
            if heard != lastHeard {
                lastHeard = heard
                quietSince = Date()
            }
            if fedThrough - heard > 60 {
                if Date().timeIntervalSince(quietSince) < 1.5 {
                    try await Task.sleep(nanoseconds: 50_000_000)
                    continue
                }
                // A minute in hand and nothing back: music or silence, which
                // the model sits on until told to settle it.
                try await settle()
                progress.heardThrough = fedThrough
                continue
            }
            let remaining = lastFrame - audio.framePosition
            if remaining <= 0 {
                finished = true
            } else {
                input.frameLength = 0
                try audio.read(into: input, frameCount: AVAudioFrameCount(min(Int64(chunk), remaining)))
                if input.frameLength == 0 { finished = true }
            }
            guard let output = convert(finished ? nil : input, with: converter, to: target) else { continue }
            if output.frameLength > 0 {
                // No explicit start times: given them, the analyzer sat on
                // the audio without answering. Results count from `start`.
                feed.yield(AnalyzerInput(buffer: output))
                produced += AVAudioFramePosition(output.frameLength)
            }
        }
    }

    /// One block of input through the resampler (nil flushes what it holds).
    private static func convert(_ buffer: AVAudioPCMBuffer?, with converter: AVAudioConverter,
                                to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let inputFrames = Double(buffer?.frameLength ?? 0)
        let ratio = format.sampleRate / converter.inputFormat.sampleRate
        let capacity = AVAudioFrameCount(inputFrames * ratio + 2_048)
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var handedOver = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            guard let buffer, !handedOver else {
                state.pointee = buffer == nil ? .endOfStream : .noDataNow
                return nil
            }
            handedOver = true
            state.pointee = .haveData
            return buffer
        }
        if status == .error { return nil }
        return output
    }

    /// Words of one result with their times. A run usually holds one word;
    /// when it holds several, they share its time by length.
    static func words(in text: AttributedString, offset: TimeInterval) -> [SpokenWord] {
        var words: [SpokenWord] = []
        for run in text.runs {
            guard let range = run.audioTimeRange else { continue }
            let start = range.start.seconds
            let duration = range.duration.seconds
            guard start.isFinite, duration.isFinite else { continue }
            let pieces = String(text[run.range].characters)
                .split(whereSeparator: \.isWhitespace)
                .map(String.init)
            guard !pieces.isEmpty else { continue }
            let letters = Double(pieces.reduce(0) { $0 + max(1, $1.count) })
            var cursor = start
            for piece in pieces {
                let share = duration * Double(max(1, piece.count)) / letters
                words.append(SpokenWord(text: piece, start: cursor + offset,
                                        end: cursor + share + offset))
                cursor += share
            }
        }
        return words
    }
}
#endif
