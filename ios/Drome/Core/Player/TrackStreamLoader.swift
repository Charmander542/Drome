import AVFoundation
import Foundation

#if !os(tvOS)

/// One song as the track loader fetches it.
struct TrackSource {
    let songID: String
    /// `raw` (the original file) or `mp3-<kbps>` (a server transcode).
    let variant: String
    let remoteURL: URL
    let durationSeconds: Double?
    /// Library suffix (`flac`, `mp3`, `m4a`…): a hint until the first bytes arrive.
    let suffixHint: String?

    var isTranscode: Bool { variant != TrackStreamLoader.rawVariant }
    var key: String { TrackStreamLoader.cacheKey(songID: songID, variant: variant) }

    /// kbps of a transcode variant (`mp3-192` → 192).
    var transcodeKbps: Int? {
        guard isTranscode, let dash = variant.lastIndex(of: "-") else { return nil }
        return Int(variant[variant.index(after: dash)...])
    }
}

/// What the loader knows about one song right now (safe to read on main).
struct TrackLoadStatus {
    var downloadedBytes: Int64 = 0
    var totalBytes: Int64?
    var totalIsExact = false
    var isComplete = false
    var isDownloading = false
    var attempt = 0
    /// AVPlayer is waiting on bytes the downloader hasn't received yet.
    var starvedSince: Date?
    var lastError: String?
    var failed = false
    var bytesPerSecond: Double?
}

/// Local-first playback source, the way Spotify behaves: AVPlayer never
/// talks to the server. Every streamed song reaches AVPlayer as
/// `drome-track://…`, answered by this resource loader from a file that our
/// own downloader fills. The downloader
///   - notices a dead or stuck connection within seconds and reconnects with
///     backoff, resuming where it stopped (byte ranges for originals; for a
///     live transcode, a re-request that overwrites what we already have),
///   - keeps finished songs on disk (LRU), so replays, seeks and the next
///     song start instantly and survive a dead network, and
///   - fetches the next songs ahead so track changes never wait.
///
/// Serving cached audio through `AVAssetResourceLoader` with sniffed content
/// types is adapted from Aura's `AudioCacheManager` (GPL-3.0) — see NOTICE.
/// The progressive downloader, range bookkeeping and retry policy are Drome's.
final class TrackStreamLoader: NSObject, @unchecked Sendable {
    static let scheme = "drome-track"
    static let rawVariant = "raw"

    /// No byte for this long fails the request (then we reconnect).
    private static let idleTimeout: TimeInterval = 15
    /// Starving AVPlayer and the connection has gone this quiet: reconnect now.
    private static let starvedStaleSeconds: TimeInterval = 5
    /// Same, before the first byte (the server may still be starting a transcode).
    private static let firstByteStaleSeconds: TimeInterval = 10
    private static let maxConcurrentDownloads = 2
    private static let maxCacheBytes: Int64 = 1_500_000_000
    private static let readChunk = 256 * 1024
    private static let maxBytesPerPass: Int64 = 2 * 1024 * 1024

    private typealias ByteRanges = TrackLoaderMath.ByteRanges

    private enum CancelReason {
        /// Not wanted right now (skipped / something more urgent). Keep the bytes.
        case deprioritized
        /// Restart at a better offset (seek ahead / ran into saved bytes).
        case redirect
        /// Starving and silent: reconnect immediately.
        case stale
        /// Error status or an error document instead of audio.
        case badResponse
    }

    private final class Entry {
        let key: String
        var source: TrackSource
        let fileURL: URL
        var ranges = ByteRanges()
        /// Size the server stated: exact for originals / cached transcodes,
        /// an estimate for a transcode still being encoded.
        var declaredLength: Int64?
        var lengthIsExact = false
        /// Set once every byte is on disk.
        var completeLength: Int64?
        var uti: String?
        var contentTypeHeader: String?
        /// The server honoured a byte range for this resource.
        var rangeCapable = false

        var task: URLSessionDataTask?
        var taskRequestedOffset: Int64 = 0
        var taskOffset: Int64 = 0
        var taskStartedAt = Date.distantPast
        var taskBytes: Int64 = 0
        var cancelReason: CancelReason?
        var attempt = 0
        var retryItem: DispatchWorkItem?
        var lastRetryNudge = Date.distantPast
        var lastByteAt = Date.distantPast
        var lastError: String?
        var badResponses = 0
        var failure: String?
        /// Live transcode ended short at this length once already.
        var lastShortEnd: Int64?

        var pending: [AVAssetResourceLoadingRequest] = []
        /// Lowest byte a pending request is blocked on.
        var blockedOffset: Int64?
        /// A pending request is waiting on the response headers / first bytes.
        var awaitingInfo = false
        var readCursor: Int64 = 0
        var starvedSince: Date?
        var writer: FileHandle?
        var reader: FileHandle?
        var bytesPerSecond: Double?
        var lastPublishedBytes: Int64 = 0

        init(key: String, source: TrackSource, fileURL: URL) {
            self.key = key
            self.source = source
            self.fileURL = fileURL
        }

        var isComplete: Bool { completeLength != nil }
    }

    /// Per AVURLAsset: the length/type we told AVPlayer (fixed for its life).
    private struct AssetInfo {
        let key: String
        var reportedLength: Int64?
        var uti: String?
    }

    private struct DiskRecord: Codable {
        var key: String
        var songID: String
        var variant: String
        var length: Int64
        var uti: String?
        var lastUsed: Date
    }

    private let queue = DispatchQueue(label: "com.drome.track-loader", qos: .userInitiated)
    private let delegateQueue = OperationQueue()
    private var session: URLSession!
    private let trust: ServerTrustDelegate?
    private let headers: [String: String]
    private let directory: URL

    // Queue-confined.
    private var entries: [String: Entry] = [:]
    private var taskEntries: [Int: Entry] = [:]
    private var assets: [Int: AssetInfo] = [:]
    private var disk: [String: DiskRecord] = [:]
    private var currentKey: String?
    private var upcomingKeys: [String] = []
    private var watchdog: DispatchSourceTimer?
    private var isShutDown = false
    private var throughputEWMA: Double?

    // Read from the main thread.
    private let lock = NSLock()
    private var lockedNextAssetID = 0
    private var lockedCompleteKeys: Set<String> = []
    private var lockedStatus: [String: TrackLoadStatus] = [:]
    private var lockedEstimatedAssets: Set<Int> = []
    private var lockedUsable = true
    private var lockedCacheBytes: Int64 = 0
    private var lockedThroughput: Double?
    private var lockedOnCompleted: ((String) -> Void)?

    init(client: SubsonicClient) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        directory = caches.appendingPathComponent("DromeTrackCache", isDirectory: true)
        headers = client.account.customHeaders
        // Same trust rule as SubsonicClient: self-signed only for our own host.
        let host = (client.account.homeURL ?? client.account.serverURL).host
        trust = client.account.allowSelfSigned ? ServerTrustDelegate(trustedHost: host) : nil
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.underlyingQueue = queue
        super.init()

        let config = URLSessionConfiguration.default
        // Idle timeout: a connection that stops sending fails fast and we resume.
        config.timeoutIntervalForRequest = Self.idleTimeout
        config.timeoutIntervalForResource = 60 * 60
        config.httpMaximumConnectionsPerHost = 4
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.waitsForConnectivity = false
        config.networkServiceType = .avStreaming
        session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)

        queue.async { [self] in
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            loadDiskIndex()
            purgeLegacyCaches(in: caches)
            evictIfNeeded()
        }
    }

    // MARK: - Main-thread API

    static func cacheKey(songID: String, variant: String) -> String {
        "\(TrackLoaderMath.safeComponent(songID))_\(variant)"
    }

    static func isLoaderURL(_ url: URL?) -> Bool {
        url?.scheme == scheme
    }

    /// Cache key of a `drome-track://` URL.
    static func key(fromAssetURL url: URL?) -> String? {
        guard let url, url.scheme == scheme else { return nil }
        let name = url.deletingPathExtension().lastPathComponent
        return name.isEmpty ? nil : name
    }

    private static func assetID(fromAssetURL url: URL?) -> Int? {
        guard let url, url.scheme == scheme,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { return nil }
        return items.first { $0.name == "a" }?.value.flatMap(Int.init)
    }

    /// Variant of the cache key (`…_mp3-192` → `mp3-192`).
    static func variant(fromKey key: String) -> String? {
        guard let underscore = key.lastIndex(of: "_") else { return nil }
        return String(key[key.index(after: underscore)...])
    }

    /// Main-thread callback when a song's file is complete (cache key).
    var onCompleted: ((String) -> Void)? {
        get { lock.withLock { lockedOnCompleted } }
        set { lock.withLock { lockedOnCompleted = newValue } }
    }

    /// False after a disk error: the engine falls back to direct streaming.
    var isUsable: Bool { lock.withLock { lockedUsable } }

    /// Recent download speed across songs (bytes/s).
    var recentBytesPerSecond: Double? { lock.withLock { lockedThroughput } }

    /// A fresh AVURLAsset reading `source` through the loader.
    func makeAsset(for source: TrackSource) -> AVURLAsset {
        let assetID = lock.withLock { () -> Int in
            lockedNextAssetID += 1
            return lockedNextAssetID
        }
        var parts = URLComponents()
        parts.scheme = Self.scheme
        parts.host = "track"
        parts.path = "/\(source.key).\(Self.fileExtension(for: source))"
        parts.queryItems = [URLQueryItem(name: "a", value: String(assetID))]
        let url = parts.url ?? URL(string: "\(Self.scheme)://track/\(source.key)?a=\(assetID)")!
        // Registered before the asset exists, so it precedes every loading
        // request for it on the serial queue.
        queue.async { [self] in register(source, assetID: assetID) }
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: false,
        ])
        asset.resourceLoader.setDelegate(self, queue: queue)
        asset.resourceLoader.preloadsEligibleContentKeys = false
        return asset
    }

    func isComplete(key: String) -> Bool {
        lock.withLock { lockedCompleteKeys.contains(key) }
    }

    /// Finished variants saved for a song, best first (`raw`, then the
    /// highest MP3 bitrate).
    func completeVariants(songID: String) -> [String] {
        let prefix = Self.cacheKey(songID: songID, variant: "")
        let keys = lock.withLock { lockedCompleteKeys.filter { $0.hasPrefix(prefix) } }
        return keys.compactMap { Self.variant(fromKey: $0) }.sorted { a, b in
            if a == Self.rawVariant { return true }
            if b == Self.rawVariant { return false }
            return Self.kbps(ofVariant: a) > Self.kbps(ofVariant: b)
        }
    }

    func status(key: String) -> TrackLoadStatus? {
        lock.withLock { lockedStatus[key] }
    }

    /// The length AVPlayer got for this asset was a transcode estimate, so
    /// its `duration` is off — use the library duration instead.
    func assetUsesEstimatedLength(_ url: URL?) -> Bool {
        guard let id = Self.assetID(fromAssetURL: url) else { return false }
        return lock.withLock { lockedEstimatedAssets.contains(id) }
    }

    /// What's playing and what's next: the playing song downloads first,
    /// then the upcoming ones one at a time.
    func setTargets(current: TrackSource?, upcoming: [TrackSource]) {
        queue.async { [self] in
            guard !isShutDown else { return }
            currentKey = current?.key
            if let current { _ = entry(for: current) }
            upcomingKeys = upcoming.map(\.key)
            for source in upcoming { _ = entry(for: source) }
            schedule()
        }
    }

    /// Network came back / user pressed play: reconnect waiting downloads now.
    func retryNow(reason: String) {
        queue.async { [self] in retryNowOnQueue(reason: reason) }
    }

    /// The cached file failed to decode: throw it away and fetch it again.
    func invalidate(key: String) {
        lock.withLock { _ = lockedCompleteKeys.remove(key) }
        queue.async { [self] in
            DromeDiagnostics.logNetwork("trackLoader invalidate \(key)")
            if let entry = entries[key] {
                reset(entry, reason: "invalidated")
            } else {
                removeFiles(key: key)
            }
            disk[key] = nil
            publishCacheSize()
            schedule()
        }
    }

    func shutdown() {
        queue.async { [self] in
            isShutDown = true
            watchdog?.cancel()
            watchdog = nil
            for entry in entries.values {
                entry.retryItem?.cancel()
                entry.retryItem = nil
                closeHandles(entry)
            }
            session.invalidateAndCancel()
        }
    }

    /// Lines for the copy-paste playback report.
    func diagnosticLines(keys: [String]) -> [String] {
        let (statuses, cacheBytes, rate, usable) = lock.withLock {
            (lockedStatus, lockedCacheBytes, lockedThroughput, lockedUsable)
        }
        var lines = [
            "  trackLoader usable=\(usable) cache=\(cacheBytes / 1_048_576)MB rate=\(rate.map { "\(Int($0 / 1024))KB/s" } ?? "?")",
        ]
        for key in keys {
            guard let s = statuses[key] else {
                lines.append("  load \(key) unknown")
                continue
            }
            let total = s.totalBytes.map { String(format: "%.2f", Double($0) / 1_048_576) } ?? "?"
            let have = String(format: "%.2f", Double(s.downloadedBytes) / 1_048_576)
            let starved = s.starvedSince.map { String(format: "%.1fs", Date().timeIntervalSince($0)) } ?? "no"
            lines.append(
                "  load \(key) \(have)/\(total)MB exact=\(s.totalIsExact) complete=\(s.isComplete) "
                    + "downloading=\(s.isDownloading) attempt=\(s.attempt) starved=\(starved) "
                    + "failed=\(s.failed) err=\(s.lastError ?? "nil")")
        }
        return lines
    }

    // MARK: - Registration / entries (queue)

    private func register(_ source: TrackSource, assetID: Int) {
        guard !isShutDown else { return }
        let entry = entry(for: source)
        assets[assetID] = AssetInfo(key: source.key)
        if entry.failure != nil {
            // A new attempt to play it: try the server again.
            entry.failure = nil
            entry.badResponses = 0
            entry.attempt = 0
        }
        if var record = disk[source.key] {
            record.lastUsed = Date()
            disk[source.key] = record
            try? FileManager.default.setAttributes(
                [.modificationDate: record.lastUsed], ofItemAtPath: entry.fileURL.path)
        }
        publish(entry, force: true)
    }

    private func entry(for source: TrackSource) -> Entry {
        if let existing = entries[source.key] {
            let old = existing.source.remoteURL
            let moved = old.host != source.remoteURL.host || old.port != source.remoteURL.port
            existing.source = source
            if moved, existing.task != nil {
                // Home ↔ away: the old address may be unreachable now.
                DromeDiagnostics.logNetwork("trackLoader \(existing.key) server address changed → reconnect")
                cancelTask(existing, reason: .redirect)
            }
            return existing
        }
        let entry = Entry(key: source.key, source: source, fileURL: audioURL(key: source.key))
        if let record = disk[source.key], fileSize(entry.fileURL) == record.length {
            entry.completeLength = record.length
            entry.declaredLength = record.length
            entry.lengthIsExact = true
            entry.rangeCapable = true
            entry.uti = record.uti
            entry.ranges.insert(0..<record.length)
        } else if disk[source.key] != nil {
            disk[source.key] = nil
            removeFiles(key: source.key)
            lock.withLock { _ = lockedCompleteKeys.remove(source.key) }
        }
        entries[source.key] = entry
        publish(entry, force: true)
        return entry
    }

    private func reset(_ entry: Entry, reason: String) {
        detachTask(entry, cancel: true)
        entry.retryItem?.cancel()
        entry.retryItem = nil
        closeHandles(entry)
        removeFiles(key: entry.key)
        // Its file is gone: stop telling the engine it's saved.
        disk[entry.key] = nil
        lock.withLock { _ = lockedCompleteKeys.remove(entry.key) }
        entry.ranges = ByteRanges()
        entry.completeLength = nil
        entry.declaredLength = nil
        entry.lengthIsExact = false
        entry.uti = nil
        entry.lastShortEnd = nil
        entry.attempt = 0
        // Whatever AVPlayer asked of the old bytes can't be honoured now.
        let stale = entry.pending
        entry.pending.removeAll()
        for request in stale where !request.isFinished && !request.isCancelled {
            request.finishLoading(with: Self.error("song data reset (\(reason))"))
        }
        entry.starvedSince = nil
        entry.blockedOffset = nil
        publish(entry, force: true)
    }

    // MARK: - Scheduling (queue)

    /// Pick what to download: whatever AVPlayer is waiting on, then the
    /// playing song, then — once those are saved — the next song.
    private func schedule() {
        guard !isShutDown else { return }
        var chosen: [Entry] = []
        func want(_ entry: Entry?) {
            guard let entry, !entry.isComplete, entry.failure == nil,
                  !chosen.contains(where: { $0 === entry }) else { return }
            chosen.append(entry)
        }
        if let key = currentKey, let entry = entries[key], !entry.pending.isEmpty { want(entry) }
        for entry in entries.values where !entry.pending.isEmpty { want(entry) }
        if let key = currentKey { want(entries[key]) }
        if chosen.isEmpty {
            for key in upcomingKeys {
                if let entry = entries[key], !entry.isComplete, entry.failure == nil {
                    want(entry)
                    break
                }
            }
        }
        chosen = Array(chosen.prefix(Self.maxConcurrentDownloads))
        for entry in entries.values where entry.task != nil && !chosen.contains(where: { $0 === entry }) {
            cancelTask(entry, reason: .deprioritized)
        }
        for entry in chosen where entry.task == nil && entry.retryItem == nil {
            startTask(entry)
        }
        closeIdleHandles()
        updateWatchdog()
    }

    /// Songs nobody is playing, waiting on or downloading don't need open
    /// files (they reopen on demand); kept open, a long day of listening ran
    /// the app out of file descriptors.
    private func closeIdleHandles() {
        for entry in entries.values where entry.reader != nil || entry.writer != nil {
            guard entry.task == nil, entry.pending.isEmpty, entry.key != currentKey,
                  !upcomingKeys.contains(entry.key) else { continue }
            closeHandles(entry)
        }
    }

    private func retryNowOnQueue(reason: String) {
        guard !isShutDown else { return }
        var nudged = 0
        for entry in entries.values where entry.retryItem != nil {
            entry.retryItem?.cancel()
            entry.retryItem = nil
            nudged += 1
        }
        if nudged > 0 {
            DromeDiagnostics.logNetwork("trackLoader retry now (\(reason)) waiting=\(nudged)")
        }
        schedule()
    }

    /// Where the next request should start: the first missing byte from where
    /// AVPlayer reads (originals), else the first missing byte overall.
    private func fetchOffset(_ entry: Entry) -> Int64? {
        let limit = entry.lengthIsExact ? entry.declaredLength : nil
        if entry.rangeCapable {
            let from = entry.blockedOffset ?? entry.readCursor
            if let gap = entry.ranges.firstGap(from: from, limit: limit) { return gap }
        }
        return entry.ranges.firstGap(from: 0, limit: limit)
    }

    private func startTask(_ entry: Entry) {
        guard !isShutDown, entry.task == nil, !entry.isComplete else { return }
        guard let offset = fetchOffset(entry) else {
            // Nothing missing: every byte is already here.
            if let total = entry.declaredLength, entry.lengthIsExact {
                finishComplete(entry, length: total)
            }
            return
        }
        var request = URLRequest(
            url: entry.source.remoteURL,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: Self.idleTimeout)
        for (name, value) in headers where !name.isEmpty {
            request.setValue(value, forHTTPHeaderField: name)
        }
        // Byte offsets must mean the file's bytes, not a compressed body.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        // Originals: fetch just the gap. Transcodes ignore ranges unless the
        // server already has the whole encode cached (then 206 + exact size).
        var end = ""
        if entry.rangeCapable, let next = entry.ranges.nextRunStart(after: offset) {
            end = String(next - 1)
        }
        request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")

        let task = session.dataTask(with: request)
        task.priority = entry.key == currentKey
            ? URLSessionTask.highPriority
            : URLSessionTask.lowPriority
        entry.task = task
        entry.taskRequestedOffset = offset
        entry.taskOffset = offset
        entry.taskStartedAt = Date()
        entry.taskBytes = 0
        entry.cancelReason = nil
        entry.lastByteAt = Date()
        taskEntries[task.taskIdentifier] = entry
        DromeDiagnostics.logNetwork(
            "trackLoader get \(entry.key) from=\(offset)\(end.isEmpty ? "" : "-\(end)") "
                + "have=\(entry.ranges.byteCount) attempt=\(entry.attempt) "
                + "\(entry.key == currentKey ? "playing" : (entry.pending.isEmpty ? "prefetch" : "needed"))")
        task.resume()
        publish(entry, force: true)
    }

    private func cancelTask(_ entry: Entry, reason: CancelReason) {
        guard let task = entry.task, entry.cancelReason == nil else { return }
        entry.cancelReason = reason
        task.cancel()
    }

    /// Forget the running task without waiting for its completion callback.
    private func detachTask(_ entry: Entry, cancel: Bool) {
        guard let task = entry.task else { return }
        taskEntries[task.taskIdentifier] = nil
        entry.task = nil
        entry.cancelReason = nil
        noteThroughput(entry)
        if cancel { task.cancel() }
    }

    private func scheduleRetry(_ entry: Entry) {
        guard !isShutDown else { return }
        entry.attempt += 1
        let delay = TrackLoaderMath.retryDelay(attempt: entry.attempt)
        DromeDiagnostics.logNetwork(
            "trackLoader retry \(entry.key) #\(entry.attempt) in \(delay)s "
                + "after \(entry.lastError ?? "?") have=\(entry.ranges.byteCount)")
        let work = DispatchWorkItem { [weak self, weak entry] in
            guard let self, let entry, entry.retryItem != nil else { return }
            entry.retryItem = nil
            self.schedule()
        }
        entry.retryItem = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
        publish(entry, force: true)
    }

    private func fail(_ entry: Entry, reason: String) {
        DromeDiagnostics.logNetwork("trackLoader failed \(entry.key): \(reason)")
        detachTask(entry, cancel: true)
        entry.retryItem?.cancel()
        entry.retryItem = nil
        entry.failure = reason
        entry.lastError = reason
        let requests = entry.pending
        entry.pending.removeAll()
        for request in requests where !request.isFinished && !request.isCancelled {
            request.finishLoading(with: Self.error(reason))
        }
        entry.starvedSince = nil
        publish(entry, force: true)
        schedule()
    }

    private func finishComplete(_ entry: Entry, length: Int64) {
        guard entry.completeLength == nil, length > 0 else { return }
        detachTask(entry, cancel: true)
        entry.retryItem?.cancel()
        entry.retryItem = nil
        if let writer = entry.writer {
            // Drop any stale tail left by a longer earlier attempt.
            try? writer.truncate(atOffset: UInt64(length))
            try? writer.close()
            entry.writer = nil
        }
        entry.completeLength = length
        entry.declaredLength = length
        entry.lengthIsExact = true
        entry.ranges = ByteRanges()
        entry.ranges.insert(0..<length)
        entry.attempt = 0
        entry.lastError = nil
        entry.lastShortEnd = nil
        if entry.uti == nil { _ = resolvedUTI(entry) }
        let record = DiskRecord(
            key: entry.key,
            songID: entry.source.songID,
            variant: entry.source.variant,
            length: length,
            uti: entry.uti,
            lastUsed: Date())
        disk[entry.key] = record
        if let data = try? JSONEncoder().encode(record) {
            try? data.write(to: recordURL(key: entry.key), options: .atomic)
        }
        lock.withLock { _ = lockedCompleteKeys.insert(entry.key) }
        DromeDiagnostics.logNetwork(
            "trackLoader complete \(entry.key) \(length) bytes rate=\(entry.bytesPerSecond.map { "\(Int($0 / 1024))KB/s" } ?? "?")")
        publish(entry, force: true)
        serve(entry)
        publishCacheSize()
        evictIfNeeded()
        let key = entry.key
        if let callback = onCompleted {
            DispatchQueue.main.async { callback(key) }
        }
        schedule()
    }

    // MARK: - Watchdog (queue)

    private func updateWatchdog() {
        let busy = entries.values.contains { $0.task != nil || !$0.pending.isEmpty }
        if busy, watchdog == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
            timer.setEventHandler { [weak self] in self?.watchdogTick() }
            timer.resume()
            watchdog = timer
        } else if !busy, let timer = watchdog {
            timer.cancel()
            watchdog = nil
        }
    }

    private func watchdogTick() {
        let now = Date()
        for entry in entries.values {
            if !entry.pending.isEmpty { serve(entry) }
            if entry.starvedSince != nil {
                // AVPlayer is waiting and the connection went quiet: don't sit
                // out the idle timeout — reconnect. A server can take a while
                // to start a transcode, so the first byte gets longer.
                let quietLimit = entry.taskBytes > 0
                    ? Self.starvedStaleSeconds
                    : Self.firstByteStaleSeconds
                if entry.task != nil, entry.cancelReason == nil,
                   now.timeIntervalSince(entry.lastByteAt) > quietLimit,
                   now.timeIntervalSince(entry.taskStartedAt) > quietLimit {
                    entry.lastError = "connection went quiet"
                    DromeDiagnostics.logNetwork("trackLoader stale connection \(entry.key) → reconnect")
                    cancelTask(entry, reason: .stale)
                } else if let retry = entry.retryItem,
                          now.timeIntervalSince(entry.lastRetryNudge) > 2 {
                    // Waiting out a backoff while AVPlayer starves: try now.
                    retry.cancel()
                    entry.retryItem = nil
                    entry.lastRetryNudge = now
                    schedule()
                }
            }
            considerRedirect(entry)
            publish(entry, force: false)
        }
        updateWatchdog()
    }

    /// AVPlayer jumped far past the download (a seek): fetch from there
    /// instead of waiting for the sequential download to arrive.
    private func considerRedirect(_ entry: Entry) {
        guard entry.rangeCapable, entry.task != nil, entry.cancelReason == nil,
              let need = entry.blockedOffset else { return }
        let ahead = need - entry.taskOffset
        let rate = max(entry.bytesPerSecond ?? 0, 512 * 1024)
        if ahead >= 0, Double(ahead) < rate * 2 { return }
        DromeDiagnostics.logNetwork(
            "trackLoader seek \(entry.key) need=\(need) task@\(entry.taskOffset) → refetch")
        cancelTask(entry, reason: .redirect)
    }

    // MARK: - Serving AVPlayer (queue)

    private func serve(_ entry: Entry) {
        guard !entry.pending.isEmpty else {
            entry.blockedOffset = nil
            entry.awaitingInfo = false
            updateStarvation(entry)
            return
        }
        // Iterate a copy: AVFoundation may call back into us re-entrantly.
        let requests = entry.pending
        var done = Set<ObjectIdentifier>()
        var moreReady = false
        var blocked: Int64?
        var awaitingInfo = false
        for request in requests {
            if request.isFinished || request.isCancelled {
                done.insert(ObjectIdentifier(request))
                continue
            }
            let outcome = serveOne(request, entry)
            if outcome.finished { done.insert(ObjectIdentifier(request)) }
            if outcome.more { moreReady = true }
            if outcome.awaitingInfo { awaitingInfo = true }
            if let at = outcome.blockedAt { blocked = min(blocked ?? at, at) }
        }
        entry.pending.removeAll {
            done.contains(ObjectIdentifier($0)) || $0.isFinished || $0.isCancelled
        }
        entry.blockedOffset = entry.pending.isEmpty ? nil : blocked
        entry.awaitingInfo = !entry.pending.isEmpty && awaitingInfo
        if let blocked { entry.readCursor = blocked }
        updateStarvation(entry)
        if moreReady {
            queue.asyncAfter(deadline: .now() + .milliseconds(5)) { [weak self, weak entry] in
                guard let self, let entry else { return }
                self.serve(entry)
            }
        }
    }

    /// - Returns: whether the request finished, whether more bytes are ready
    ///   right now (pass budget hit), the byte it's blocked on, and whether
    ///   it's still waiting on the response headers / first bytes.
    private func serveOne(
        _ request: AVAssetResourceLoadingRequest,
        _ entry: Entry
    ) -> (finished: Bool, more: Bool, blockedAt: Int64?, awaitingInfo: Bool) {
        if let failure = entry.failure {
            request.finishLoading(with: Self.error(failure))
            return (true, false, nil, false)
        }
        guard let assetID = Self.assetID(fromAssetURL: request.request.url) else {
            request.finishLoading(with: Self.error("unknown asset"))
            return (true, false, nil, false)
        }
        guard let answer = contentAnswer(entry, assetID: assetID) else {
            return (false, false, nil, true)
        }
        if let info = request.contentInformationRequest, info.contentType == nil {
            info.contentType = answer.uti
            info.contentLength = answer.length
            info.isByteRangeAccessSupported = true
            info.isEntireLengthAvailableOnDemand = entry.isComplete
        }
        guard let data = request.dataRequest else {
            request.finishLoading()
            return (true, false, nil, false)
        }
        let length = answer.length
        let start = data.currentOffset
        let wanted: Int64 = data.requestsAllDataToEndOfResource
            ? length
            : data.requestedOffset + min(Int64(data.requestedLength), max(0, length - data.requestedOffset))
        var offset = start
        var sent: Int64 = 0
        while offset < wanted {
            if sent >= Self.maxBytesPerPass { return (false, true, nil, false) }
            if let real = entry.completeLength, offset >= real {
                // An estimated transcode came out shorter: silence padding.
                let count = Int(min(wanted - offset, Int64(Self.readChunk)))
                data.respond(with: Data(count: count))
                offset += Int64(count)
                sent += Int64(count)
                continue
            }
            guard let runEnd = entry.ranges.runEnd(containing: offset) else { break }
            let upper = min(runEnd, wanted, entry.completeLength ?? Int64.max)
            let count = Int(min(upper - offset, Int64(Self.readChunk)))
            guard count > 0, let bytes = read(entry, offset: offset, count: count), !bytes.isEmpty else {
                break
            }
            data.respond(with: bytes)
            offset += Int64(bytes.count)
            sent += Int64(bytes.count)
        }
        if offset >= wanted {
            request.finishLoading()
            return (true, false, nil, false)
        }
        return (false, false, offset, false)
    }

    /// Content type + length to tell AVPlayer for this asset, once known.
    private func contentAnswer(_ entry: Entry, assetID: Int) -> (uti: String, length: Int64)? {
        guard var info = assets[assetID] else {
            // Asset from before a reset: answer from what we know now.
            guard let uti = resolvedUTI(entry), let length = entry.completeLength ?? entry.declaredLength
            else { return nil }
            return (uti, length)
        }
        if let length = info.reportedLength, let uti = info.uti { return (uti, length) }
        guard let uti = resolvedUTI(entry) else { return nil }
        let length: Int64
        var estimated = false
        if let real = entry.completeLength {
            length = real
        } else if let declared = entry.declaredLength {
            length = declared
            estimated = !entry.lengthIsExact
        } else {
            return nil
        }
        info.reportedLength = length
        info.uti = uti
        assets[assetID] = info
        if estimated {
            lock.withLock { _ = lockedEstimatedAssets.insert(assetID) }
        }
        return (uti, length)
    }

    private func resolvedUTI(_ entry: Entry) -> String? {
        if let uti = entry.uti { return uti }
        let headReady = (entry.ranges.runEnd(containing: 0) ?? 0) >= 16
        guard headReady || entry.isComplete,
              let head = read(entry, offset: 0, count: 16) else { return nil }
        let hint = entry.source.isTranscode ? "mp3" : entry.source.suffixHint
        let uti = TrackLoaderMath.sniffUTI(head, suffixHint: hint, contentType: entry.contentTypeHeader)
        entry.uti = uti
        return uti
    }

    private func updateStarvation(_ entry: Entry) {
        let starving = !entry.pending.isEmpty && (entry.blockedOffset != nil || entry.awaitingInfo)
        if starving, entry.starvedSince == nil {
            entry.starvedSince = Date()
            publish(entry, force: true)
            schedule()
        } else if !starving, entry.starvedSince != nil {
            entry.starvedSince = nil
            publish(entry, force: true)
        }
    }

    // MARK: - Files (queue)

    private func audioURL(key: String) -> URL {
        directory.appendingPathComponent("\(key).audio")
    }

    private func recordURL(key: String) -> URL {
        directory.appendingPathComponent("\(key).json")
    }

    private func removeFiles(key: String) {
        try? FileManager.default.removeItem(at: audioURL(key: key))
        try? FileManager.default.removeItem(at: recordURL(key: key))
    }

    private func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    private func closeHandles(_ entry: Entry) {
        try? entry.writer?.close()
        entry.writer = nil
        try? entry.reader?.close()
        entry.reader = nil
    }

    private func read(_ entry: Entry, offset: Int64, count: Int) -> Data? {
        do {
            if entry.reader == nil {
                entry.reader = try FileHandle(forReadingFrom: entry.fileURL)
            }
            try entry.reader?.seek(toOffset: UInt64(offset))
            return try entry.reader?.read(upToCount: count)
        } catch {
            DromeDiagnostics.logNetwork("trackLoader read failed \(entry.key) @\(offset): \(error.localizedDescription)")
            try? entry.reader?.close()
            entry.reader = nil
            // The file vanished or is unreadable: start the song over.
            reset(entry, reason: "read failed")
            schedule()
            return nil
        }
    }

    private func write(_ entry: Entry, _ data: Data, at offset: Int64) -> Bool {
        do {
            if entry.writer == nil {
                if !FileManager.default.fileExists(atPath: entry.fileURL.path) {
                    FileManager.default.createFile(atPath: entry.fileURL.path, contents: nil)
                }
                entry.writer = try FileHandle(forWritingTo: entry.fileURL)
            }
            try entry.writer?.seek(toOffset: UInt64(offset))
            try entry.writer?.write(contentsOf: data)
            return true
        } catch {
            DromeDiagnostics.logNetwork("trackLoader write failed \(entry.key): \(error.localizedDescription)")
            // Disk full / unwritable: let the engine stream directly instead.
            lock.withLock { lockedUsable = false }
            fail(entry, reason: "couldn't save song data")
            return false
        }
    }

    private func loadDiskIndex() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        var records: [String: DiskRecord] = [:]
        let decoder = JSONDecoder()
        for name in names where name.hasSuffix(".json") {
            let url = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  var record = try? decoder.decode(DiskRecord.self, from: data),
                  fileSize(audioURL(key: record.key)) == record.length else {
                try? fm.removeItem(at: url)
                continue
            }
            if let modified = (try? fm.attributesOfItem(atPath: audioURL(key: record.key).path))?[.modificationDate] as? Date {
                record.lastUsed = max(record.lastUsed, modified)
            }
            records[record.key] = record
        }
        // Partial downloads from an earlier run have no record: start clean.
        for name in names where name.hasSuffix(".audio") {
            let key = String(name.dropLast(".audio".count))
            if records[key] == nil {
                try? fm.removeItem(at: directory.appendingPathComponent(name))
            }
        }
        disk = records
        lock.withLock { lockedCompleteKeys = Set(records.keys) }
        publishCacheSize()
        DromeDiagnostics.logNetwork("trackLoader cache \(records.count) songs \(lockedCacheBytesSnapshot() / 1_048_576)MB")
    }

    /// The old per-feature caches this loader replaces.
    private func purgeLegacyCaches(in caches: URL) {
        for name in ["DromeStreamCache", "DromeLosslessAhead"] {
            let url = caches.appendingPathComponent(name, isDirectory: true)
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private func publishCacheSize() {
        var total: Int64 = disk.values.reduce(0) { $0 + $1.length }
        for entry in entries.values where !entry.isComplete {
            total += entry.ranges.byteCount
        }
        lock.withLock { lockedCacheBytes = total }
    }

    private func lockedCacheBytesSnapshot() -> Int64 {
        lock.withLock { lockedCacheBytes }
    }

    /// Keep the cache under its cap: drop the least recently played songs,
    /// never the playing / upcoming ones or anything AVPlayer is reading.
    private func evictIfNeeded() {
        var total = lockedCacheBytesSnapshot()
        guard total > Self.maxCacheBytes else { return }
        var protected = Set(upcomingKeys)
        if let currentKey { protected.insert(currentKey) }
        for entry in entries.values where !entry.pending.isEmpty { protected.insert(entry.key) }
        let target = Self.maxCacheBytes * 9 / 10
        for record in disk.values.sorted(by: { $0.lastUsed < $1.lastUsed }) {
            guard total > target else { break }
            guard !protected.contains(record.key) else { continue }
            if let entry = entries[record.key] {
                closeHandles(entry)
                entry.completeLength = nil
                entry.declaredLength = nil
                entry.lengthIsExact = false
                entry.ranges = ByteRanges()
                publish(entry, force: true)
            }
            removeFiles(key: record.key)
            disk[record.key] = nil
            lock.withLock { _ = lockedCompleteKeys.remove(record.key) }
            total -= record.length
        }
        // Then half-downloaded songs nobody is waiting for (quick skips).
        for entry in entries.values where total > target && !entry.isComplete
            && !protected.contains(entry.key) && entry.task == nil && !entry.ranges.isEmpty {
            total -= entry.ranges.byteCount
            reset(entry, reason: "evicted")
        }
        publishCacheSize()
    }

    // MARK: - Status (queue → main snapshot)

    private func publish(_ entry: Entry, force: Bool) {
        let have = entry.isComplete ? (entry.completeLength ?? 0) : entry.ranges.byteCount
        if !force, abs(have - entry.lastPublishedBytes) < 256 * 1024 { return }
        entry.lastPublishedBytes = have
        let status = TrackLoadStatus(
            downloadedBytes: have,
            totalBytes: entry.completeLength ?? entry.declaredLength,
            totalIsExact: entry.isComplete || entry.lengthIsExact,
            isComplete: entry.isComplete,
            isDownloading: entry.task != nil,
            attempt: entry.attempt,
            starvedSince: entry.starvedSince,
            lastError: entry.lastError,
            failed: entry.failure != nil,
            bytesPerSecond: entry.bytesPerSecond)
        lock.withLock { lockedStatus[entry.key] = status }
    }

    private func noteThroughput(_ entry: Entry) {
        let seconds = Date().timeIntervalSince(entry.taskStartedAt)
        guard entry.taskBytes >= 256 * 1024, seconds > 0.2 else { return }
        let rate = Double(entry.taskBytes) / seconds
        entry.bytesPerSecond = entry.bytesPerSecond.map { $0 * 0.5 + rate * 0.5 } ?? rate
        throughputEWMA = throughputEWMA.map { $0 * 0.6 + rate * 0.4 } ?? rate
        let snapshot = throughputEWMA
        lock.withLock { lockedThroughput = snapshot }
    }

    // MARK: - Helpers

    private static func error(_ message: String) -> NSError {
        NSError(domain: "DromeTrackLoader", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain)#\(ns.code)"
    }

    private static func fileExtension(for source: TrackSource) -> String {
        if source.isTranscode { return "mp3" }
        let suffix = (source.suffixHint ?? "").lowercased()
        return TrackLoaderMath.uti(forSuffix: suffix) != nil ? suffix : "audio"
    }

    private static func kbps(ofVariant variant: String) -> Int {
        guard let dash = variant.lastIndex(of: "-") else { return 0 }
        return Int(variant[variant.index(after: dash)...]) ?? 0
    }

    /// Bytes at the start of the file that describe an MP3 transcode.
    private func mp3Layout(_ entry: Entry) -> (audioStart: Int64, kbps: Int)? {
        guard let header = read(entry, offset: 0, count: 10), header.count == 10 else { return nil }
        var tagSize = 0
        if header.starts(with: [0x49, 0x44, 0x33]) {
            let b = [UInt8](header)
            tagSize = 10 + ((Int(b[6] & 0x7F) << 21) | (Int(b[7] & 0x7F) << 14)
                | (Int(b[8] & 0x7F) << 7) | Int(b[9] & 0x7F))
        }
        guard tagSize < 4 * 1024 * 1024,
              let head = read(entry, offset: 0, count: tagSize + 8192) else { return nil }
        return TrackLoaderMath.mp3Layout(head)
    }
}

// MARK: - AVAssetResourceLoaderDelegate

extension TrackStreamLoader: AVAssetResourceLoaderDelegate {
    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard !isShutDown,
              let assetID = Self.assetID(fromAssetURL: loadingRequest.request.url),
              let info = assets[assetID],
              let entry = entries[info.key] else { return false }
        entry.pending.append(loadingRequest)
        if let data = loadingRequest.dataRequest {
            entry.readCursor = data.requestedOffset
        }
        serve(entry)
        considerRedirect(entry)
        schedule()
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        guard let assetID = Self.assetID(fromAssetURL: loadingRequest.request.url),
              let info = assets[assetID],
              let entry = entries[info.key] else { return }
        entry.pending.removeAll { $0 === loadingRequest }
        if entry.pending.isEmpty {
            entry.blockedOffset = nil
            entry.awaitingInfo = false
            updateStarvation(entry)
        }
    }
}

// MARK: - URLSessionDataDelegate

extension TrackStreamLoader: URLSessionDataDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if let trust {
            trust.urlSession(session, didReceive: challenge, completionHandler: completionHandler)
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if let trust {
            trust.urlSession(session, task: task, didReceive: challenge, completionHandler: completionHandler)
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let entry = taskEntries[dataTask.taskIdentifier], entry.task === dataTask else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            entry.lastError = "not an HTTP response"
            entry.badResponses += 1
            entry.cancelReason = .badResponse
            completionHandler(.cancel)
            return
        }
        let status = http.statusCode
        let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if status == 416 {
            // Asked from past the end: what we have is the whole file.
            let have = entry.ranges.firstGap(from: 0, limit: nil) ?? 0
            detachTask(entry, cancel: false)
            completionHandler(.cancel)
            if have > 0, have == entry.taskRequestedOffset {
                finishComplete(entry, length: have)
            } else {
                reset(entry, reason: "range refused")
                schedule()
            }
            return
        }
        guard (200..<300).contains(status), !TrackLoaderMath.isErrorDocument(contentType: type) else {
            entry.lastError = (200..<300).contains(status) ? "server error document (\(type))" : "HTTP \(status)"
            entry.badResponses += 1
            entry.cancelReason = .badResponse
            completionHandler(.cancel)
            return
        }
        entry.contentTypeHeader = type
        if status == 206 {
            entry.rangeCapable = true
            let parsed = TrackLoaderMath.parseContentRange(http.value(forHTTPHeaderField: "Content-Range"))
            entry.taskOffset = parsed.start ?? entry.taskRequestedOffset
            if let total = parsed.total, total > 0 {
                entry.declaredLength = total
                entry.lengthIsExact = true
            }
        } else {
            // 200: the whole resource from byte 0, whatever range we asked for.
            // Re-received bytes overwrite identical ones (a transcode re-run
            // is the same encode), so AVPlayer's view stays consistent.
            entry.taskOffset = 0
            let accept = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased()
            if entry.taskRequestedOffset > 0 {
                // We asked for a range and got everything: whatever the
                // headers claim, ranges don't work here (no seek-refetch loop).
                entry.rangeCapable = false
            } else if accept.contains("bytes") {
                entry.rangeCapable = true
            }
            let length = http.expectedContentLength
            if length > 0 {
                let exact = !entry.source.isTranscode || accept.contains("bytes")
                if exact || !entry.lengthIsExact {
                    entry.declaredLength = length
                    entry.lengthIsExact = exact
                }
            }
        }
        if entry.declaredLength == nil, entry.source.isTranscode {
            entry.declaredLength = TrackLoaderMath.estimatedTranscodeLength(
                durationSeconds: entry.source.durationSeconds,
                kbps: entry.source.transcodeKbps)
            entry.lengthIsExact = false
        }
        completionHandler(.allow)
        publish(entry, force: true)
        serve(entry)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let entry = taskEntries[dataTask.taskIdentifier], entry.task === dataTask,
              entry.cancelReason == nil, !data.isEmpty else { return }
        var chunk = data
        let offset = entry.taskOffset
        // Never write past an exact end (a server sending more than it said).
        if entry.lengthIsExact, let total = entry.declaredLength, offset + Int64(chunk.count) > total {
            guard offset < total else { return }
            chunk = chunk.prefix(Int(total - offset))
        }
        guard write(entry, chunk, at: offset) else { return }
        let count = Int64(chunk.count)
        entry.ranges.insert(offset..<(offset + count))
        entry.taskOffset += count
        entry.taskBytes += count
        entry.lastByteAt = Date()
        if entry.taskBytes >= 128 * 1024, entry.attempt > 0 {
            // Real progress again: next failure starts the backoff over.
            entry.attempt = 0
            entry.lastError = nil
        }
        if entry.lengthIsExact, let total = entry.declaredLength, entry.ranges.covers(0..<total) {
            finishComplete(entry, length: total)
            return
        }
        // Ran into bytes an earlier (seek) fetch already saved: skip to the next gap.
        if entry.rangeCapable,
           let runEnd = entry.ranges.runEnd(containing: entry.taskOffset),
           runEnd > entry.taskOffset {
            cancelTask(entry, reason: .redirect)
        }
        publish(entry, force: false)
        serve(entry)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let entry = taskEntries.removeValue(forKey: task.taskIdentifier), entry.task === task else {
            return
        }
        entry.task = nil
        noteThroughput(entry)
        // Shutting down cancels every download; that says nothing about the song.
        guard !isShutDown else { return }
        let reason = entry.cancelReason
        entry.cancelReason = nil
        if let error, reason == nil {
            entry.lastError = Self.describe(error)
        }
        switch reason {
        case .deprioritized?:
            publish(entry, force: true)
            schedule()
            return
        case .redirect?, .stale?:
            schedule()
            return
        case .badResponse?:
            if entry.badResponses >= 3 {
                fail(entry, reason: entry.lastError ?? "server refused the song")
            } else {
                scheduleRetry(entry)
            }
            return
        case nil:
            break
        }
        if entry.lengthIsExact, let total = entry.declaredLength, entry.ranges.covers(0..<total) {
            finishComplete(entry, length: total)
            return
        }
        if error == nil, entry.taskBytes == 0 {
            // An empty answer is no answer: don't loop on it forever.
            entry.lastError = "empty response"
            entry.badResponses += 1
            if entry.badResponses >= 3 {
                fail(entry, reason: "server sent no audio")
            } else {
                scheduleRetry(entry)
            }
            return
        }
        if error == nil, entry.lengthIsExact {
            // A ranged fetch finished its gap: go get the next one.
            schedule()
            return
        }
        if !entry.lengthIsExact, entry.taskBytes > 0 {
            // A live transcode: the stream ending is the song ending — unless
            // it stopped clearly short of the song (dropped connection).
            let prefix = entry.ranges.firstGap(from: 0, limit: nil) ?? entry.taskOffset
            let layout = mp3Layout(entry)
            let verdict = TrackLoaderMath.liveTranscodeEnd(
                prefix: prefix,
                reached: entry.taskOffset,
                clean: error == nil,
                canJudge: entry.source.durationSeconds != nil
                    && (layout != nil || entry.declaredLength != nil),
                looksComplete: TrackLoaderMath.transcodeLooksComplete(
                    length: prefix,
                    declaredLength: entry.declaredLength,
                    durationSeconds: entry.source.durationSeconds,
                    layout: layout),
                lastShortEnd: entry.lastShortEnd)
            if verdict.whole {
                finishComplete(entry, length: prefix)
                return
            }
            entry.lastShortEnd = verdict.shortEnd
        }
        scheduleRetry(entry)
    }
}

#endif
