#if os(iOS) || os(macOS)
import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Settings → Diagnostics → Image loading: live artwork stats, a server
/// speed test, and a few knobs, so slow covers can be pinned on the server,
/// the network or the app.
struct ImageDiagnosticsView: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var snapshot = ImageLoader.shared.statsSnapshot()
    @State private var diskFiles: Int?
    @State private var diskBytes: Int64 = 0
    @State private var speedLines: [String] = []
    @State private var testing = false
    @State private var parallel = ImageLoader.shared.parallelLoads
    @State private var showCopied = false
    @State private var confirmClear = false

    var body: some View {
        List {
            // First, so it stays put while the sections below grow.
            Section {
                Button {
                    UIPasteboard.general.string = reportText()
                    showCopied = true
                } label: {
                    Label("Copy image report", systemImage: "doc.on.clipboard")
                }
                .fontWeight(.semibold)
                .accessibilityIdentifier("drome.imageDiagnostics.copy")
            } footer: {
                Text("Use the app normally for a bit, then copy this and paste it into chat.")
            }
            .listRowBackground(DromeTheme.elevated)

            Section {
                row("Wait for on-screen art", snapshot.visible.summary)
                row("Slower than 1 second", "\(snapshot.visibleOverOneSecond)")
                row("Already in memory", snapshot.visibleMemoryRate)
                row("Downloading", "\(snapshot.activeDownloads) of \(snapshot.downloadLimit) · background \(snapshot.activeBackground) of \(snapshot.backgroundLimit)")
                row("Queued", "\(snapshot.waitingOnScreen) on screen · \(snapshot.waitingBackground) in background")
            } header: {
                Text("Right now")
            } footer: {
                Text("Waits count pictures that weren't already in memory, over the last 300.")
            }
            .listRowBackground(DromeTheme.elevated)

            Section {
                ForEach(ImageLoadStats.Source.allCases, id: \.self) { source in
                    row(source.label, snapshot.share(source))
                }
            } header: {
                Text("Where pictures came from")
            } footer: {
                Text("Scaled means a smaller size was made on the phone from a bigger copy it already had, instead of asking the server.")
            }
            .listRowBackground(DromeTheme.elevated)

            Section {
                row("Turn wait, on screen", snapshot.queueWaitOnScreen.summary)
                row("Turn wait, background", snapshot.queueWaitBackground.summary)
                row("Server response (first byte)", snapshot.server.summary)
                row("Whole download", snapshot.network.summary)
                row("Decoding", snapshot.decode.summary)
                row("Protocol", snapshot.protocolSummary)
                row("Connections", snapshot.reuseSummary)
                row("New connection setup", snapshot.connect.summary)
                row("Downloaded", ByteCountFormatter.string(fromByteCount: snapshot.bytes, countStyle: .file))
                row("Problems", "\(snapshot.badResponses) bad replies · \(snapshot.unreachable) unreachable")
                if snapshot.knownMissing > 0 || snapshot.skippedMissing > 0 {
                    row("Covers the server lacks", "\(snapshot.knownMissing) · \(snapshot.skippedMissing) trips skipped")
                }
                if snapshot.addressChanges > 0 {
                    row("Home ↔ away switches", "\(snapshot.addressChanges) (\(snapshot.addressRetries) retried)")
                }
                if let problem = snapshot.lastProblem {
                    Text("Last problem: \(problem)")
                        .font(.caption)
                        .foregroundStyle(DromeTheme.muted)
                }
            } header: {
                Text("Server and network")
            } footer: {
                Text("Turn wait is time spent queued on the phone before asking the server. Background downloads (covers fetched ahead of time) take turns a few at a time on purpose, so a small server isn't swamped. A cover the server fails on two separate occasions skips the server for 12 hours and shows Deezer or iTunes art when there is some; Clear image cache resets that.")
            }
            .listRowBackground(DromeTheme.elevated)

            if !snapshot.bySize.isEmpty {
                Section {
                    ForEach(snapshot.bySize) { size in
                        row(size.label, "×\(size.count) · \(ImageLoadStats.Percentiles.ms(size.median)) · \(Int(size.averageKB.rounded())) KB")
                    }
                } header: {
                    Text("Downloads by size")
                } footer: {
                    Text("Navidrome resizes each cover once per size and then serves it from its cache, so fewer sizes means more fast hits.")
                }
                .listRowBackground(DromeTheme.elevated)
            }

            if !snapshot.slow.isEmpty {
                Section {
                    ForEach(snapshot.slow.prefix(10)) { load in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(ImageLoadStats.Percentiles.ms(load.total)) · \(load.size.map { "\($0) px" } ?? "full size") · \(load.background ? "background" : "on screen") · \(load.outcome)")
                                .font(.subheadline.weight(.semibold))
                            Text(slowDetail(load))
                                .font(.caption)
                                .foregroundStyle(DromeTheme.muted)
                        }
                    }
                } header: {
                    Text("Slow loads (over 1 second)")
                } footer: {
                    Text("Background loads only show up here when the download itself was slow, not for waiting their turn.")
                }
                .listRowBackground(DromeTheme.elevated)
            }

            Section {
                Button {
                    runSpeedTest()
                } label: {
                    HStack {
                        Label("Run cover speed test", systemImage: "speedometer")
                        Spacer()
                        if testing { ProgressView() }
                    }
                }
                .disabled(testing)
                ForEach(Array(speedLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(dynamicTypeSize.isAccessibilitySize ? .body : .caption, design: .monospaced))
                        .textSelection(.enabled)
                }
            } header: {
                Text("Speed test")
            } footer: {
                Text("Fetches 8 random album covers from your server: once at an odd size it has never made (a fresh resize), again from its cache, then all 8 at once. It only reads.")
            }
            .listRowBackground(DromeTheme.elevated)

            Section {
                Picker("Downloads at once", selection: $parallel) {
                    ForEach(ImageLoader.parallelLoadChoices, id: \.self) { value in
                        Text("\(value)").tag(value)
                    }
                }
                row("Saved on this phone", diskSummary)
                Button {
                    ImageLoader.shared.stats.reset()
                    refresh()
                } label: {
                    Label("Reset stats", systemImage: "arrow.counterclockwise")
                }
                Button(role: .destructive) {
                    confirmClear = true
                } label: {
                    Label("Clear image cache", systemImage: "trash")
                }
            } header: {
                Text("Tools")
            } footer: {
                Text("Fewer downloads at once can help a small server that resizes covers one at a time. Clearing the cache makes every cover come from the server again, which is handy for timing a cold start.")
            }
            .listRowBackground(DromeTheme.elevated)
        }
        .settingsListPage()
        .navigationTitle("Image loading")
        .accessibilityIdentifier("drome.imageDiagnostics.screen")
        .onChange(of: parallel) { _, value in
            ImageLoader.shared.setParallelLoads(value)
        }
        .task {
            while !Task.isCancelled {
                refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .task { await refreshDisk() }
        .alert("Image report copied", isPresented: $showCopied) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Paste the whole block into chat.")
        }
        .confirmationDialog("Clear every saved cover?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear image cache", role: .destructive) {
                ImageLoader.shared.clearAllCaches()
                Task {
                    try? await Task.sleep(for: .milliseconds(400))
                    await refreshDisk()
                }
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        LabeledContent(title) {
            Text(value)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
        }
    }

    private var diskSummary: String {
        guard let diskFiles else { return "…" }
        return "\(diskFiles) files · \(ByteCountFormatter.string(fromByteCount: diskBytes, countStyle: .file))"
    }

    private func slowDetail(_ load: ImageLoadStats.SlowLoad) -> String {
        let ms = ImageLoadStats.Percentiles.ms
        var parts = ["waited \(ms(load.waited))"]
        if let server = load.server { parts.append("server \(ms(server))") }
        parts.append("\(load.bytes / 1024) KB")
        if let proto = load.networkProtocol { parts.append(proto) }
        if let reused = load.reused { parts.append(reused ? "reused connection" : "new connection") }
        parts.append(load.host)
        parts.append(load.when.formatted(date: .omitted, time: .standard))
        return parts.joined(separator: " · ")
    }

    private func refresh() {
        snapshot = ImageLoader.shared.statsSnapshot()
    }

    private func refreshDisk() async {
        let usage = await ImageLoader.shared.diskUsage()
        diskFiles = usage.files
        diskBytes = usage.bytes
    }

    private func runSpeedTest() {
        testing = true
        speedLines = ["Testing…"]
        let session = self.session
        Task {
            let lines = await CoverSpeedTest.run(session: session) { progress in
                speedLines = progress
            }
            speedLines = lines
            testing = false
        }
    }

    private func reportText() -> String {
        var lines = ["=== DROME IMAGE REPORT ===", "Generated: \(Date().formatted(date: .abbreviated, time: .standard))"]
        let base = session.client.baseURL
        let address = base == session.account.homeURL ? "home" : "away"
        lines.append("Server: \(base.host ?? "?") (\(address)); LAN host: \(PlaybackPreferences.isLocalNetworkHost(base.host))")
        lines.append("Saved on phone: \(diskSummary)")
        lines.append(contentsOf: snapshot.reportLines)
        if !speedLines.isEmpty, !testing {
            lines.append("--- Speed test ---")
            lines.append(contentsOf: speedLines)
        }
        lines.append("=== END IMAGE REPORT ===")
        return lines.joined(separator: "\n")
    }
}

/// Times the server's cover pipeline directly, bypassing every cache.
enum CoverSpeedTest {
    private struct Sample {
        var ms: Double
        var firstByte: Double?
        var bytes: Int
        var networkProtocol: String?
        var reused: Bool?
        var ok: Bool
    }

    @MainActor
    static func run(session: AppSession, progress: @escaping @MainActor ([String]) -> Void) async -> [String] {
        let client = session.client
        let base = client.baseURL
        let address = base == session.account.homeURL ? "home" : "away"
        var lines = ["Server: \(base.host ?? "?") (\(address))"]
        progress(lines + ["Pinging…"])

        // Ping on the image connections: the API ones can be busy with a
        // library sync, which would make the network look slower than it is.
        let urlSession = ImageLoader.shared.session
        guard let pingURL = client.endpointURL("ping.view") else {
            lines.append("Couldn't build a request for this server.")
            return lines
        }
        let pingSample = await fetch(pingURL, session: urlSession)
        guard pingSample.ok else {
            lines.append("Ping failed after \(ms(pingSample.ms)).")
            return lines
        }
        let ping = pingSample.ms
        lines.append("Ping (round trip to the server): \(ms(ping))")
        progress(lines + ["Picking covers…"])

        let albums = (try? await client.albumList(type: .random, size: 8)) ?? []
        var seen = Set<String>()
        let ids = albums.map { $0.coverArt ?? $0.id }.filter { seen.insert($0).inserted }
        guard !ids.isEmpty else {
            lines.append("No albums came back to test with.")
            return lines
        }
        // An odd size between 301 and 397 is never one the app asks for, so the
        // server has to resize it fresh.
        let coldSize = 301 + 2 * Int.random(in: 0..<49)
        let coldURLs = ids.compactMap { client.coverArtURL(id: $0, size: coldSize, preferFullSize: true) }
        let gridURLs = ids.compactMap { client.coverArtURL(id: $0, size: 300, preferFullSize: true) }

        progress(lines + ["Fresh resizes (\(coldURLs.count))…"])
        var cold: [Sample] = []
        for url in coldURLs { cold.append(await fetch(url, session: urlSession)) }
        progress(lines + ["From the server's cache…"])
        var warm: [Sample] = []
        for url in coldURLs { warm.append(await fetch(url, session: urlSession)) }
        progress(lines + ["All at once…"])
        let parallelStart = CFAbsoluteTimeGetCurrent()
        let parallel = await withTaskGroup(of: Sample.self) { group in
            for url in coldURLs {
                group.addTask { await fetch(url, session: urlSession) }
            }
            var all: [Sample] = []
            for await sample in group { all.append(sample) }
            return all
        }
        let parallelTotal = (CFAbsoluteTimeGetCurrent() - parallelStart) * 1000
        progress(lines + ["At the grid size (300)…"])
        var grid: [Sample] = []
        for url in gridURLs { grid.append(await fetch(url, session: urlSession)) }

        let failures = (cold + warm + parallel + grid).filter { !$0.ok }.count
        let protocols = Set((cold + warm).compactMap(\.networkProtocol)).sorted().joined(separator: ", ")
        let fresh = (cold + warm + parallel + grid).filter { $0.reused == false }.count
        lines.append("Protocol: \(protocols.isEmpty ? "?" : protocols) · new connections: \(fresh)")
        let coldMedian = median(cold.filter(\.ok).map(\.ms))
        let warmMedian = median(warm.filter(\.ok).map(\.ms))
        let warmTotal = warm.filter(\.ok).map(\.ms).reduce(0, +)
        lines.append("Fresh resize (size \(coldSize)): \(ms(coldMedian)) median · slowest \(ms(cold.map(\.ms).max() ?? 0))")
        lines.append("From server cache: \(ms(warmMedian)) median · first byte \(ms(median(warm.compactMap(\.firstByte))))")
        lines.append("\(parallel.count) at once (cached): \(ms(parallelTotal)) total vs \(ms(warmTotal)) one by one")
        let gridMedian = median(grid.filter(\.ok).map(\.ms))
        let averageKB = grid.isEmpty ? 0 : grid.map(\.bytes).reduce(0, +) / grid.count / 1024
        lines.append("At 300 px (grids, genre tiles): \(ms(gridMedian)) median · \(averageKB) KB each")
        if failures > 0 {
            lines.append("Failed requests: \(failures)")
        }

        // One-line reading of the numbers.
        if coldMedian > 300, coldMedian > warmMedian * 2.5 {
            lines.append("Reading: resizing on the server is the slow part. Shared sizes and the phone's cover cache matter most here.")
        } else if warmMedian > 200, warmMedian > ping * 2 {
            lines.append("Reading: covers are slow even from the server's cache, so bandwidth or a proxy in between is the slow part.")
        } else if parallel.count > 1, parallelTotal > warmTotal * 0.7 {
            lines.append("Reading: the server answers covers one at a time. Try fewer downloads at once.")
        } else {
            lines.append("Reading: the server and network look quick.")
        }
        return lines
    }

    private static func fetch(_ url: URL, session: URLSession) async -> Sample {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let delegate = MetricsCapture()
        let start = CFAbsoluteTimeGetCurrent()
        do {
            let (data, response) = try await session.data(for: request, delegate: delegate)
            let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let transaction = delegate.metrics?.transactionMetrics.last
            var firstByte: Double?
            if let sent = transaction?.requestStartDate, let first = transaction?.responseStartDate {
                firstByte = first.timeIntervalSince(sent) * 1000
            }
            return Sample(
                ms: elapsed, firstByte: firstByte, bytes: data.count,
                networkProtocol: transaction?.networkProtocolName,
                reused: transaction?.isReusedConnection,
                ok: (200..<300).contains(status) && data.count > 24)
        } catch {
            return Sample(
                ms: (CFAbsoluteTimeGetCurrent() - start) * 1000, firstByte: nil, bytes: 0,
                networkProtocol: nil, reused: nil, ok: false)
        }
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

    private static func ms(_ value: Double) -> String {
        ImageLoadStats.Percentiles.ms(value)
    }

    private final class MetricsCapture: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var collected: URLSessionTaskMetrics?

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
        }
    }
}
#endif
