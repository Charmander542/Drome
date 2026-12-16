import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// A podcast episode kept on the phone for offline listening.
struct PodcastDownload: Codable, Hashable, Identifiable {
    var key: String
    var episode: PodcastEpisode
    var showTitle: String?
    var showImageURL: URL?
    /// Audio file in the downloads folder, once finished.
    var fileName: String?
    /// Saved artwork (episode art, else show art) so rows draw offline.
    var artFileName: String?
    var fileSize: Int64
    var addedAt: Date
    var finishedAt: Date?
    var failed: Bool

    var id: String { key }
    var isDone: Bool { fileName != nil && finishedAt != nil }
}

/// Live download fractions, apart from the manager so episode lists don't
/// redraw on every progress tick.
@MainActor
final class PodcastDownloadProgress: ObservableObject {
    @Published private(set) var values: [String: Double] = [:]

    func set(_ key: String, fraction: Double) {
        values[key] = fraction
    }

    func remove(_ key: String) {
        values[key] = nil
    }
}

/// Saves podcast episodes for offline listening. Uses its own background
/// URLSession so a long episode keeps downloading with the app suspended.
/// Files live in Application Support/Drome/PodcastDownloads/ next to a small
/// JSON index; `PodcastPlayer` plays the local file when there is one.
@MainActor
final class PodcastDownloadManager: ObservableObject {
    enum State: Equatable {
        case none
        case downloading
        case downloaded
        case failed
    }

    nonisolated static let sessionIdentifier = "com.drome.app.podcast-downloads"
    /// Same CoreMedia-style agent the player streams with; some podcast CDNs
    /// refuse unknown clients.
    nonisolated static let userAgent = "AppleCoreMedia/1.0.0 (Boop; like iPhone; podcast)"

    @Published private(set) var items: [String: PodcastDownload] = [:]
    let progress = PodcastDownloadProgress()

    let directory: URL
    private let indexURL: URL
    private var session: URLSession!
    private let sessionDelegate = PodcastDownloadSessionDelegate()
    private var tasks: [String: URLSessionDownloadTask] = [:]

    init() {
        directory = Self.makeDirectory()
        indexURL = directory.appendingPathComponent("downloads.json")
        items = Self.loadIndex(from: indexURL)

        sessionDelegate.manager = self
        sessionDelegate.directory = directory
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        session = URLSession(configuration: config, delegate: sessionDelegate, delegateQueue: nil)
        // Reattach to downloads that kept going while the app was closed.
        session.getAllTasks { running in
            Task { @MainActor [weak self] in
                self?.reattach(running)
            }
        }
    }

    // MARK: Keys and paths

    /// Episodes are keyed by feed + episode id (the store's primary key).
    nonisolated static func key(for episode: PodcastEpisode) -> String {
        "\(episode.showID)\u{1F}\(episode.id)"
    }

    /// Short stable file name for a key (FNV-1a; feed URLs make poor file names).
    nonisolated static func fileStem(for key: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(format: "ep-%016llx", hash)
    }

    /// Extension AVPlayer can recognise a local file by.
    nonisolated static func audioExtension(response: URLResponse?, requestURL: URL?) -> String {
        let known: Set<String> = ["mp3", "m4a", "m4b", "mp4", "aac", "wav", "aif", "aiff", "caf", "flac"]
        let candidates: [String?] = [
            response?.url?.pathExtension,
            response?.suggestedFilename.map { ($0 as NSString).pathExtension },
            requestURL?.pathExtension,
        ]
        for candidate in candidates {
            if let ext = candidate?.lowercased(), known.contains(ext) { return ext }
        }
        let mime = response?.mimeType?.lowercased() ?? ""
        if mime.contains("x-m4a") || mime.contains("mp4") || mime.contains("m4a") { return "m4a" }
        if mime.contains("aac") { return "aac" }
        if mime.contains("wav") { return "wav" }
        if mime.contains("flac") { return "flac" }
        return "mp3"
    }

    nonisolated private static func makeDirectory() -> URL {
        #if os(tvOS)
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        #else
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #endif
        var dir = root.appendingPathComponent("Drome/PodcastDownloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Re-downloadable audio stays out of device backups (like music downloads).
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir
    }

    // MARK: Queries

    func state(for episode: PodcastEpisode) -> State {
        guard let item = items[Self.key(for: episode)] else { return .none }
        if item.isDone { return .downloaded }
        return item.failed ? .failed : .downloading
    }

    func isDownloaded(_ episode: PodcastEpisode) -> Bool {
        items[Self.key(for: episode)]?.isDone == true
    }

    /// The downloaded file, if it is still on disk.
    func localURL(for episode: PodcastEpisode) -> URL? {
        guard let item = items[Self.key(for: episode)], item.isDone,
              let name = item.fileName else { return nil }
        let url = directory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Saved artwork when there is one, else the episode / show art URL.
    func artURL(for item: PodcastDownload) -> URL? {
        if let name = item.artFileName {
            let url = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return item.episode.imageURL ?? item.showImageURL
    }

    /// Finished downloads, newest first.
    var downloaded: [PodcastDownload] {
        items.values
            .filter(\.isDone)
            .sorted { ($0.finishedAt ?? $0.addedAt) > ($1.finishedAt ?? $1.addedAt) }
    }

    /// Downloads still running or waiting for a retry, oldest first.
    var unfinished: [PodcastDownload] {
        items.values
            .filter { !$0.isDone }
            .sorted { $0.addedAt < $1.addedAt }
    }

    var totalBytes: Int64 {
        items.values.filter(\.isDone).reduce(0) { $0 + $1.fileSize }
    }

    // MARK: Download / cancel / remove

    func download(_ episode: PodcastEpisode, show: PodcastShow? = nil) {
        let key = Self.key(for: episode)
        if items[key]?.isDone == true || tasks[key] != nil { return }
        guard let scheme = episode.audioURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return }

        var request = URLRequest(url: episode.audioURL)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.allowsCellularAccess = !PlaybackPreferences.wifiOnlyDownloads
        let task = session.downloadTask(with: request)
        task.taskDescription = key
        if let size = episode.fileSize, size > 0 {
            task.countOfBytesClientExpectsToReceive = size
        }

        let previous = items[key]
        items[key] = PodcastDownload(
            key: key,
            episode: episode,
            showTitle: show?.title ?? previous?.showTitle,
            showImageURL: show?.imageURL ?? previous?.showImageURL,
            fileName: nil,
            artFileName: nil,
            fileSize: 0,
            addedAt: Date(),
            finishedAt: nil,
            failed: false)
        tasks[key] = task
        progress.set(key, fraction: 0)
        save()
        task.resume()
        DromeDiagnostics.logPodcast("download «\(episode.title)»")
    }

    /// Stop an unfinished download (a finished one stays).
    func cancel(_ episode: PodcastEpisode) {
        cancel(key: Self.key(for: episode))
    }

    func cancel(key: String) {
        tasks[key]?.cancel()
        tasks[key] = nil
        progress.remove(key)
        guard let item = items[key], !item.isDone else { return }
        items[key] = nil
        save()
    }

    func remove(_ episode: PodcastEpisode) {
        remove(key: Self.key(for: episode))
    }

    func remove(key: String) {
        removeFiles(key: key)
        items[key] = nil
        save()
    }

    func removeAll() {
        for key in Array(items.keys) {
            removeFiles(key: key)
        }
        items = [:]
        save()
    }

    private func removeFiles(key: String) {
        tasks[key]?.cancel()
        tasks[key] = nil
        progress.remove(key)
        guard let item = items[key] else { return }
        for name in [item.fileName, item.artFileName].compactMap({ $0 }) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    // MARK: Session bookkeeping

    private func reattach(_ running: [URLSessionTask]) {
        var live = Set<String>()
        for task in running {
            guard let key = task.taskDescription,
                  let download = task as? URLSessionDownloadTask else { continue }
            guard let item = items[key], !item.isDone else {
                // Removed while the app was closed.
                task.cancel()
                continue
            }
            tasks[key] = download
            live.insert(key)
            let expected = download.countOfBytesExpectedToReceive > 0
                ? download.countOfBytesExpectedToReceive
                : download.countOfBytesClientExpectsToReceive
            let fraction = expected > 0
                ? min(1, Double(download.countOfBytesReceived) / Double(expected))
                : 0
            progress.set(key, fraction: fraction)
        }
        // Unfinished entries whose task is gone: offer a retry instead of a
        // spinner that never moves.
        var changed = false
        for (key, item) in items
        where !item.isDone && !item.failed && !live.contains(key) && tasks[key] == nil {
            items[key]?.failed = true
            changed = true
        }
        if changed { save() }
    }

    fileprivate func handleProgress(key: String, fraction: Double) {
        guard tasks[key] != nil else { return }
        let previous = progress.values[key] ?? -1
        // Coalesce tiny ticks so rows stay calm.
        if fraction < 0.999, abs(fraction - previous) < 0.02 { return }
        progress.set(key, fraction: fraction)
    }

    fileprivate func handleFinished(key: String, fileName: String, fileSize: Int64) {
        tasks[key] = nil
        progress.remove(key)
        guard var item = items[key] else {
            // Cancelled or removed while the last bytes landed.
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(fileName))
            return
        }
        item.fileName = fileName
        item.fileSize = fileSize
        item.finishedAt = Date()
        item.failed = false
        items[key] = item
        save()
        DromeDiagnostics.logPodcast("downloaded «\(item.episode.title)» \(fileSize / 1_048_576) MB")
        Task { await saveArtwork(key: key) }
    }

    fileprivate func handleFailed(key: String, reason: String) {
        tasks[key] = nil
        progress.remove(key)
        guard let item = items[key], !item.isDone else { return }
        items[key]?.failed = true
        save()
        DromeDiagnostics.logPodcast("download failed «\(item.episode.title)»: \(reason)")
    }

    private func saveArtwork(key: String) async {
        guard let item = items[key], item.artFileName == nil,
              let url = item.episode.imageURL ?? item.showImageURL else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              !data.isEmpty else { return }
        #if canImport(UIKit)
        // Show art is often a 3000px PNG; a 600px JPEG is plenty for rows.
        guard let image = ImageLoader.downsample(data, maxPixel: 600),
              let jpeg = image.jpegData(compressionQuality: 0.85) else { return }
        #else
        let jpeg = data
        #endif
        let name = Self.fileStem(for: key) + "-art.jpg"
        let destination = directory.appendingPathComponent(name)
        guard (try? jpeg.write(to: destination, options: .atomic)) != nil else { return }
        guard items[key] != nil else {
            try? FileManager.default.removeItem(at: destination)
            return
        }
        items[key]?.artFileName = name
        save()
    }

    // MARK: Index

    private func save() {
        guard let data = try? JSONEncoder().encode(Array(items.values)) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    private static func loadIndex(from url: URL) -> [String: PodcastDownload] {
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([PodcastDownload].self, from: data) else { return [:] }
        var map: [String: PodcastDownload] = [:]
        for item in list {
            map[item.key] = item
        }
        return map
    }
}

/// Plain delegate for the background session. The finished file has to be
/// moved before the callback returns; bookkeeping hops to the main actor.
private final class PodcastDownloadSessionDelegate: NSObject, URLSessionDownloadDelegate {
    weak var manager: PodcastDownloadManager?
    var directory: URL?

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard let key = downloadTask.taskDescription else { return }
        let expected = totalBytesExpectedToWrite > 0
            ? totalBytesExpectedToWrite
            : downloadTask.countOfBytesClientExpectsToReceive
        guard expected > 0 else { return }
        let fraction = min(1, Double(totalBytesWritten) / Double(expected))
        Task { @MainActor [weak manager] in
            manager?.handleProgress(key: key, fraction: fraction)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let key = downloadTask.taskDescription, let directory else { return }
        let http = downloadTask.response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        let mime = (http?.mimeType ?? "").lowercased()
        // An expired tracking link can answer 200 with an HTML error page.
        guard (200..<300).contains(status), !mime.contains("text/html") else {
            Task { @MainActor [weak manager] in
                manager?.handleFailed(key: key, reason: "HTTP \(status) \(mime)")
            }
            return
        }
        let ext = PodcastDownloadManager.audioExtension(
            response: downloadTask.response,
            requestURL: downloadTask.originalRequest?.url)
        let name = PodcastDownloadManager.fileStem(for: key) + "." + ext
        let destination = directory.appendingPathComponent(name)
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int64) ?? 0
            Task { @MainActor [weak manager] in
                manager?.handleFinished(key: key, fileName: name, fileSize: size)
            }
        } catch {
            Task { @MainActor [weak manager] in
                manager?.handleFailed(key: key, reason: error.localizedDescription)
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, (error as NSError).code != NSURLErrorCancelled,
              let key = task.taskDescription else { return }
        Task { @MainActor [weak manager] in
            manager?.handleFailed(key: key, reason: error.localizedDescription)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            #if os(iOS)
            AppDelegate.podcastSessionCompletionHandler?()
            AppDelegate.podcastSessionCompletionHandler = nil
            #endif
        }
    }
}
