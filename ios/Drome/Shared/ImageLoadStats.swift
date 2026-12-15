import Foundation

/// Counters and timings behind Settings → Diagnostics → Image loading.
/// Thread-safe; `ImageLoader` records into it from any thread.
final class ImageLoadStats: @unchecked Sendable {
    /// Where a picture came from.
    enum Source: String, CaseIterable {
        /// Exact size already decoded in memory.
        case memory
        /// Scaled down from a bigger copy already in memory.
        case memoryScaled
        /// Exact size saved on disk.
        case disk
        /// Scaled down from a bigger copy saved on disk.
        case diskScaled
        /// Saved by an older build, moved to the new name.
        case migrated
        /// A downloaded song's cover file.
        case localFile
        /// Fetched from the server.
        case network
        /// Deezer / iTunes art because the server had none.
        case standIn

        var label: String {
            switch self {
            case .memory: return "Memory"
            case .memoryScaled: return "Scaled from memory"
            case .disk: return "Disk"
            case .diskScaled: return "Scaled from disk"
            case .migrated: return "Old disk copy"
            case .localFile: return "Downloaded cover"
            case .network: return "Server"
            case .standIn: return "Stand-in art"
            }
        }
    }

    struct Percentiles {
        var count = 0
        var p50: Double = 0
        var p90: Double = 0
        var max: Double = 0

        var summary: String {
            guard count > 0 else { return "—" }
            return "\(Self.ms(p50)) · p90 \(Self.ms(p90))"
        }

        static func ms(_ value: Double) -> String {
            if value >= 1000 { return String(format: "%.1f s", value / 1000) }
            return "\(Int(value.rounded())) ms"
        }
    }

    struct SizeRow: Identifiable {
        /// Requested `size=`; 0 is full size, -1 anything that isn't a server cover.
        let size: Int
        let count: Int
        let median: Double
        let averageKB: Double
        var id: Int { size }

        var label: String {
            switch size {
            case -1: return "Other art"
            case 0: return "Full size"
            default: return "\(size) px"
            }
        }
    }

    struct SlowLoad: Identifiable {
        let id: Int
        let when: Date
        let cover: String
        let size: Int?
        let host: String
        /// A prefetch or scrolled-away row, not something on screen.
        let background: Bool
        let waited: Double
        let server: Double?
        let total: Double
        let bytes: Int
        let outcome: String
        let networkProtocol: String?
        let reused: Bool?
    }

    struct Snapshot {
        var since = Date()
        /// `image(for:)` calls from views on screen.
        var visibleRequests = 0
        var visibleMemoryHits = 0
        var prefetches = 0
        /// Every picture handed back, by where it came from.
        var sources: [Source: Int] = [:]
        /// Server answered with something that isn't a picture (kept failed).
        var badResponses = 0
        /// Timed out / couldn't connect (retried next time it's asked for).
        var unreachable = 0
        /// Server round trips skipped for covers it keeps answering without a picture.
        var skippedMissing = 0
        /// Retried at the new address after the app switched home ↔ away.
        var addressRetries = 0
        var addressChanges = 0
        /// Moved ahead of background loads when a view asked for it.
        var promoted = 0
        /// Scrolled away before its turn, so moved behind on-screen loads.
        var demoted = 0
        var bytes: Int64 = 0
        /// Time until an on-screen view got its picture (memory misses only).
        var visible = Percentiles()
        var visibleOverOneSecond = 0
        /// Waiting for a free download slot, for something on screen (from
        /// when a view asked for it).
        var queueWaitOnScreen = Percentiles()
        /// Waiting for a background slot. Long waits here are by design:
        /// prefetches queue behind each other so the server isn't swamped.
        var queueWaitBackground = Percentiles()
        /// Request sent → first byte back (server work + one round trip).
        var server = Percentiles()
        /// Whole download.
        var network = Percentiles()
        var decode = Percentiles()
        /// Setting up a new connection (DNS + TCP + TLS).
        var connect = Percentiles()
        var protocols: [String: Int] = [:]
        var reusedConnections = 0
        var newConnections = 0
        var bySize: [SizeRow] = []
        var slow: [SlowLoad] = []
        var lastProblem: String?

        // Filled by `ImageLoader`.
        var activeDownloads = 0
        var activeBackground = 0
        var downloadLimit = 0
        var backgroundLimit = 0
        var waitingOnScreen = 0
        var waitingBackground = 0
        var inFlight = 0
        /// Covers the server has failed on separate occasions (skipped for now).
        var knownMissing = 0

        var totalServed: Int { sources.values.reduce(0, +) }

        func share(_ source: Source) -> String {
            let total = totalServed
            guard total > 0 else { return "—" }
            let count = sources[source] ?? 0
            return "\(count) (\(Int((Double(count) / Double(total) * 100).rounded()))%)"
        }

        var visibleMemoryRate: String {
            guard visibleRequests > 0 else { return "—" }
            return "\(Int((Double(visibleMemoryHits) / Double(visibleRequests) * 100).rounded()))%"
        }

        var protocolSummary: String {
            guard !protocols.isEmpty else { return "—" }
            return protocols.sorted { $0.value > $1.value }
                .map { "\($0.key) \($0.value)" }
                .joined(separator: ", ")
        }

        var reuseSummary: String {
            let total = reusedConnections + newConnections
            guard total > 0 else { return "—" }
            return "\(Int((Double(reusedConnections) / Double(total) * 100).rounded()))% reused (\(newConnections) new)"
        }

        /// Plain-text block for the Diagnostics report.
        var reportLines: [String] {
            let age = Int(Date().timeIntervalSince(since))
            var lines: [String] = []
            lines.append("Window: last \(age / 60)m \(age % 60)s")
            lines.append("On-screen requests: \(visibleRequests), memory hits \(visibleMemoryRate)")
            lines.append("On-screen wait (memory misses): \(visible.summary), max \(Percentiles.ms(visible.max)), over 1 s: \(visibleOverOneSecond)")
            let sourceLine = Source.allCases
                .compactMap { source -> String? in
                    guard let count = sources[source], count > 0 else { return nil }
                    return "\(source.rawValue) \(count)"
                }
                .joined(separator: ", ")
            lines.append("Served from: \(sourceLine.isEmpty ? "—" : sourceLine)")
            lines.append("Downloads: active \(activeDownloads)/\(downloadLimit) (background \(activeBackground)/\(backgroundLimit)), waiting on-screen \(waitingOnScreen), background \(waitingBackground), in flight \(inFlight)")
            lines.append("Slot wait on-screen \(queueWaitOnScreen.summary) · background \(queueWaitBackground.summary)")
            lines.append("Server \(server.summary) · download \(network.summary) · decode \(decode.summary)")
            lines.append("Connections: \(protocolSummary); \(reuseSummary); connect \(connect.summary)")
            lines.append("Downloaded \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)); prefetches \(prefetches); promoted \(promoted), demoted \(demoted)")
            lines.append("Problems: bad responses \(badResponses), unreachable \(unreachable), address retries \(addressRetries) (address changes \(addressChanges))")
            lines.append("Known missing covers: \(knownMissing), server trips skipped \(skippedMissing)")
            if let lastProblem { lines.append("Last problem: \(lastProblem)") }
            if !bySize.isEmpty {
                lines.append("By size: " + bySize.map {
                    "\($0.label) ×\($0.count) \(Percentiles.ms($0.median)) \(Int($0.averageKB.rounded())) KB"
                }.joined(separator: " | "))
            }
            for load in slow.prefix(8) {
                lines.append(SlowLoad.line(load))
            }
            return lines
        }
    }

    // MARK: - Recording

    private let lock = NSLock()
    private var snapshotState = Snapshot()
    private var visibleSamples = Ring(capacity: 300)
    private var onScreenWaitSamples = Ring(capacity: 300)
    private var backgroundWaitSamples = Ring(capacity: 300)
    private var serverSamples = Ring(capacity: 300)
    private var networkSamples = Ring(capacity: 300)
    private var decodeSamples = Ring(capacity: 300)
    private var connectSamples = Ring(capacity: 120)
    private var sizeSamples: [Int: (count: Int, bytes: Int, ms: Ring)] = [:]
    private var slow: [SlowLoad] = []
    private var nextSlowID = 0
    private var lastSlowLog = Date.distantPast

    func reset() {
        lock.lock()
        snapshotState = Snapshot()
        visibleSamples = Ring(capacity: 300)
        onScreenWaitSamples = Ring(capacity: 300)
        backgroundWaitSamples = Ring(capacity: 300)
        serverSamples = Ring(capacity: 300)
        networkSamples = Ring(capacity: 300)
        decodeSamples = Ring(capacity: 300)
        connectSamples = Ring(capacity: 120)
        sizeSamples = [:]
        slow = []
        lock.unlock()
    }

    func noteVisibleRequest(memoryHit: Bool) {
        lock.lock()
        snapshotState.visibleRequests += 1
        if memoryHit {
            snapshotState.visibleMemoryHits += 1
            snapshotState.sources[.memory, default: 0] += 1
        }
        lock.unlock()
    }

    func noteVisibleWait(ms: Double) {
        lock.lock()
        visibleSamples.append(ms)
        if ms > 1000 { snapshotState.visibleOverOneSecond += 1 }
        lock.unlock()
    }

    func note(_ source: Source, decodeMs: Double? = nil) {
        lock.lock()
        snapshotState.sources[source, default: 0] += 1
        if let decodeMs { decodeSamples.append(decodeMs) }
        lock.unlock()
    }

    func notePrefetch() {
        lock.lock()
        snapshotState.prefetches += 1
        lock.unlock()
    }

    func notePromoted() {
        lock.lock()
        snapshotState.promoted += 1
        lock.unlock()
    }

    func noteDemoted() {
        lock.lock()
        snapshotState.demoted += 1
        lock.unlock()
    }

    func noteAddressChange() {
        lock.lock()
        snapshotState.addressChanges += 1
        lock.unlock()
    }

    func noteAddressRetry() {
        lock.lock()
        snapshotState.addressRetries += 1
        lock.unlock()
    }

    func noteBadResponse(_ reason: String) {
        lock.lock()
        snapshotState.badResponses += 1
        snapshotState.lastProblem = reason
        lock.unlock()
    }

    func noteUnreachable(_ reason: String) {
        lock.lock()
        snapshotState.unreachable += 1
        snapshotState.lastProblem = reason
        lock.unlock()
    }

    func noteSkippedMissing() {
        lock.lock()
        snapshotState.skippedMissing += 1
        lock.unlock()
    }

    /// Per-connection timings, from `URLSessionTaskMetrics`.
    func noteMetrics(_ metrics: URLSessionTaskMetrics) {
        guard let transaction = metrics.transactionMetrics.last(where: { $0.resourceFetchType == .networkLoad })
            ?? metrics.transactionMetrics.last
        else { return }
        lock.lock()
        defer { lock.unlock() }
        if let name = transaction.networkProtocolName, !name.isEmpty {
            snapshotState.protocols[name, default: 0] += 1
        }
        if transaction.isReusedConnection {
            snapshotState.reusedConnections += 1
        } else {
            snapshotState.newConnections += 1
            if let start = transaction.connectStartDate, let end = transaction.connectEndDate {
                connectSamples.append(end.timeIntervalSince(start) * 1000)
            }
        }
        if let sent = transaction.requestStartDate, let first = transaction.responseStartDate {
            serverSamples.append(max(0, first.timeIntervalSince(sent) * 1000))
        }
    }

    /// One finished download (picture or not).
    func noteDownload(
        cover: String,
        size: Int?,
        isServerCover: Bool,
        host: String,
        background: Bool,
        waited: Double,
        network: Double,
        decode: Double?,
        bytes: Int,
        outcome: String,
        metrics: URLSessionTaskMetrics?
    ) {
        let transaction = metrics?.transactionMetrics.last
        let server: Double? = {
            guard let sent = transaction?.requestStartDate,
                  let first = transaction?.responseStartDate else { return nil }
            return max(0, first.timeIntervalSince(sent) * 1000)
        }()
        let total = waited + network + (decode ?? 0)
        // A prefetch waiting its turn is by design; only its own download
        // time can make it a slow load.
        let slowness = background ? network + (decode ?? 0) : total
        let sizeKey = isServerCover ? (size ?? 0) : -1
        var logLine: String?
        lock.lock()
        snapshotState.bytes += Int64(bytes)
        if background {
            backgroundWaitSamples.append(waited)
        } else {
            onScreenWaitSamples.append(waited)
        }
        networkSamples.append(network)
        if let decode { decodeSamples.append(decode) }
        var bucket = sizeSamples[sizeKey] ?? (0, 0, Ring(capacity: 100))
        bucket.count += 1
        bucket.bytes += bytes
        bucket.ms.append(network)
        sizeSamples[sizeKey] = bucket
        if slowness > 1000 {
            nextSlowID += 1
            let load = SlowLoad(
                id: nextSlowID, when: Date(), cover: cover, size: size, host: host,
                background: background, waited: waited, server: server, total: total,
                bytes: bytes, outcome: outcome,
                networkProtocol: transaction?.networkProtocolName,
                reused: transaction?.isReusedConnection)
            slow.insert(load, at: 0)
            if slow.count > 25 { slow.removeLast(slow.count - 25) }
            // Leave a trail in the event log for the worst ones, without flooding it.
            if slowness > 3000, Date().timeIntervalSince(lastSlowLog) > 10 {
                lastSlowLog = Date()
                logLine = "slow cover: " + SlowLoad.line(load)
            }
        }
        lock.unlock()
        if let logLine { DromeDiagnostics.logNetwork(logLine) }
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        var copy = snapshotState
        copy.visible = visibleSamples.percentiles()
        copy.queueWaitOnScreen = onScreenWaitSamples.percentiles()
        copy.queueWaitBackground = backgroundWaitSamples.percentiles()
        copy.server = serverSamples.percentiles()
        copy.network = networkSamples.percentiles()
        copy.decode = decodeSamples.percentiles()
        copy.connect = connectSamples.percentiles()
        copy.bySize = sizeSamples
            .map { key, value in
                SizeRow(
                    size: key,
                    count: value.count,
                    median: value.ms.percentiles().p50,
                    averageKB: value.count > 0 ? Double(value.bytes) / Double(value.count) / 1024 : 0)
            }
            .sorted { $0.count > $1.count }
        copy.slow = slow
        return copy
    }

    /// Fixed-size buffer of the latest samples.
    private struct Ring {
        let capacity: Int
        private var values: [Double] = []
        private var next = 0

        init(capacity: Int) {
            self.capacity = capacity
            values.reserveCapacity(capacity)
        }

        mutating func append(_ value: Double) {
            if values.count < capacity {
                values.append(value)
            } else {
                values[next] = value
            }
            next = (next + 1) % capacity
        }

        func percentiles() -> Percentiles {
            guard !values.isEmpty else { return Percentiles() }
            let sorted = values.sorted()
            func at(_ fraction: Double) -> Double {
                sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * fraction).rounded()))]
            }
            return Percentiles(count: sorted.count, p50: at(0.5), p90: at(0.9), max: sorted[sorted.count - 1])
        }
    }
}

extension ImageLoadStats.SlowLoad {
    static func line(_ load: ImageLoadStats.SlowLoad) -> String {
        let ms = ImageLoadStats.Percentiles.ms
        var parts = [
            ms(load.total),
            load.size.map { "size \($0)" } ?? "full",
            load.background ? "background" : "on screen",
            "waited \(ms(load.waited))",
        ]
        if let server = load.server { parts.append("server \(ms(server))") }
        parts.append("\(load.bytes / 1024) KB")
        if let proto = load.networkProtocol { parts.append(proto) }
        if let reused = load.reused { parts.append(reused ? "reused" : "new conn") }
        parts.append(load.outcome)
        parts.append(load.host)
        parts.append(String(load.cover.prefix(18)))
        return parts.joined(separator: " · ")
    }
}
