#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import SwiftUI
import ImageIO

/// Async artwork loader: memory → disk → network. Uses the active account's
/// image URLSession so self-signed-certificate trust applies to artwork.
///
/// Server covers (`getCoverArt`) are keyed by server + cover id + size, not by
/// URL. The URL carries a per-launch auth salt and the home or away address,
/// and neither changes the picture. Keying this way means:
/// - a relaunch, or the app switching home ↔ away, paints from disk;
/// - a small row thumb can be scaled from a bigger copy already in memory or
///   on disk instead of asking the server to resize another size;
/// - a request built for the home address goes to whichever address answers.
///
/// Counters and timings for Settings → Diagnostics → Image loading live in
/// `stats`.
final class ImageLoader: @unchecked Sendable {
    static let shared = ImageLoader()

    /// UserDefaults key for how many covers may download at once.
    static let parallelLoadsKey = "drome.imageParallelLoads"
    static let defaultParallelLoads = 16
    static let parallelLoadChoices = [6, 10, 16, 24]

    let stats = ImageLoadStats()

    /// Exact request → decoded bitmap.
    private let cache = NSCache<NSString, UIImage>()
    /// Largest decoded bitmap per cover (`server|id`), so a list-size fetch can
    /// paint Now Playing immediately while a larger decode finishes, and
    /// smaller sizes can be scaled from it without a fetch.
    private let coverCache = NSCache<NSString, UIImage>()
    private let lock = NSLock()
    private var _session: URLSession = .shared

    // Server identity — see `configure`.
    private var namespace = ""
    /// Lowercased host → server namespace.
    private var hostAliases: [String: String] = [:]
    /// Hosts exactly as configured (older disk names used them verbatim).
    private var configuredHosts: [String] = []
    private var serverBases: [URL] = []
    private var currentBase: (@Sendable () -> URL?)?
    private var baseGeneration = 0
    private var baseObserver: NSObjectProtocol?

    private struct Load {
        let id: Int
        let task: Task<UIImage?, Never>
    }
    /// Dedupes concurrent loads of the same picture.
    private var inflight: [NSString: Load] = [:]
    private var nextLoadID = 0
    /// On-screen views waiting on each key. While above zero its download
    /// takes the fast lane; back at zero (scrolled away) it drops behind.
    private var interest: [NSString: Int] = [:]
    /// Pictures the server answered without an image (XML error, empty body).
    /// Unreachable-server failures aren't kept: those try again.
    private var failed = Set<NSString>()
    private var activeFetches = 0
    /// Downloads holding a background slot (prefetches, scrolled-away rows).
    private var activeBackground = 0
    private var maxConcurrentFetches: Int
    private struct Waiter {
        let key: NSString
        /// When it joined the on-screen lane (queued there, or moved up), so
        /// the stats count a moved-up download's wait from when a view asked.
        var urgentSince: CFAbsoluteTime?
        let cont: CheckedContinuation<Grant, Never>
    }
    private struct Grant {
        /// Holds a background slot.
        let background: Bool
        let urgentSince: CFAbsoluteTime?
    }
    /// On-screen loads. A fast network should fill these before background work.
    private var highWaiters: [Waiter] = []
    /// Prefetches, and loads whose view scrolled away.
    private var lowWaiters: [Waiter] = []
    /// Parsed URLs. Row bodies ask about the same URL several times per frame
    /// (exact cache, preview, identity); parsing query items each time showed
    /// up while scrolling.
    private var parsedRequests: [String: Request] = [:]
    /// Memory keys per cover, so invalidating a cover drops every size
    /// (NSCache can't list its keys).
    private var keysByCover: [String: Set<NSString>] = [:]
    /// Covers the server answered without a picture (an error reply, a 404),
    /// by `server|id` → [times seen, last seen]. Kept across launches: once
    /// a cover has failed on two separate occasions it goes straight to its
    /// stand-in for a while, instead of a server round trip (seconds, on a
    /// slow server) every launch. A one-off glitch never gets that far.
    private var missingCovers: [String: [Double]] = [:]

    private let diskQueue = DispatchQueue(label: "com.drome.cover-disk", qos: .utility)
    private let diskDirectory: URL
    /// diskQueue only.
    private var diskWritesSinceTrim = 0
    /// Disk files already marked as used this launch (LRU trim).
    private var touchedDiskFiles = Set<String>()
    /// Files saved under the pre-2026-12 names may still be on disk.
    private var legacyFilesMayExist = true

    var session: URLSession {
        get { lock.lock(); defer { lock.unlock() }; return _session }
        set { lock.lock(); defer { lock.unlock() }; _session = newValue }
    }

    init() {
        cache.countLimit = 1200
        // ~192 MB of decoded bitmaps; prefer evicting by cost over count alone.
        cache.totalCostLimit = 192 * 1024 * 1024
        coverCache.countLimit = 400
        coverCache.totalCostLimit = 96 * 1024 * 1024
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        diskDirectory = caches.appendingPathComponent("DromeCoverCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
        let saved = UserDefaults.standard.integer(forKey: Self.parallelLoadsKey)
        maxConcurrentFetches = Self.parallelLoadChoices.contains(saved) ? saved : Self.defaultParallelLoads
        missingCovers = (UserDefaults.standard.dictionary(forKey: Self.missingCoversKey)
            as? [String: [Double]]) ?? [:]
        // Trim once a launch, after first paint has had the disk to itself.
        let directory = diskDirectory
        diskQueue.asyncAfter(deadline: .now() + 30) {
            Self.trimCoverDisk(directory)
        }
    }

    /// Point the loader at an account: its image session, its server identity
    /// (`Account.serverKey`), every address it answers on (home and away),
    /// and the address in use right now.
    func configure(
        session: URLSession,
        namespace: String,
        addresses: [URL],
        currentBase: @escaping @Sendable () -> URL?
    ) {
        var aliases: [String: String] = [:]
        var hosts: [String] = []
        for url in addresses {
            guard let host = url.host, !host.isEmpty else { continue }
            aliases[host.lowercased()] = namespace
            hosts.append(host)
        }
        lock.lock()
        _session = session
        self.namespace = namespace
        hostAliases = aliases
        configuredHosts = hosts
        serverBases = addresses
        self.currentBase = currentBase
        // Parsed requests carry the namespace.
        parsedRequests.removeAll(keepingCapacity: true)
        legacyFilesMayExist = true
        let needsObserver = baseObserver == nil
        lock.unlock()

        if needsObserver {
            let observer = NotificationCenter.default.addObserver(
                forName: .dromeServerBaseURLChanged, object: nil, queue: nil
            ) { [weak self] note in
                self?.serverAddressChanged(note)
            }
            lock.lock()
            baseObserver = observer
            lock.unlock()
        }
        scanForLegacyFiles(hosts: hosts)
    }

    // MARK: - Public API

    func image(for url: URL, priority: TaskPriority = .userInitiated) async -> UIImage? {
        let request = self.request(for: url)
        let key = request.key
        let visible = priority >= .userInitiated
        if let cached = memoryImage(request) {
            if visible { stats.noteVisibleRequest(memoryHit: true) }
            return cached
        }
        if visible { stats.noteVisibleRequest(memoryHit: false) }
        let started = CFAbsoluteTimeGetCurrent()

        lock.lock()
        if failed.contains(key) {
            // On-screen loads get one retry — a transient XML/empty cover response
            // used to permanently blank playlist art for the rest of the session.
            guard visible else {
                lock.unlock()
                return nil
            }
            failed.remove(key)
        }
        var wake: [(Waiter, Bool)] = []
        if visible {
            addInterestLocked(key)
            // A moved-up waiter may fit a free slot the background cap held back.
            wake = grantSlotsLocked()
        }
        let load: Load
        if let existing = inflight[key] {
            load = existing
        } else {
            nextLoadID += 1
            let task = Task<UIImage?, Never>(priority: priority) { [weak self] in
                guard let self else { return nil }
                return await self.load(request, priority: priority)
            }
            load = Load(id: nextLoadID, task: task)
            inflight[key] = load
        }
        lock.unlock()
        Self.resume(wake)

        let image: UIImage?
        if visible {
            // A cancelled view (scrolled away, screen closed) stops counting
            // as on screen, so its download falls behind the ones that are.
            let token = InterestToken()
            image = await withTaskCancellationHandler {
                await load.task.value
            } onCancel: { [weak self] in
                if token.release() { self?.dropInterest(key) }
            }
            if token.release() { dropInterest(key) }
        } else {
            image = await load.task.value
        }

        lock.lock()
        if inflight[key]?.id == load.id {
            inflight[key] = nil
        }
        lock.unlock()
        if visible, !Task.isCancelled {
            stats.noteVisibleWait(ms: (CFAbsoluteTimeGetCurrent() - started) * 1000)
        }
        return image
    }

    /// Warm the cache for nearby list cells so fast flings paint like a back-nav.
    /// A single cover asked for at on-screen priority (a hero about to open)
    /// keeps the fast lane; a batch waits behind whatever is on screen, and
    /// moves up on its own once a view asks for one of its covers.
    func prefetch(_ urls: [URL], limit: Int = 24, priority: TaskPriority = .utility) {
        let lane: TaskPriority = urls.count == 1 && priority >= .userInitiated
            ? priority
            : min(priority, .utility)
        var started = 0
        for url in urls {
            guard started < limit else { break }
            let request = self.request(for: url)
            if memoryImage(request) != nil { continue }
            lock.lock()
            let skip = failed.contains(request.key) || inflight[request.key] != nil
            lock.unlock()
            guard !skip else { continue }
            started += 1
            stats.notePrefetch()
            Task(priority: lane) { [weak self] in
                _ = await self?.image(for: url, priority: lane)
            }
        }
    }

    /// Synchronous memory lookup so list cells can paint without awaiting.
    func cachedImage(for url: URL) -> UIImage? {
        let request = self.request(for: url)
        guard let cached = cache.object(forKey: request.key) else { return nil }
        if Self.isStaleLocalDecode(request, cached) {
            cache.removeObject(forKey: request.key)
            return nil
        }
        return cached
    }

    /// Insert a decoded image (e.g. freshly saved offline cover art).
    func cacheImage(_ image: UIImage, for url: URL) {
        let request = self.request(for: url)
        store(image, for: request)
        lock.lock()
        failed.remove(request.key)
        lock.unlock()
    }

    func removeCached(for url: URL) {
        let request = self.request(for: url)
        cache.removeObject(forKey: request.key)
        lock.lock()
        failed.remove(request.key)
        lock.unlock()
        guard let coverKey = request.coverKey, let id = request.coverID else { return }
        coverCache.removeObject(forKey: coverKey as NSString)
        if request.isServerCover {
            removeDiskFiles(server: request.namespace, coverID: id)
            forgetMissing(coverKey)
        }
    }

    /// Drop a sticky failure so the next visible load can refetch.
    func clearFailed(for url: URL) {
        let request = self.request(for: url)
        lock.lock()
        failed.remove(request.key)
        lock.unlock()
        forgetMissing(request.coverKey)
    }

    /// Fetch this cover from the server again, skipping the memory and disk
    /// copies (which never expire), and save the fresh bytes over them.
    /// For when the saved copy is known to be stale — e.g. Navidrome's
    /// stand-in saved before real art was added.
    func reload(_ url: URL, priority: TaskPriority = .userInitiated) async -> UIImage? {
        let request = self.request(for: url)
        cache.removeObject(forKey: request.key)
        lock.lock()
        failed.remove(request.key)
        lock.unlock()
        if request.isFile {
            return decodeLocalFile(request)
        }
        forgetMissing(request.coverKey)
        let slot = await acquireFetchSlot(key: request.key, high: priority >= .userInitiated)
        defer { releaseFetchSlot(background: slot.background) }
        return await fetch(
            request, priority: priority, waited: slot.waited, background: slot.background,
            replacePreview: true)
    }

    /// Clear every cached size / failure for a cover id (playlist upload refresh).
    func invalidateCover(id: String, host: String?) {
        lock.lock()
        let server = host.flatMap { hostAliases[$0.lowercased()] ?? $0.lowercased() } ?? namespace
        let coverKey = "\(server)|\(id)"
        var keys = keysByCover.removeValue(forKey: coverKey) ?? []
        // Sizes the app asks for, in case the index lost track of one.
        for size in Self.diskSizes {
            keys.insert(Self.coverKey(server: server, id: id, size: size))
        }
        for key in keys {
            failed.remove(key)
        }
        lock.unlock()
        for key in keys {
            cache.removeObject(forKey: key)
        }
        coverCache.removeObject(forKey: coverKey as NSString)
        removeDiskFiles(server: server, coverID: id)
        forgetMissing(coverKey)
    }

    /// Any previously decoded size for this cover — used so the player never
    /// flashes a placeholder while a larger fetch is in flight.
    /// Oversized hero bitmaps are withheld from list-sized requests so scroll
    /// cells don't composite 1200px textures.
    /// Smaller list thumbs are always allowed for hero-sized requests so playlist
    /// detail can paint immediately then sharpen.
    func previewImage(for url: URL) -> UIImage? {
        if let exact = cachedImage(for: url) { return exact }
        let request = self.request(for: url)
        guard let coverKey = request.coverKey,
              let preview = coverCache.object(forKey: coverKey as NSString)
        else { return nil }
        return Self.pixelSize(of: preview) <= request.maxPixel * 1.35 ? preview : nil
    }

    /// Instant cover lookup by Navidrome ids (no network).
    func previewCover(ids: [String]) -> UIImage? {
        lock.lock()
        let server = namespace
        lock.unlock()
        for id in ids where !id.isEmpty {
            if let image = coverCache.object(forKey: "\(server)|\(id)" as NSString) {
                return image
            }
        }
        return nil
    }

    /// Off-main downsample for freshly saved offline covers.
    static func downsample(_ data: Data, maxPixel: CGFloat) -> UIImage? {
        downsampledImage(data: data, maxPixel: maxPixel)
    }

    /// Strip synthetic query items from file URLs before disk I/O.
    static func resourceURL(for url: URL) -> URL {
        guard url.isFileURL,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.query != nil
        else { return url }
        components.query = nil
        return components.url ?? url
    }

    /// Tag a local cover file with the requested display size so decode/cache
    /// keys match remote `size=` URLs.
    static func sizedFileURL(_ url: URL, size: Int) -> URL {
        guard url.isFileURL,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return url }
        var items = (components.queryItems ?? []).filter { $0.name != "size" }
        items.append(URLQueryItem(name: "size", value: String(max(1, size))))
        components.queryItems = items
        return components.url ?? url
    }

    static func coverIdentity(for url: URL) -> String? {
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
           let id = items.first(where: { $0.name == "id" })?.value, !id.isEmpty {
            return id
        }
        if url.isFileURL {
            return url.deletingPathExtension().lastPathComponent
        }
        return nil
    }

    // MARK: - Diagnostics

    /// Live counters plus the current download queue.
    func statsSnapshot() -> ImageLoadStats.Snapshot {
        var snapshot = stats.snapshot()
        lock.lock()
        snapshot.activeDownloads = activeFetches
        snapshot.activeBackground = activeBackground
        snapshot.downloadLimit = maxConcurrentFetches
        snapshot.backgroundLimit = backgroundLimit
        snapshot.waitingOnScreen = highWaiters.count
        snapshot.waitingBackground = lowWaiters.count
        snapshot.inFlight = inflight.count
        let now = Date().timeIntervalSince1970
        snapshot.knownMissing = missingCovers.values.filter { Self.isConfirmedMissing($0, now: now) }.count
        lock.unlock()
        return snapshot
    }

    var parallelLoads: Int {
        lock.lock()
        defer { lock.unlock() }
        return maxConcurrentFetches
    }

    /// How many covers may download at once (Diagnostics → Image loading).
    func setParallelLoads(_ value: Int) {
        let limit = max(2, min(value, 32))
        UserDefaults.standard.set(limit, forKey: Self.parallelLoadsKey)
        lock.lock()
        maxConcurrentFetches = limit
        let wake = grantSlotsLocked()
        lock.unlock()
        Self.resume(wake)
    }

    /// Files and bytes in the on-disk cover cache.
    func diskUsage() async -> (files: Int, bytes: Int64) {
        let directory = diskDirectory
        return await withCheckedContinuation { cont in
            diskQueue.async {
                let files = (try? FileManager.default.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
                let bytes = files.reduce(Int64(0)) { total, url in
                    total + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                }
                cont.resume(returning: (files.count, bytes))
            }
        }
    }

    /// Forget every decoded and saved picture (Diagnostics).
    func clearAllCaches() {
        cache.removeAllObjects()
        coverCache.removeAllObjects()
        lock.lock()
        failed.removeAll()
        keysByCover.removeAll()
        touchedDiskFiles.removeAll()
        missingCovers.removeAll()
        lock.unlock()
        UserDefaults.standard.removeObject(forKey: Self.missingCoversKey)
        let directory = diskDirectory
        diskQueue.async {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            for name in names {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
        }
    }

    // MARK: - Loading

    private func load(_ request: Request, priority: TaskPriority) async -> UIImage? {
        if request.isFile {
            return decodeLocalFile(request)
        }
        if request.isServerCover {
            if let scaled = scaledFromMemory(request) {
                return scaled
            }
            if let fromDisk = decodeServerCoverFromDisk(request) {
                return fromDisk
            }
            if isKnownMissing(request.coverKey) {
                // The server keeps answering without a picture: skip the round trip.
                stats.noteSkippedMissing()
                if let standIn = await catalogueStandIn(for: request, priority: priority) {
                    stats.note(.standIn)
                    return standIn
                }
                markFailed(request.key)
                return nil
            }
        } else if let fromDisk = decodeOtherFromDisk(request) {
            return fromDisk
        }
        let slot = await acquireFetchSlot(key: request.key, high: false)
        defer { releaseFetchSlot(background: slot.background) }
        // Another load may have brought in a bigger copy while this one waited.
        if let exact = memoryImage(request) {
            stats.note(.memory)
            return exact
        }
        if request.isServerCover, let scaled = scaledFromMemory(request) {
            return scaled
        }
        return await fetch(
            request, priority: priority, waited: slot.waited, background: slot.background,
            replacePreview: false)
    }

    /// A downloaded song's cover file.
    private func decodeLocalFile(_ request: Request) -> UIImage? {
        let started = CFAbsoluteTimeGetCurrent()
        guard let data = try? Data(contentsOf: request.resource),
              let image = Self.downsampledImage(data: data, maxPixel: request.maxPixel)
        else {
            markFailed(request.key)
            return nil
        }
        store(image, for: request)
        stats.note(.localFile, decodeMs: (CFAbsoluteTimeGetCurrent() - started) * 1000)
        return image
    }

    /// Scale a bigger decoded copy of this cover instead of fetching this size.
    private func scaledFromMemory(_ request: Request) -> UIImage? {
        guard let size = request.size,
              let coverKey = request.coverKey,
              let best = coverCache.object(forKey: coverKey as NSString)
        else { return nil }
        let pixels = Self.pixelSize(of: best)
        guard pixels >= CGFloat(size) else { return nil }
        let started = CFAbsoluteTimeGetCurrent()
        // Within ~15% is close enough to reuse as is.
        let image = pixels > CGFloat(size) * 1.15
            ? (Self.scaled(best, maxPixel: CGFloat(size)) ?? best)
            : best
        store(image, for: request)
        stats.note(.memoryScaled, decodeMs: (CFAbsoluteTimeGetCurrent() - started) * 1000)
        return image
    }

    private func decodeServerCoverFromDisk(_ request: Request) -> UIImage? {
        guard let id = request.coverID else { return nil }
        let started = CFAbsoluteTimeGetCurrent()
        let exactName = Self.diskName(server: request.namespace, id: id, size: request.size ?? 0)
        if let data = readDisk(exactName) {
            if let image = Self.downsampledImage(data: data, maxPixel: request.maxPixel) {
                store(image, for: request)
                stats.note(.disk, decodeMs: (CFAbsoluteTimeGetCurrent() - started) * 1000)
                return image
            }
            removeDiskFile(exactName)
        }
        // A bigger saved copy of the same cover, decoded straight to this size.
        if let size = request.size {
            for larger in Self.diskSizes where larger == 0 || larger > size {
                let name = Self.diskName(server: request.namespace, id: id, size: larger)
                guard let data = readDisk(name),
                      let image = Self.downsampledImage(data: data, maxPixel: CGFloat(size))
                else { continue }
                store(image, for: request)
                stats.note(.diskScaled, decodeMs: (CFAbsoluteTimeGetCurrent() - started) * 1000)
                return image
            }
        }
        if let migrated = migrateLegacyFile(request) {
            stats.note(.migrated, decodeMs: (CFAbsoluteTimeGetCurrent() - started) * 1000)
            return migrated
        }
        return nil
    }

    /// Art that isn't a server cover (podcast, Deezer, iTunes).
    private func decodeOtherFromDisk(_ request: Request) -> UIImage? {
        let started = CFAbsoluteTimeGetCurrent()
        let name = Self.otherDiskName(request.key as String)
        guard let data = readDisk(name) else { return nil }
        guard let image = Self.downsampledImage(data: data, maxPixel: request.maxPixel) else {
            removeDiskFile(name)
            return nil
        }
        store(image, for: request)
        stats.note(.disk, decodeMs: (CFAbsoluteTimeGetCurrent() - started) * 1000)
        return image
    }

    private func fetch(
        _ request: Request,
        priority: TaskPriority,
        waited: Double,
        background: Bool,
        replacePreview: Bool
    ) async -> UIImage? {
        var attempt = 0
        while true {
            let generation = currentGeneration()
            let target = request.isServerCover ? rebased(request.resource) : request.resource
            var urlRequest = URLRequest(url: target)
            urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
            let capture = ImageTaskMetrics(stats: stats)
            let started = CFAbsoluteTimeGetCurrent()
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: urlRequest, delegate: capture)
            } catch {
                let elapsed = (CFAbsoluteTimeGetCurrent() - started) * 1000
                if currentGeneration() != generation, attempt < 2 {
                    // The app switched home ↔ away mid-request: ask the new address.
                    attempt += 1
                    stats.noteAddressRetry()
                    continue
                }
                let reason = Self.describe(error)
                stats.noteUnreachable("\(reason) (\(target.host ?? "?"))")
                stats.noteDownload(
                    cover: request.coverID ?? "art", size: request.size,
                    isServerCover: request.isServerCover, host: target.host ?? "?",
                    background: background, waited: waited, network: elapsed, decode: nil,
                    bytes: 0, outcome: reason, metrics: capture.metrics)
                // Not kept as failed: the next view to ask tries again.
                return nil
            }
            let networkMs = (CFAbsoluteTimeGetCurrent() - started) * 1000
            let status = (response as? HTTPURLResponse)?.statusCode ?? 200
            let decodeStart = CFAbsoluteTimeGetCurrent()
            let image = (200..<300).contains(status)
                ? Self.downsampledImage(data: data, maxPixel: request.maxPixel)
                : nil
            let decodeMs = (CFAbsoluteTimeGetCurrent() - decodeStart) * 1000
            let outcome = image != nil
                ? "ok"
                : ((200..<300).contains(status) ? "not an image" : "HTTP \(status)")
            stats.noteDownload(
                cover: request.coverID ?? "art", size: request.size,
                isServerCover: request.isServerCover, host: target.host ?? "?",
                background: background, waited: waited, network: networkMs,
                decode: image != nil ? decodeMs : nil, bytes: data.count, outcome: outcome,
                metrics: capture.metrics)
            guard let image else {
                if request.isServerCover,
                   Self.meansNoCover(response: response, status: status, requested: target) {
                    noteMissing(request.coverKey)
                }
                if let standIn = await catalogueStandIn(for: request, priority: priority) {
                    stats.note(.standIn)
                    return standIn
                }
                stats.noteBadResponse("\(outcome) for \(request.coverID ?? target.lastPathComponent)")
                markFailed(request.key)
                return nil
            }
            store(image, for: request, replacePreview: replacePreview)
            stats.note(.network)
            if request.isServerCover {
                forgetMissing(request.coverKey)
            }
            if request.isServerCover, let id = request.coverID {
                // Media URLs carry a per-launch salt, so nothing else survives
                // a relaunch. Keep the server's already-sized bytes by cover id.
                writeDisk(data, name: Self.diskName(server: request.namespace, id: id, size: request.size ?? 0))
            } else {
                writeOtherDisk(data, image: image, name: Self.otherDiskName(request.key as String))
            }
            return image
        }
    }

    /// When Navidrome has no usable cover, paint Deezer / iTunes art instead.
    private func catalogueStandIn(for request: Request, priority: TaskPriority) async -> UIImage? {
        guard request.isServerCover, let coverID = request.coverID, !coverID.isEmpty else { return nil }
        guard let catalogueURL = await CoverFinder.shared.coverURL(
            for: coverID, pixels: Int(request.maxPixel))
        else { return nil }
        guard let (data, response) = try? await URLSession.shared.data(from: catalogueURL),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let image = Self.downsampledImage(data: data, maxPixel: request.maxPixel)
        else { return nil }
        store(image, for: request)
        return image
    }

    // MARK: - Memory

    private func memoryImage(_ request: Request) -> UIImage? {
        guard let cached = cache.object(forKey: request.key) else { return nil }
        if Self.isStaleLocalDecode(request, cached) {
            cache.removeObject(forKey: request.key)
            return nil
        }
        rememberCover(cached, for: request, replace: false)
        return cached
    }

    private func store(_ image: UIImage, for request: Request, replacePreview: Bool = false) {
        cache.setObject(image, forKey: request.key, cost: Self.approximateCost(of: image))
        rememberCover(image, for: request, replace: replacePreview)
        guard let coverKey = request.coverKey else { return }
        lock.lock()
        if keysByCover.count > 8000 {
            keysByCover.removeAll(keepingCapacity: true)
        }
        keysByCover[coverKey, default: []].insert(request.key)
        lock.unlock()
    }

    private func rememberCover(_ image: UIImage, for request: Request, replace: Bool) {
        guard let coverKey = request.coverKey else { return }
        let key = coverKey as NSString
        if !replace, let existing = coverCache.object(forKey: key),
           Self.pixelSize(of: image) < Self.pixelSize(of: existing) {
            return
        }
        coverCache.setObject(image, forKey: key, cost: Self.approximateCost(of: image))
    }

    /// Older builds decoded local covers at 240px — drop those so Now Playing /
    /// heroes can re-decode at full resolution. Only untagged file URLs expect
    /// a big decode; list-sized (`?size=`) ones are meant to be small.
    private static func isStaleLocalDecode(_ request: Request, _ image: UIImage) -> Bool {
        request.isFile && request.size == nil && pixelSize(of: image) < 500
    }

    private func markFailed(_ key: NSString) {
        lock.lock()
        failed.insert(key)
        // Cap so a bad session can't grow forever.
        if failed.count > 400 {
            failed.removeAll(keepingCapacity: true)
        }
        lock.unlock()
    }

    // MARK: - Known missing

    private static let missingCoversKey = "drome.imageMissingCovers"
    /// How long a confirmed missing cover skips the server before asking again.
    private static let missingCoverRetryAfter: TimeInterval = 12 * 3600
    /// Failures closer together than this are one occasion (a glitch retried).
    private static let missingCoverSeparateOccasions: TimeInterval = 60

    private static func isConfirmedMissing(_ entry: [Double], now: TimeInterval) -> Bool {
        entry.count == 2 && entry[0] >= 2 && now - entry[1] < missingCoverRetryAfter
    }

    /// A reply that means the server has no picture for this cover (an empty
    /// body, an XML/JSON error, a 404), not something in the way: a 5xx or
    /// 429 can pass, and an HTML page or a redirect to another host is a
    /// login proxy or captive portal answering for every cover.
    private static func meansNoCover(response: URLResponse, status: Int, requested: URL) -> Bool {
        guard (200..<300).contains(status) || status == 404 || status == 410 else { return false }
        if let answered = response.url?.host?.lowercased(),
           answered != requested.host?.lowercased() {
            return false
        }
        return !(response.mimeType?.lowercased().contains("html") ?? false)
    }

    private func isKnownMissing(_ coverKey: String?) -> Bool {
        guard let coverKey else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard let entry = missingCovers[coverKey] else { return false }
        return Self.isConfirmedMissing(entry, now: Date().timeIntervalSince1970)
    }

    private func noteMissing(_ coverKey: String?) {
        guard let coverKey else { return }
        let now = Date().timeIntervalSince1970
        lock.lock()
        var entry = missingCovers[coverKey] ?? []
        if entry.count != 2 { entry = [0, 0] }
        if entry[0] == 0 || now - entry[1] >= Self.missingCoverSeparateOccasions {
            entry[0] += 1
        }
        entry[1] = now
        missingCovers[coverKey] = entry
        if missingCovers.count > 500 {
            let newest = missingCovers.sorted { ($0.value.last ?? 0) > ($1.value.last ?? 0) }.prefix(400)
            missingCovers = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
        lock.unlock()
        saveMissingCovers()
    }

    private func forgetMissing(_ coverKey: String?) {
        guard let coverKey else { return }
        lock.lock()
        let removed = missingCovers.removeValue(forKey: coverKey) != nil
        lock.unlock()
        if removed { saveMissingCovers() }
    }

    /// Never call UserDefaults while holding `lock`: setting a value posts
    /// its change notification on the calling thread, and SwiftUI's
    /// @AppStorage observer then waits for the view-graph lock — which the
    /// main thread holds while a RemoteImage body waits for `lock`. Saving
    /// on the serial disk queue, with whatever the list holds by then,
    /// also keeps saves in order.
    private func saveMissingCovers() {
        diskQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let snapshot = self.missingCovers
            self.lock.unlock()
            UserDefaults.standard.set(snapshot, forKey: Self.missingCoversKey)
        }
    }

    // MARK: - Lanes

    /// Lock held.
    private func addInterestLocked(_ key: NSString) {
        let count = (interest[key] ?? 0) + 1
        interest[key] = count
        guard count == 1, let index = lowWaiters.firstIndex(where: { $0.key == key }) else { return }
        // A background prefetch for this cover may be queued behind dozens of
        // others (the mini player warms its own cover that way just before
        // showing it). Pull it to the front for the visible view.
        var waiter = lowWaiters.remove(at: index)
        waiter.urgentSince = CFAbsoluteTimeGetCurrent()
        highWaiters.append(waiter)
        stats.notePromoted()
    }

    private func dropInterest(_ key: NSString) {
        lock.lock()
        let count = max(0, (interest[key] ?? 0) - 1)
        var demoted = false
        if count == 0 {
            interest[key] = nil
            if let index = highWaiters.firstIndex(where: { $0.key == key }) {
                // Scrolled away before its turn. Keep it at the front of the
                // background lane: it's the likeliest to be scrolled back to.
                var waiter = highWaiters.remove(at: index)
                waiter.urgentSince = nil
                lowWaiters.insert(waiter, at: 0)
                demoted = true
            }
        } else {
            interest[key] = count
        }
        lock.unlock()
        if demoted { stats.noteDemoted() }
    }

    /// Background downloads allowed at once. Navidrome resizes only a few
    /// covers at a time and queues the rest, so a burst of prefetches sent
    /// together would put every on-screen cover behind them in the server's
    /// queue (seen as 4–13 s waits on a 450 ms resize). On-screen loads can
    /// use every slot.
    private var backgroundLimit: Int {
        max(2, maxConcurrentFetches / 5)
    }

    /// Whether it holds a background slot, and how long it waited (ms) in
    /// the lane it was let out of — for a moved-up download, from when a
    /// view asked for it.
    private func acquireFetchSlot(key: NSString, high: Bool) async -> (waited: Double, background: Bool) {
        let started = CFAbsoluteTimeGetCurrent()
        let grant = await withCheckedContinuation { (cont: CheckedContinuation<Grant, Never>) in
            lock.lock()
            let urgent = high || (interest[key] ?? 0) > 0
            if activeFetches < maxConcurrentFetches, urgent || activeBackground < backgroundLimit {
                activeFetches += 1
                if !urgent { activeBackground += 1 }
                lock.unlock()
                cont.resume(returning: Grant(background: !urgent, urgentSince: urgent ? started : nil))
            } else if urgent {
                highWaiters.append(Waiter(key: key, urgentSince: started, cont: cont))
                lock.unlock()
            } else {
                lowWaiters.append(Waiter(key: key, urgentSince: nil, cont: cont))
                lock.unlock()
            }
        }
        let from = grant.background ? started : (grant.urgentSince ?? started)
        return (max(0, CFAbsoluteTimeGetCurrent() - from) * 1000, grant.background)
    }

    private func releaseFetchSlot(background: Bool) {
        lock.lock()
        activeFetches = max(0, activeFetches - 1)
        if background {
            activeBackground = max(0, activeBackground - 1)
        }
        let wake = grantSlotsLocked()
        lock.unlock()
        Self.resume(wake)
    }

    /// Call after unlocking.
    private static func resume(_ wake: [(Waiter, Bool)]) {
        for (waiter, background) in wake {
            waiter.cont.resume(returning: Grant(background: background, urgentSince: waiter.urgentSince))
        }
    }

    /// Lock held. Hands free slots to on-screen loads first, then to
    /// background ones up to their cap. Resume the returned waiters after
    /// unlocking.
    private func grantSlotsLocked() -> [(Waiter, Bool)] {
        var wake: [(Waiter, Bool)] = []
        while activeFetches < maxConcurrentFetches {
            if !highWaiters.isEmpty {
                wake.append((highWaiters.removeFirst(), false))
                activeFetches += 1
            } else if !lowWaiters.isEmpty, activeBackground < backgroundLimit {
                wake.append((lowWaiters.removeFirst(), true))
                activeFetches += 1
                activeBackground += 1
            } else {
                break
            }
        }
        return wake
    }

    // MARK: - Home / away address

    private func currentGeneration() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return baseGeneration
    }

    /// The same request at the address in use now. Views keep the URL they
    /// built, which may point at the home address after the app moved away.
    private func rebased(_ url: URL) -> URL {
        lock.lock()
        let provider = currentBase
        let bases = serverBases
        lock.unlock()
        guard let live = provider?(), !Self.sameOrigin(url, live),
              let origin = bases.first(where: { Self.url(url, isUnder: $0) }),
              var target = URLComponents(url: live, resolvingAgainstBaseURL: false),
              let source = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let originComponents = URLComponents(url: origin, resolvingAgainstBaseURL: false)
        else { return url }
        let originPath = Self.trimmedPath(originComponents.percentEncodedPath)
        let suffix = String(source.percentEncodedPath.dropFirst(originPath.count))
        target.percentEncodedPath = Self.trimmedPath(target.percentEncodedPath) + suffix
        target.percentEncodedQuery = source.percentEncodedQuery
        return target.url ?? url
    }

    private func serverAddressChanged(_ note: Notification) {
        lock.lock()
        baseGeneration += 1
        let session = _session
        let hosts = Set(hostAliases.keys)
        let provider = currentBase
        lock.unlock()
        let liveHost = (provider?()?.host
            ?? (note.userInfo?["to"] as? String).flatMap { URL(string: $0)?.host })?.lowercased()
        stats.noteAddressChange()
        // Covers still waiting on the old address would sit there until they
        // time out. Stop them; `fetch` retries them at the new one.
        session.getAllTasks { tasks in
            for task in tasks {
                guard let url = task.originalRequest?.url,
                      let host = url.host?.lowercased(),
                      host != liveHost, hosts.contains(host),
                      url.path.lowercased().contains("getcoverart")
                else { continue }
                task.cancel()
            }
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .dromeImagesShouldRetry, object: nil)
        }
    }

    private static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        a.host?.lowercased() == b.host?.lowercased()
            && a.scheme?.lowercased() == b.scheme?.lowercased()
            && effectivePort(a) == effectivePort(b)
    }

    private static func url(_ url: URL, isUnder base: URL) -> Bool {
        guard sameOrigin(url, base) else { return false }
        let basePath = trimmedPath(
            URLComponents(url: base, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? "")
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
        return basePath.isEmpty || path.hasPrefix(basePath + "/")
    }

    private static func effectivePort(_ url: URL) -> Int {
        if let port = url.port { return port }
        return url.scheme?.lowercased() == "https" ? 443 : 80
    }

    private static func trimmedPath(_ path: String) -> String {
        var trimmed = path
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed
    }

    private static func describe(_ error: Error) -> String {
        guard let urlError = error as? URLError else { return "error" }
        switch urlError.code {
        case .timedOut: return "timed out"
        case .cancelled: return "cancelled"
        case .cannotConnectToHost: return "can't connect"
        case .cannotFindHost: return "host not found"
        case .notConnectedToInternet: return "offline"
        case .networkConnectionLost: return "connection lost"
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate:
            return "TLS failed"
        default: return "URLError \(urlError.code.rawValue)"
        }
    }

    // MARK: - Requests

    private struct Request {
        /// Memory / dedupe key.
        let key: NSString
        /// What to fetch or read (file URLs lose their synthetic `?size=`).
        let resource: URL
        /// `server|id` for server covers and downloaded cover files.
        let coverKey: String?
        let coverID: String?
        let namespace: String
        /// `size=` asked of the server (or the tag on a file URL); nil is full size.
        let size: Int?
        /// Decode cap.
        let maxPixel: CGFloat
        let isFile: Bool
        let isServerCover: Bool
    }

    private func request(for url: URL) -> Request {
        let raw = url.absoluteString
        lock.lock()
        if let cached = parsedRequests[raw] {
            lock.unlock()
            return cached
        }
        let aliases = hostAliases
        let server = namespace
        lock.unlock()
        let parsed = Self.makeRequest(url, aliases: aliases, namespace: server)
        lock.lock()
        if parsedRequests.count > 4000 {
            parsedRequests.removeAll(keepingCapacity: true)
        }
        parsedRequests[raw] = parsed
        lock.unlock()
        return parsed
    }

    private static func makeRequest(_ url: URL, aliases: [String: String], namespace: String) -> Request {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let items = components?.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first(where: { $0.name == name })?.value
        }
        let size = value("size").flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil }
        // Decode at up to 2× the asked size for retina cells. The server never
        // sends more than `size`, so remote covers decode at what arrived.
        func decodeCap(_ fallback: CGFloat) -> CGFloat {
            size.map { CGFloat(min(max($0 * 2, 120), 1200)) } ?? fallback
        }
        if url.isFileURL {
            let name = url.deletingPathExtension().lastPathComponent
            let coverID = name.isEmpty ? nil : name
            var resource = url
            if components?.query != nil, var stripped = components {
                stripped.query = nil
                resource = stripped.url ?? url
            }
            return Request(
                key: url.absoluteString as NSString,
                resource: resource,
                coverKey: coverID.map { "\(namespace)|\($0)" },
                coverID: coverID,
                namespace: namespace,
                size: size,
                maxPixel: decodeCap(1200),
                isFile: true,
                isServerCover: false)
        }
        let path = url.path.lowercased()
        if path.hasSuffix("/getcoverart") || path.hasSuffix("/getcoverart.view"),
           let id = value("id"), !id.isEmpty {
            let host = url.host?.lowercased() ?? ""
            let server = aliases[host] ?? host
            return Request(
                key: coverKey(server: server, id: id, size: size ?? 0),
                resource: url,
                coverKey: "\(server)|\(id)",
                coverID: id,
                namespace: server,
                size: size,
                maxPixel: decodeCap(600),
                isFile: false,
                isServerCover: true)
        }
        return Request(
            key: url.absoluteString as NSString,
            resource: url,
            coverKey: nil,
            coverID: nil,
            namespace: "",
            size: size,
            maxPixel: decodeCap(600),
            isFile: false,
            isServerCover: false)
    }

    private static func coverKey(server: String, id: String, size: Int) -> NSString {
        "cover|\(server)|\(id)|\(size)" as NSString
    }

    // MARK: - Disk

    /// Sizes a saved cover can be scaled down from, smallest first; 0 is full size.
    private static let diskSizes = [160, 300, 400, 600, 800, 1024, 1200, 0]

    private static func diskPrefix(server: String, id: String) -> String {
        "n\(fileSafe(server))__c\(fileSafe(id))__s"
    }

    private static func diskName(server: String, id: String, size: Int) -> String {
        diskPrefix(server: server, id: id) + "\(size).img"
    }

    private static func otherDiskName(_ key: String) -> String {
        // FNV-1a: stable across launches (Swift's hashValue isn't).
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return "x" + String(hash, radix: 16) + ".img"
    }

    /// Letters, digits and "-" as is; every other UTF-8 byte as `_XX`, so two
    /// ids can never share a file name.
    private static func fileSafe(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.utf8.count)
        for byte in raw.utf8 {
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D:
                out.unicodeScalars.append(UnicodeScalar(byte))
            default:
                out += String(format: "_%02X", byte)
            }
        }
        return out
    }

    private func readDisk(_ name: String) -> Data? {
        let file = diskDirectory.appendingPathComponent(name, isDirectory: false)
        guard let data = try? Data(contentsOf: file), data.count > 24 else { return nil }
        lock.lock()
        let firstUse = touchedDiskFiles.insert(name).inserted
        if touchedDiskFiles.count > 20000 {
            touchedDiskFiles.removeAll(keepingCapacity: true)
        }
        lock.unlock()
        if firstUse {
            // Mark it used so the trim keeps covers you still see.
            diskQueue.async {
                try? FileManager.default.setAttributes(
                    [.modificationDate: Date()], ofItemAtPath: file.path)
            }
        }
        return data
    }

    private func removeDiskFile(_ name: String) {
        let file = diskDirectory.appendingPathComponent(name, isDirectory: false)
        diskQueue.async { try? FileManager.default.removeItem(at: file) }
    }

    private func writeDisk(_ data: Data, name: String) {
        guard data.count > 24, data.count < 6_000_000 else { return }
        let file = diskDirectory.appendingPathComponent(name, isDirectory: false)
        let directory = diskDirectory
        diskQueue.async { [weak self] in
            try? data.write(to: file, options: .atomic)
            guard let self else { return }
            self.diskWritesSinceTrim += 1
            if self.diskWritesSinceTrim >= 200 {
                self.diskWritesSinceTrim = 0
                Self.trimCoverDisk(directory)
            }
        }
    }

    /// Podcast and catalogue art can be multi-megabyte originals: keep a
    /// display-sized JPEG instead of the original bytes.
    private func writeOtherDisk(_ data: Data, image: UIImage, name: String) {
        guard data.count > 24 else { return }
        if data.count <= 600_000 {
            writeDisk(data, name: name)
            return
        }
        guard let cg = image.cgImage else { return }
        let alpha = cg.alphaInfo
        guard alpha == .none || alpha == .noneSkipFirst || alpha == .noneSkipLast else { return }
        diskQueue.async { [weak self] in
            guard let jpeg = image.jpegData(compressionQuality: 0.86) else { return }
            self?.writeDisk(jpeg, name: name)
        }
    }

    private func removeDiskFiles(server: String, coverID: String) {
        let prefix = Self.diskPrefix(server: server, id: coverID)
        lock.lock()
        let legacy = configuredHosts
            .filter { (hostAliases[$0.lowercased()] ?? $0.lowercased()) == server }
            .map { Self.legacyPrefix(host: $0, coverID: coverID) }
        lock.unlock()
        let directory = diskDirectory
        diskQueue.async {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            for name in names where name.hasPrefix(prefix) || legacy.contains(where: { name.hasPrefix($0) }) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
        }
    }

    /// Keep roughly 300 MB / 5000 covers. Least recently used go first
    /// (reads refresh a file's date once a launch).
    private static func trimCoverDisk(_ directory: URL) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
        ) else { return }
        let ranked = files.compactMap { url -> (URL, Date, Int)? in
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return (url, values?.contentModificationDate ?? .distantPast, values?.fileSize ?? 0)
        }.sorted { $0.1 > $1.1 }
        let maxFiles = 5000
        let maxBytes = 300_000_000
        var total = ranked.reduce(0) { $0 + $1.2 }
        for (index, entry) in ranked.enumerated() {
            if index < maxFiles && total <= maxBytes { continue }
            total -= entry.2
            try? fm.removeItem(at: entry.0)
        }
    }

    // MARK: - Older disk names

    /// Older builds named files by address and decode size
    /// (`h<host>__c<id>__<2× size>.img`), so home and away never shared them
    /// and every size from 600 up landed in one `1200` file. Each old decode
    /// size maps to the biggest current size it's sure to hold.
    private static let legacySizes: [(pixels: Int, size: Int)] = [
        (320, 160), (400, 160), (600, 300), (800, 400), (1000, 400), (1200, 600),
    ]

    private static func legacySafe(_ raw: String) -> String {
        let mapped = raw.map { $0.isLetter || $0.isNumber ? $0 : "_" }
        return "\(mapped.count)_\(String(mapped))"
    }

    private static func legacyPrefix(host: String, coverID: String) -> String {
        "h\(legacySafe(host))__c\(legacySafe(coverID))__"
    }

    /// Read an old-format file and move it to the new name, so updating
    /// doesn't refetch every cover.
    private func migrateLegacyFile(_ request: Request) -> UIImage? {
        guard let id = request.coverID, let size = request.size else { return nil }
        lock.lock()
        let mayExist = legacyFilesMayExist
        let hosts = configuredHosts.filter {
            (hostAliases[$0.lowercased()] ?? $0.lowercased()) == request.namespace
        }
        lock.unlock()
        guard mayExist, !hosts.isEmpty else { return nil }
        for legacy in Self.legacySizes where legacy.size >= size {
            for host in hosts {
                let name = Self.legacyPrefix(host: host, coverID: id) + "\(legacy.pixels).img"
                let file = diskDirectory.appendingPathComponent(name, isDirectory: false)
                guard let data = try? Data(contentsOf: file), data.count > 24 else { continue }
                let maxPixel = legacy.size == size ? request.maxPixel : CGFloat(size)
                guard let image = Self.downsampledImage(data: data, maxPixel: maxPixel) else {
                    diskQueue.async { try? FileManager.default.removeItem(at: file) }
                    continue
                }
                let target = diskDirectory.appendingPathComponent(
                    Self.diskName(server: request.namespace, id: id, size: legacy.size),
                    isDirectory: false)
                diskQueue.async {
                    let fm = FileManager.default
                    if fm.fileExists(atPath: target.path) {
                        try? fm.removeItem(at: file)
                    } else {
                        try? fm.moveItem(at: file, to: target)
                    }
                }
                store(image, for: request)
                return image
            }
        }
        return nil
    }

    private func scanForLegacyFiles(hosts: [String]) {
        let prefixes = hosts.map { "h" + Self.legacySafe($0) + "__" }
        let directory = diskDirectory
        diskQueue.async { [weak self] in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            let found = names.contains { name in prefixes.contains { name.hasPrefix($0) } }
            guard let self else { return }
            self.lock.lock()
            self.legacyFilesMayExist = found
            self.lock.unlock()
        }
    }

    // MARK: - Decoding

    private static func pixelSize(of image: UIImage) -> CGFloat {
        max(image.size.width, image.size.height) * image.scale
    }

    /// Smaller copy of an already decoded bitmap (no file or network).
    private static func scaled(_ image: UIImage, maxPixel: CGFloat) -> UIImage? {
        guard let cg = image.cgImage else { return nil }
        let width = CGFloat(cg.width)
        let height = CGFloat(cg.height)
        let longest = max(width, height)
        guard longest > maxPixel, longest > 0 else { return image }
        let ratio = maxPixel / longest
        let size = CGSize(
            width: max(1, (width * ratio).rounded()),
            height: max(1, (height * ratio).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        let alpha = cg.alphaInfo
        format.opaque = alpha == .none || alpha == .noneSkipFirst || alpha == .noneSkipLast
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.interpolationQuality = .high
            UIImage(cgImage: cg).draw(in: CGRect(origin: .zero, size: size))
        }
    }

    private static func downsampledImage(data: Data, maxPixel: CGFloat) -> UIImage? {
        // Empty / HTML / XML error bodies — don't ask ImageIO for a thumbnail
        // (that logs CGImageSourceCreateThumbnailAtIndex … 'n/a').
        guard data.count > 24, !Self.looksLikeNonImage(data) else { return nil }

        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary),
              CGImageSourceGetCount(source) > 0
        else {
            return UIImage(data: data)
        }

        if let type = CGImageSourceGetType(source) as String? {
            let normalized = type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalized.isEmpty || normalized == "n/a" || normalized == "public.data" {
                return UIImage(data: data)
            }
        }

        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
            return UIImage(cgImage: cgImage)
        }
        // Quiet fallback — some formats thumbnail poorly but still decode.
        return UIImage(data: data)
    }

    private static func looksLikeNonImage(_ data: Data) -> Bool {
        // '<', '{', '[' → HTML/XML/JSON error payloads from the server.
        guard let first = data.first else { return true }
        switch first {
        case 0x3C, 0x7B, 0x5B: return true
        default: return false
        }
    }

    private static func approximateCost(of image: UIImage) -> Int {
        let width = Int(image.size.width * image.scale)
        let height = Int(image.size.height * image.scale)
        return max(width * height * 4, 1)
    }
}

/// Released once, by whichever comes first: the load finishing or the
/// waiting view being cancelled.
private final class InterestToken: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false

    func release() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !released else { return false }
        released = true
        return true
    }
}

/// Per-download delegate: connection timings for the stats.
private final class ImageTaskMetrics: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let stats: ImageLoadStats
    private let lock = NSLock()
    private var collected: URLSessionTaskMetrics?

    init(stats: ImageLoadStats) {
        self.stats = stats
    }

    var metrics: URLSessionTaskMetrics? {
        lock.lock()
        defer { lock.unlock() }
        return collected
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        lock.lock()
        collected = metrics
        lock.unlock()
        stats.noteMetrics(metrics)
    }
}

/// Artwork view backed by ImageLoader, with a music-note placeholder.
struct RemoteImage: View {
    let url: URL?
    var placeholderSymbol: String = "music.note"
    /// When true, keep the last bitmap until the next cover is ready so the
    /// player never flashes the music-note placeholder.
    var holdImageWhileLoading: Bool = false
    /// `.utility` for art that's on screen but can wait its turn, e.g. tiles
    /// far down an eager grid. They still load, behind everything urgent.
    /// Raising it while loading (the tile scrolled into view) moves the
    /// download up to the on-screen lane.
    var priority: TaskPriority = .userInitiated

    @State private var image: UIImage?
    @State private var loadedURL: URL?
    /// The note only appears when there is no art to fetch, or the fetch failed.
    /// A fast load should fill the tile before that icon is ever drawn.
    @State private var failedURL: URL?
    /// Bumped when the app reaches the server again (e.g. home ↔ away switch)
    /// so tiles that came up empty try once more.
    @State private var retry = 0

    private struct LoadID: Equatable {
        let url: URL?
        let retry: Int
        let priority: TaskPriority
    }

    var body: some View {
        // Prefer state, but fall back to the memory cache on the first frame so a
        // remount (e.g. dismiss gesture tree churn) never flashes the placeholder.
        let displayed = image ?? url.flatMap { ImageLoader.shared.previewImage(for: $0) }
        ZStack {
            Rectangle()
                .fill(Color(white: 0.16))
            if let displayed {
                Image(uiImage: displayed)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            } else if url == nil || failedURL == url {
                Image(systemName: placeholderSymbol)
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
        }
        .clipped()
        .contentShape(Rectangle())
        .onAppear { applyURL(url, preferKeepExisting: true) }
        .onChange(of: url) { _, newURL in
            applyURL(newURL, preferKeepExisting: holdImageWhileLoading)
        }
        .onReceive(NotificationCenter.default.publisher(for: .dromeImagesShouldRetry)) { _ in
            guard url != nil, loadedURL != url else { return }
            failedURL = nil
            retry += 1
        }
        .task(id: LoadID(url: url, retry: retry, priority: priority)) {
            guard let url else { return }
            if loadedURL == url, image != nil { return }
            if let preview = ImageLoader.shared.previewImage(for: url), image == nil || loadedURL != url {
                image = preview
                failedURL = nil
                if ImageLoader.shared.cachedImage(for: url) != nil {
                    loadedURL = url
                    ImageLoader.shared.stats.noteVisibleRequest(memoryHit: true)
                    return
                }
            }
            if ImageLoader.shared.cachedImage(for: url) != nil {
                ImageLoader.shared.stats.noteVisibleRequest(memoryHit: true)
                return
            }
            if let loaded = await ImageLoader.shared.image(for: url, priority: priority) {
                guard !Task.isCancelled else { return }
                if self.url == url {
                    image = loaded
                    loadedURL = url
                    failedURL = nil
                }
            } else if !Task.isCancelled, self.url == url, image == nil {
                failedURL = url
            }
        }
    }

    /// Sync cache hit immediately so strip rotations never flash the wrong art
    /// or an empty placeholder for a frame.
    private func applyURL(_ newURL: URL?, preferKeepExisting: Bool) {
        guard let newURL else {
            if !preferKeepExisting {
                image = nil
                loadedURL = nil
            }
            return
        }
        if loadedURL == newURL, image != nil { return }
        if let cached = ImageLoader.shared.previewImage(for: newURL) {
            image = cached
            if ImageLoader.shared.cachedImage(for: newURL) != nil {
                loadedURL = newURL
                ImageLoader.shared.stats.noteVisibleRequest(memoryHit: true)
            }
            return
        }
        if !preferKeepExisting {
            image = nil
            loadedURL = nil
        }
    }
}
