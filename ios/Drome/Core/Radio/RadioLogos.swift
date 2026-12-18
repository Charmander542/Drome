import Foundation
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Station logos for internet radio. Navidrome stores only a name and URLs,
/// so look the station up:
/// 1. Radio Browser (the directory the Radio page browses) by stream URL,
///    then by exact name — its `favicon` is usually the station's logo.
/// 2. The station's own website: apple-touch-icon, then favicon.
/// Results (including "none found") are remembered so each station is only
/// looked up once a week; images are kept in Caches.
@MainActor
final class RadioLogos {
    static let shared = RadioLogos()

    private struct Entry: Codable {
        var url: String?
        var checked: Date
    }

    private let defaultsKey = "radio.logos.v1"
    private var entries: [String: Entry]
    private var memory: [String: UIImage] = [:]
    private var inflight: [String: Task<UIImage?, Never>] = [:]
    /// Directory logos that didn't load this session (often SVGs), so
    /// scrolling a shelf doesn't fetch them again and again.
    private var failedFavicons: Set<String> = []
    private let directory: URL

    private init() {
        entries = UserDefaults.standard.data(forKey: defaultsKey)
            .flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
        directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RadioLogos", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Already in memory — for drawing without a flash.
    func cachedLogo(for station: InternetRadioStation) -> UIImage? {
        memory[key(for: station)]
    }

    func logo(for station: InternetRadioStation, directoryFavicon: String? = nil) async -> UIImage? {
        let key = key(for: station)
        if let image = memory[key] { return image }
        if let running = inflight[key] { return await running.value }
        let task = Task<UIImage?, Never> { [weak self] in
            guard let self else { return nil }
            return await self.resolve(station, key: key, directoryFavicon: directoryFavicon)
        }
        inflight[key] = task
        let image = await task.value
        inflight[key] = nil
        if let image { memory[key] = image }
        return image
    }

    /// The logo's main brand color, for washes behind it. Nil when there's no
    /// logo or it's black/white/gray only (callers fall back to the accent).
    func brandColor(for station: InternetRadioStation) -> UIColor? {
        let key = key(for: station)
        if let known = colors[key] { return known.color }
        guard let image = memory[key] else { return nil }
        let color = Self.brandColor(in: image)
        colors[key] = CachedColor(color: color)
        return color
    }

    private struct CachedColor { let color: UIColor? }
    private var colors: [String: CachedColor] = [:]

    /// See `LogoColor.pick`.
    static func brandColor(in image: UIImage) -> UIColor? {
        guard let cg = image.cgImage else { return nil }
        let side = 32
        guard let ctx = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let data = ctx.data else { return nil }
        let px = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        guard let c = LogoColor.pick(pixels: px, side: side) else { return nil }
        return UIColor(red: c.r, green: c.g, blue: c.b, alpha: 1)
    }

    // MARK: - Lookup

    private func key(for station: InternetRadioStation) -> String {
        station.streamUrl.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func resolve(_ station: InternetRadioStation, key: String, directoryFavicon: String?) async -> UIImage? {
        let file = directory.appendingPathComponent(Self.fileName(for: key))
        if let data = try? Data(contentsOf: file), let image = UIImage(data: data) {
            return image
        }
        if let entry = entries[key], Date().timeIntervalSince(entry.checked) < 7 * 86_400 {
            guard let url = entry.url.flatMap(URL.init(string:)) else {
                // "None found" last time, but a directory logo handed over
                // since (a Radio page shelf) is still worth one try.
                guard let directoryFavicon, !failedFavicons.contains(directoryFavicon),
                      let url = URL(string: directoryFavicon) else { return nil }
                guard let (image, data) = await Self.download(url) else {
                    failedFavicons.insert(directoryFavicon)
                    return nil
                }
                try? data.write(to: file, options: .atomic)
                remember(key, url: url.absoluteString)
                return image
            }
            if let (image, data) = await Self.download(url) {
                try? data.write(to: file, options: .atomic)
                return image
            }
            return nil
        }
        var candidates: [URL] = []
        if let directoryFavicon, let url = URL(string: directoryFavicon) { candidates.append(url) }
        let fromDirectory = await Self.directoryFavicons(for: station)
        candidates += fromDirectory ?? []
        candidates += Self.websiteIcons(for: station)
        var seen = Set<String>()
        for url in candidates where seen.insert(url.absoluteString).inserted {
            if let (image, data) = await Self.download(url) {
                try? data.write(to: file, options: .atomic)
                remember(key, url: url.absoluteString)
                return image
            }
        }
        // Directory unreachable: try again next time instead of a week of "none".
        if fromDirectory != nil { remember(key, url: nil) }
        return nil
    }

    private func remember(_ key: String, url: String?) {
        entries[key] = Entry(url: url, checked: Date())
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    private static func fileName(for key: String) -> String {
        var hash: UInt64 = 1_469_598_103_934_665_603
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return String(hash, radix: 16) + ".img"
    }

    private struct FaviconHit: Decodable {
        let name: String?
        let favicon: String?
    }

    private static let directoryHosts = [
        "de1.api.radio-browser.info",
        "de2.api.radio-browser.info",
        "all.api.radio-browser.info",
    ]

    /// Logo URLs Radio Browser has for this stream, or for a station of the
    /// exact same name.
    /// Nil when the directory couldn't be reached.
    private static func directoryFavicons(for station: InternetRadioStation) async -> [URL]? {
        let stream = station.streamUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var hits = await directoryQuery("/json/stations/byurl", [URLQueryItem(name: "url", value: stream)])
        else { return nil }
        if hits.allSatisfy({ ($0.favicon ?? "").isEmpty }) {
            let name = station.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                hits = await directoryQuery("/json/stations/search", [
                    URLQueryItem(name: "name", value: name),
                    URLQueryItem(name: "nameExact", value: "true"),
                    URLQueryItem(name: "order", value: "clickcount"),
                    URLQueryItem(name: "reverse", value: "true"),
                    URLQueryItem(name: "limit", value: "5"),
                ]) ?? []
            }
        }
        return hits.compactMap { hit in
            guard let raw = hit.favicon?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty, let url = URL(string: raw),
                  url.scheme?.hasPrefix("http") == true else { return nil }
            return url
        }
    }

    private static func directoryQuery(_ path: String, _ query: [URLQueryItem]) async -> [FaviconHit]? {
        for host in directoryHosts {
            var components = URLComponents()
            components.scheme = "https"
            components.host = host
            components.path = path
            components.queryItems = query
            guard let url = components.url else { continue }
            var request = URLRequest(url: url, timeoutInterval: 8)
            request.setValue("Boop/1.0", forHTTPHeaderField: "User-Agent")
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false
            else { continue }
            return (try? JSONDecoder().decode([FaviconHit].self, from: data)) ?? []
        }
        return nil
    }

    /// The station website's own icons (no third-party icon service).
    private static func websiteIcons(for station: InternetRadioStation) -> [URL] {
        guard let home = station.homePageUrl.flatMap(URL.init(string:)),
              let scheme = home.scheme, scheme.hasPrefix("http"), let host = home.host else { return [] }
        return ["/apple-touch-icon.png", "/apple-touch-icon-precomposed.png", "/favicon.ico"]
            .compactMap { URL(string: "\(scheme)://\(host)\($0)") }
    }

    /// An image worth showing: decodes and isn't a tiny 16 px favicon.
    private static func download(_ url: URL) async -> (UIImage, Data)? {
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("Boop/1.0", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false,
              data.count < 3_000_000,
              let image = UIImage(data: data),
              min(image.size.width * image.scale, image.size.height * image.scale) >= 32
        else { return nil }
        return (image, data)
    }
}
