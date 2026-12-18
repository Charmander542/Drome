import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Spotify / Aura-style page tint: the top of an album, playlist, or mix page
/// takes the artwork’s colour and fades into the canvas.
/// Adapted from Aura `PageTint` / `TintedCanvas` / `ArtworkCanvas` (GPL-3.0 — see NOTICE).
enum PageTint {
    private final class Box {
        let color: UIColor
        init(_ color: UIColor) { self.color = color }
    }

    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 64
        return cache
    }()

    static func cached(for key: String) -> UIColor? {
        cache.object(forKey: key as NSString)?.color
    }

    /// Dominant colour from a loaded cover, cached by `key` (usually coverArt id / URL).
    static func color(from image: UIImage, key: String) -> UIColor {
        if let hit = cached(for: key) { return hit }
        let raw: UIColor = {
            if let cg = image.cgImage {
                return tone(dominant(in: cg))
            }
            return tone(.gray)
        }()
        cache.setObject(Box(raw), forKey: key as NSString)
        return raw
    }

    static func load(url: URL?, key: String) async -> UIColor? {
        if let hit = cached(for: key) { return hit }
        guard let url,
              let image = await ImageLoader.shared.image(for: url)
        else { return nil }
        return color(from: image, key: key)
    }

    /// Dark, still-coloured wash behind white Listening Club chrome.
    static func tone(_ color: UIColor) -> UIColor {
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        let neutral = s < 0.12
        return UIColor(
            hue: h,
            saturation: neutral ? s : min(0.75, max(0.4, s)),
            brightness: 0.38,
            alpha: 1)
    }

    /// Most present hue in the picture (Aura `PageTint.dominant`).
    static func dominant(in cg: CGImage) -> UIColor {
        let n = 24
        var px = [UInt8](repeating: 0, count: n * n * 4)
        guard let ctx = CGContext(
            data: &px, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return .gray }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
        var weights = [CGFloat](repeating: 0, count: 12)
        var sums = [[CGFloat]](repeating: [0, 0, 0], count: 12)
        var total: [CGFloat] = [0, 0, 0]
        for i in 0..<(n * n) {
            let rgb = (0..<3).map { CGFloat(px[i * 4 + $0]) / 255 }
            for c in 0..<3 { total[c] += rgb[c] }
            var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0, a: CGFloat = 0
            UIColor(red: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
                .getHue(&h, saturation: &s, brightness: &v, alpha: &a)
            guard s > 0.2, v > 0.15 else { continue }
            let bin = min(11, Int(h * 12))
            weights[bin] += s * v
            for c in 0..<3 { sums[bin][c] += rgb[c] * s * v }
        }
        let count = CGFloat(n * n)
        guard let best = weights.indices.max(by: { weights[$0] < weights[$1] }),
              weights[best] > count * 0.03 else {
            return UIColor(
                red: total[0] / count,
                green: total[1] / count,
                blue: total[2] / count,
                alpha: 1)
        }
        let w = weights[best]
        return UIColor(
            red: sums[best][0] / w,
            green: sums[best][1] / w,
            blue: sums[best][2] / w,
            alpha: 1)
    }
}

/// Page canvas with a tint washed over its top (under the nav bar).
struct TintedCanvas: View {
    let tint: UIColor?
    var height: CGFloat = 440

    var body: some View {
        ZStack(alignment: .top) {
            DromeTheme.background
            if let tint {
                let color = Color(uiColor: tint)
                LinearGradient(
                    stops: [
                        .init(color: color, location: 0),
                        .init(color: color.opacity(0.55), location: 0.45),
                        .init(color: color.opacity(0), location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom)
                    .frame(height: height)
                    .transition(.opacity)
            }
        }
        .ignoresSafeArea()
        .animation(.easeOut(duration: 0.4), value: tint != nil)
        .allowsHitTesting(false)
    }
}

/// `TintedCanvas` driven by a cover-art URL (and stable cache key).
struct ArtworkCanvas: View {
    let coverURL: URL?
    var cacheKey: String?
    var height: CGFloat = 440

    @State private var loaded: (key: String, color: UIColor)?

    private var key: String {
        cacheKey ?? coverURL?.absoluteString ?? ""
    }

    var body: some View {
        let tint: UIColor? = {
            guard !key.isEmpty else { return nil }
            if loaded?.key == key { return loaded?.color }
            return PageTint.cached(for: key)
        }()
        TintedCanvas(tint: tint, height: height)
            .task(id: key) {
                guard !key.isEmpty, loaded?.key != key else { return }
                if let color = await PageTint.load(url: coverURL, key: key), !Task.isCancelled {
                    loaded = (key, color)
                }
            }
    }
}

/// Section title + chevron — Aura Home pattern for “see the longer list”.
struct HomeSectionHeader: View {
    let title: String
    var showsChevron: Bool = true

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(DromeTheme.headlineFont)
                .foregroundStyle(.white)
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(DromeTheme.muted.opacity(0.85))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DromeTheme.Space.screen)
        .contentShape(Rectangle())
        .accessibilityAddTraits(showsChevron ? .isButton : [])
    }
}
