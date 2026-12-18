import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Soft, warm colors for a pack, picked from its title so it always gets
/// the same ones. Sleep packs get night colors.
struct MeditationPalette: Equatable {
    var skyTop: Color
    var skyBottom: Color
    var orb: Color
    var hillBack: Color
    var hillFront: Color
    /// Full-screen player background.
    var backdrop: Color
    var ink: Color
    var isNight: Bool

    private static let days: [(UInt32, UInt32, UInt32, UInt32, UInt32, UInt32)] = [
        // sky top, sky bottom, sun, back hill, front hill, backdrop
        (0xFFB36B, 0xFFD9A8, 0xFFF1C9, 0xF2875A, 0xE0623F, 0xF47D4A), // apricot
        (0x8FB8FF, 0xCFE0FF, 0xFFE6A6, 0x5E8EEA, 0x3F6FD6, 0x4F7FE6), // morning blue
        (0xFF9EB5, 0xFFD3DC, 0xFFF0C2, 0xF0708F, 0xD9536F, 0xEE6E8C), // rose
        (0x9DDCB8, 0xD6F2DF, 0xFFF1B8, 0x5CBF8E, 0x3FA374, 0x52B585), // meadow
        (0xFFD36E, 0xFFEDB5, 0xFFFBEA, 0xF5A93F, 0xE38B25, 0xF3A43A), // sunflower
        (0xB9A6FF, 0xE2D9FF, 0xFFE8C7, 0x8C74F0, 0x6E55DB, 0x8169EA), // lavender
    ]

    private static let nights: [(UInt32, UInt32, UInt32, UInt32, UInt32, UInt32)] = [
        (0x1D2259, 0x3B3F8F, 0xF6F0D8, 0x2A2E73, 0x161A4A, 0x1B1F52), // indigo
        (0x251A4F, 0x51367F, 0xFFE9C4, 0x34246A, 0x1C1340, 0x22184A), // plum
        (0x0F2A4A, 0x245E85, 0xEAF4FF, 0x163C63, 0x0B2240, 0x10294A), // deep sea
    ]

    static func forSeed(_ seed: String, night: Bool) -> MeditationPalette {
        let table = night ? nights : days
        let pick = table[Int(stableHash(seed) % UInt64(table.count))]
        return MeditationPalette(
            skyTop: Color(hex: pick.0),
            skyBottom: Color(hex: pick.1),
            orb: Color(hex: pick.2),
            hillBack: Color(hex: pick.3),
            hillFront: Color(hex: pick.4),
            backdrop: Color(hex: pick.5),
            ink: night ? .white : Color(hex: 0x2B1D14),
            isNight: night)
    }

    static func forPack(_ pack: MeditationPack) -> MeditationPalette {
        forSeed(pack.id, night: pack.isSleep)
    }

    static func forSession(_ session: MeditationSession) -> MeditationPalette {
        forSeed(session.packID, night: session.isSleep)
    }

    /// FNV-1a: stable across launches, unlike `hashValue`.
    static func stableHash(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return hash
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255)
    }
}

/// A calm generated scene: sun over rolling hills, or moon and stars for
/// sleep. Used whenever the server has no cover.
struct MeditationScene: View {
    let seed: String
    let palette: MeditationPalette

    var body: some View {
        Canvas { context, size in
            let hash = MeditationPalette.stableHash(seed)
            func unit(_ shift: UInt64) -> CGFloat { CGFloat((hash >> shift) & 0xFF) / 255 }
            let w = size.width, h = size.height

            context.fill(
                Path(CGRect(origin: .zero, size: size)),
                with: .linearGradient(
                    Gradient(colors: [palette.skyTop, palette.skyBottom]),
                    startPoint: .zero, endPoint: CGPoint(x: 0, y: h)))

            let orbR = w * (0.17 + unit(8) * 0.08)
            let orbCenter = CGPoint(x: w * (0.3 + unit(16) * 0.4), y: h * (0.36 + unit(24) * 0.12))

            if palette.isNight {
                // Stars.
                for i in 0..<18 {
                    let hx = MeditationPalette.stableHash(seed + "s\(i)")
                    let x = CGFloat(hx & 0xFFFF) / 65535 * w
                    let y = CGFloat((hx >> 16) & 0xFFFF) / 65535 * h * 0.6
                    let r = w * (0.004 + CGFloat((hx >> 32) & 0xFF) / 255 * 0.008)
                    context.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                                 with: .color(.white.opacity(0.35 + Double((hx >> 40) & 0xFF) / 255 * 0.5)))
                }
                // Glow, then a crescent moon.
                context.fill(Path(ellipseIn: CGRect(x: orbCenter.x - orbR * 2, y: orbCenter.y - orbR * 2,
                                                    width: orbR * 4, height: orbR * 4)),
                             with: .radialGradient(Gradient(colors: [palette.orb.opacity(0.28), .clear]),
                                                   center: orbCenter, startRadius: orbR * 0.6, endRadius: orbR * 2))
                var moon = Path(ellipseIn: CGRect(x: orbCenter.x - orbR, y: orbCenter.y - orbR,
                                                  width: orbR * 2, height: orbR * 2))
                let bite = Path(ellipseIn: CGRect(x: orbCenter.x - orbR * 0.45, y: orbCenter.y - orbR * 1.15,
                                                  width: orbR * 2, height: orbR * 2))
                moon = moon.subtracting(bite)
                context.fill(moon, with: .color(palette.orb))
            } else {
                context.fill(Path(ellipseIn: CGRect(x: orbCenter.x - orbR * 1.7, y: orbCenter.y - orbR * 1.7,
                                                    width: orbR * 3.4, height: orbR * 3.4)),
                             with: .color(palette.orb.opacity(0.28)))
                context.fill(Path(ellipseIn: CGRect(x: orbCenter.x - orbR, y: orbCenter.y - orbR,
                                                    width: orbR * 2, height: orbR * 2)),
                             with: .color(palette.orb))
                // A couple of soft clouds.
                for i in 0..<2 {
                    let hx = MeditationPalette.stableHash(seed + "c\(i)")
                    let cx = CGFloat(hx & 0xFFFF) / 65535 * w
                    let cy = h * (0.12 + CGFloat((hx >> 16) & 0xFF) / 255 * 0.22)
                    let cw = w * 0.28, ch = w * 0.07
                    context.fill(Path(roundedRect: CGRect(x: cx - cw / 2, y: cy, width: cw, height: ch),
                                      cornerRadius: ch / 2),
                                 with: .color(.white.opacity(0.45)))
                }
            }

            func hill(base: CGFloat, height: CGFloat, phase: CGFloat, color: Color) {
                var path = Path()
                path.move(to: CGPoint(x: 0, y: h))
                path.addLine(to: CGPoint(x: 0, y: h * base))
                path.addCurve(
                    to: CGPoint(x: w, y: h * (base - height * 0.3)),
                    control1: CGPoint(x: w * (0.25 + phase * 0.2), y: h * (base - height)),
                    control2: CGPoint(x: w * (0.65 + phase * 0.15), y: h * (base + height * 0.6)))
                path.addLine(to: CGPoint(x: w, y: h))
                path.closeSubpath()
                context.fill(path, with: .color(color))
            }
            hill(base: 0.68 + unit(32) * 0.06, height: 0.16, phase: unit(40), color: palette.hillBack)
            hill(base: 0.82 + unit(48) * 0.05, height: 0.12, phase: 1 - unit(56), color: palette.hillFront)
        }
        .accessibilityHidden(true)
    }
}

/// Pack / session art: the first real cover among the album's and the
/// tracks' own art (see `MeditationLibrary.artCandidates`), otherwise the
/// generated scene. The scene shows underneath while covers load, so tiles
/// are never blank.
struct MeditationArtwork: View {
    enum Subject {
        case pack(MeditationPack)
        case session(MeditationSession)
    }

    let subject: Subject
    let seed: String
    let palette: MeditationPalette
    var cornerRadius: CGFloat = 16
    var pixelSize: Int = 600
    /// The real cover once found, or nil when the drawn scene stays —
    /// pages tint themselves from it.
    var onCover: ((UIImage?) -> Void)? = nil

    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var library: MeditationLibrary
    @State private var image: UIImage?
    @State private var imageURL: URL?

    private var urls: [URL] {
        let ids: [String]
        switch subject {
        case .pack(let pack): ids = library.artCandidates(for: pack)
        case .session(let item): ids = library.artCandidates(for: item)
        }
        // A cover saved with a download first (works offline), then the server's.
        return ids.flatMap { id -> [URL] in
            let local = session.downloads.localCoverURL(coverId: id)
                .map { ImageLoader.sizedFileURL($0, size: pixelSize) }
            return [local, session.client.coverArtURL(id: id, size: pixelSize)].compactMap { $0 }
        }
    }

    var body: some View {
        // The scene sets the size; the cover is an overlay so a non-square
        // cover fills that frame and is cropped to it instead of stretching
        // the tile into its own shape.
        MeditationScene(seed: seed, palette: palette)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .transition(.opacity)
                }
            }
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .task(id: urls) { await resolve(urls) }
    }

    private func resolve(_ urls: [URL]) async {
        if let imageURL, !urls.contains(imageURL) {
            image = nil
            self.imageURL = nil
        }
        guard !urls.isEmpty else { return }
        for url in urls {
            if url == imageURL, image != nil { return }
            let wasCached = ImageLoader.shared.cachedImage(for: url) != nil
            // No art at all comes back as Navidrome's stock record — try
            // the next cover, and keep the drawn scene if none is real.
            let found = await NavidromePlaceholderArt.shared.realImage(at: url, client: session.client)
            guard !Task.isCancelled else { return }
            guard let found else { continue }
            imageURL = url
            onCover?(found)
            if wasCached {
                image = found
            } else {
                withAnimation(.easeOut(duration: 0.25)) { image = found }
            }
            return
        }
        image = nil
        imageURL = nil
        onCover?(nil)
    }
}

/// Recognizes Navidrome's stand-in cover (the record) by asking the server
/// for a cover it can't have and remembering what comes back.
@MainActor
final class NavidromePlaceholderArt {
    static let shared = NavidromePlaceholderArt()
    private var cache: [String: [UInt8]] = [:]
    private var inflight: [String: Task<[UInt8]?, Never>] = [:]

    /// Navidrome 0.5x+ answers an empty id with the stand-in but an unknown
    /// id with error 70 ("Artwork not found"); older servers send the
    /// stand-in for both. Try the empty id first.
    private static let probeIDs = ["", "al-drome-no-such-art"]

    func fingerprint(client: SubsonicClient) async -> [UInt8]? {
        let probes = Self.probeIDs.compactMap { client.coverArtURL(id: $0, size: 300) }
        guard let first = probes.first else { return nil }
        let key = first.host ?? first.absoluteString
        if let known = cache[key] { return known }
        if let running = inflight[key] { return await running.value }
        let task = Task<[UInt8]?, Never> {
            for probe in probes {
                if let image = await ImageLoader.shared.image(for: probe), let print = Self.thumbnail(image) {
                    return print
                }
            }
            return nil
        }
        inflight[key] = task
        let print = await task.value
        inflight[key] = nil
        if let print { cache[key] = print }
        return print
    }

    private var rechecked: Set<String> = []

    /// The cover at `url` unless it's the stand-in. Covers are saved on disk
    /// for good, so a pack that had no art the first time keeps its saved
    /// stand-in after art is added on the server: when one turns up, ask the
    /// server again (once per cover per launch) before giving up on it.
    func realImage(at url: URL, client: SubsonicClient) async -> UIImage? {
        let placeholder = await fingerprint(client: client)
        guard let image = await ImageLoader.shared.image(for: url) else { return nil }
        guard Self.matches(image, placeholder) else { return image }
        guard !url.isFileURL, rechecked.insert(url.absoluteString).inserted,
              let fresh = await ImageLoader.shared.reload(url) else { return nil }
        if Self.matches(fresh, placeholder) { return nil }
        DromeDiagnostics.logNetwork("meditation art: newer cover replaced a saved stand-in")
        return fresh
    }

    /// 8×8 greyscale, enough to tell one fixed image from real artwork.
    nonisolated static func thumbnail(_ image: UIImage) -> [UInt8]? {
        guard let cg = image.cgImage else { return nil }
        var pixels = [UInt8](repeating: 0, count: 64)
        let made: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: 8, height: 8, bitsPerComponent: 8,
                bytesPerRow: 8, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(cg, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            return true
        }
        return made ? pixels : nil
    }

    nonisolated static func matches(_ image: UIImage, _ placeholder: [UInt8]?) -> Bool {
        guard let placeholder, let print = thumbnail(image) else { return false }
        let diff = zip(print, placeholder).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        return diff / 64 < 6
    }
}

extension MeditationArtwork {
    init(pack: MeditationPack, cornerRadius: CGFloat = 16, pixelSize: Int = 600,
         onCover: ((UIImage?) -> Void)? = nil) {
        self.init(subject: .pack(pack), seed: pack.id, palette: .forPack(pack),
                  cornerRadius: cornerRadius, pixelSize: pixelSize, onCover: onCover)
    }

    init(session: MeditationSession, cornerRadius: CGFloat = 16, pixelSize: Int = 600,
         onCover: ((UIImage?) -> Void)? = nil) {
        self.init(subject: .session(session), seed: session.packID, palette: .forSession(session),
                  cornerRadius: cornerRadius, pixelSize: pixelSize, onCover: onCover)
    }
}
