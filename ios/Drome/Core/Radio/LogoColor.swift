import Foundation

/// Picks the color a station logo "is", for the wash behind it.
/// Pure math on RGBA bytes so it can be tested off-device
/// (`scripts/test-logo-color.swift`).
enum LogoColor {
    struct RGB: Equatable {
        var r: Double, g: Double, b: Double
    }

    /// `pixels` is `side × side` RGBA, alpha premultiplied.
    /// 1. A colored backdrop (the logo's outer edge is mostly one hue) wins —
    ///    that's what the eye reads as the logo's color, even when a photo's
    ///    subject has more pixels.
    /// 2. Otherwise the most common saturated hue (logos on white or
    ///    transparent backgrounds).
    /// White, black, gray and transparent pixels never count; nil when
    /// nothing colored is left (black-and-white logos).
    static func pick(pixels: UnsafePointer<UInt8>, side: Int) -> RGB? {
        let buckets = 18
        var all = Histogram(buckets: buckets)
        var edge = Histogram(buckets: buckets)
        var opaque = 0
        var edgeOpaque = 0
        let ring = max(1, side / 12)
        for y in 0..<side {
            for x in 0..<side {
                let o = (y * side + x) * 4
                let a = Double(pixels[o + 3]) / 255
                guard a > 0.5 else { continue }
                let onEdge = x < ring || y < ring || x >= side - ring || y >= side - ring
                opaque += 1
                if onEdge { edgeOpaque += 1 }
                let rgb = RGB(r: min(1, Double(pixels[o]) / 255 / a),
                              g: min(1, Double(pixels[o + 1]) / 255 / a),
                              b: min(1, Double(pixels[o + 2]) / 255 / a))
                let (h, s, v) = hsv(rgb)
                guard s > 0.28, v > 0.18 else { continue }
                let bucket = min(buckets - 1, Int(h * Double(buckets)))
                let w = s * v
                all.add(rgb, bucket: bucket, weight: w)
                if onEdge { edge.add(rgb, bucket: bucket, weight: w, count: true) }
            }
        }
        guard opaque > 0 else { return nil }

        if edgeOpaque > 0, let best = edge.best(),
           // Most of the visible edge is colored, and mostly this hue.
           Double(edge.colored) >= Double(edgeOpaque) * 0.5,
           Double(edge.count(near: best)) >= Double(edge.colored) * 0.6,
           let color = edge.average(near: best) {
            return finish(color)
        }
        // A few colored pixels in a black-and-white logo don't count.
        guard let best = all.best(), Double(all.count(near: best)) >= max(6, Double(opaque) * 0.02),
              let color = all.average(near: best) else { return nil }
        return finish(color)
    }

    /// Bright and saturated enough to read as a color on the dark player.
    static func finish(_ c: RGB) -> RGB {
        let (h, s, v) = hsv(c)
        return rgb(h: h, s: min(max(s, 0.5), 0.9), v: min(max(v, 0.55), 0.9))
    }

    private struct Histogram {
        let buckets: Int
        var weight: [Double]
        var counts: [Int]
        var sums: [RGB]
        var colored = 0

        init(buckets: Int) {
            self.buckets = buckets
            weight = Array(repeating: 0, count: buckets)
            counts = Array(repeating: 0, count: buckets)
            sums = Array(repeating: RGB(r: 0, g: 0, b: 0), count: buckets)
        }

        mutating func add(_ c: RGB, bucket: Int, weight w: Double, count: Bool = false) {
            weight[bucket] += w
            counts[bucket] += 1
            sums[bucket].r += c.r * w
            sums[bucket].g += c.g * w
            sums[bucket].b += c.b * w
            if count { colored += 1 }
        }

        private func near(_ k: Int) -> [Int] {
            [(k + buckets - 1) % buckets, k, (k + 1) % buckets]
        }

        func weight(near k: Int) -> Double { near(k).reduce(0) { $0 + weight[$1] } }
        func count(near k: Int) -> Int { near(k).reduce(0) { $0 + counts[$1] } }

        /// Hue with the most weight, counting its neighbors (so a color that
        /// straddles two buckets isn't split in half).
        func best() -> Int? {
            let scores = (0..<buckets).map { weight(near: $0) }
            guard let k = scores.indices.max(by: { scores[$0] < scores[$1] }), scores[k] > 0 else { return nil }
            return k
        }

        func average(near k: Int) -> RGB? {
            let w = weight(near: k)
            guard w > 0 else { return nil }
            let s = near(k).reduce(RGB(r: 0, g: 0, b: 0)) {
                RGB(r: $0.r + sums[$1].r, g: $0.g + sums[$1].g, b: $0.b + sums[$1].b)
            }
            return RGB(r: s.r / w, g: s.g / w, b: s.b / w)
        }
    }

    static func hsv(_ c: RGB) -> (h: Double, s: Double, v: Double) {
        let mx = max(c.r, c.g, c.b), mn = min(c.r, c.g, c.b), d = mx - mn
        var h = 0.0
        if d > 0 {
            if mx == c.r { h = ((c.g - c.b) / d).truncatingRemainder(dividingBy: 6) }
            else if mx == c.g { h = (c.b - c.r) / d + 2 }
            else { h = (c.r - c.g) / d + 4 }
            h /= 6
            if h < 0 { h += 1 }
        }
        return (h, mx > 0 ? d / mx : 0, mx)
    }

    static func rgb(h: Double, s: Double, v: Double) -> RGB {
        let i = Int(h * 6) % 6, f = h * 6 - Double(Int(h * 6))
        let p = v * (1 - s), q = v * (1 - f * s), t = v * (1 - (1 - f) * s)
        switch i {
        case 0: return RGB(r: v, g: t, b: p)
        case 1: return RGB(r: q, g: v, b: p)
        case 2: return RGB(r: p, g: v, b: t)
        case 3: return RGB(r: p, g: q, b: v)
        case 4: return RGB(r: t, g: p, b: v)
        default: return RGB(r: v, g: p, b: q)
        }
    }
}
