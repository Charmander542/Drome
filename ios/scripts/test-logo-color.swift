import Foundation
#if os(macOS)
import CoreGraphics
import ImageIO
#endif

// Compiles against the real LogoColor.swift — do not mirror helpers here.
// Run: ios/scripts/run-logo-color-tests.sh
// Extra args are image files to print the picked color for (macOS only).

@main
enum LogoColorTests {
    static var failures = 0

    static func expect(_ cond: Bool, _ message: String) {
        print(cond ? "PASS  \(message)" : "FAIL  \(message)")
        if !cond { failures += 1 }
    }

    typealias RGB = LogoColor.RGB
    static let side = 32

    /// Builds a side×side premultiplied RGBA image from a per-pixel function.
    static func image(_ f: (Int, Int) -> (RGB, Double)) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                let (c, a) = f(x, y)
                let o = (y * side + x) * 4
                px[o] = UInt8((c.r * a * 255).rounded())
                px[o + 1] = UInt8((c.g * a * 255).rounded())
                px[o + 2] = UInt8((c.b * a * 255).rounded())
                px[o + 3] = UInt8((a * 255).rounded())
            }
        }
        return px
    }

    static func pick(_ px: [UInt8]) -> RGB? {
        px.withUnsafeBufferPointer { LogoColor.pick(pixels: $0.baseAddress!, side: side) }
    }

    static func hue(_ c: RGB?) -> Double? { c.map { LogoColor.hsv($0).h * 360 } }

    static func hueNear(_ c: RGB?, _ target: Double, within: Double = 20) -> Bool {
        guard let h = hue(c) else { return false }
        let d = abs(h - target).truncatingRemainder(dividingBy: 360)
        return min(d, 360 - d) <= within
    }

    static let white = RGB(r: 1, g: 1, b: 1)
    static let black = RGB(r: 0, g: 0, b: 0)
    static let red = RGB(r: 0.85, g: 0.1, b: 0.12)
    static let blue = RGB(r: 0.35, g: 0.55, b: 0.95)
    static let orange = RGB(r: 0.85, g: 0.55, b: 0.35)
    static let green = RGB(r: 0.1, g: 0.7, b: 0.3)

    static func inBox(_ x: Int, _ y: Int, _ lo: Int, _ hi: Int) -> Bool {
        x >= lo && x < hi && y >= lo && y < hi
    }

    static func runChecks() {
        let redOnWhite = image { x, y in (inBox(x, y, 10, 22) ? red : white, 1) }
        expect(hueNear(pick(redOnWhite), 358), "red logo on white → red")

        let bw = image { x, y in (inBox(x, y, 8, 24) ? black : white, 1) }
        expect(pick(bw) == nil, "black-and-white logo → nil (use accent)")

        let gray = image { _, _ in (RGB(r: 0.5, g: 0.5, b: 0.52), 1) }
        expect(pick(gray) == nil, "gray → nil")

        let clear = image { _, _ in (white, 0) }
        expect(pick(clear) == nil, "fully transparent → nil")

        let greenOnClear = image { x, y in inBox(x, y, 6, 26) ? (green, 1) : (white, 0) }
        expect(hueNear(pick(greenOnClear), 140), "green logo on transparent → green")

        // A photo: blue backdrop, a warm subject with more pixels than the blue.
        let photo = image { x, y in (inBox(x, y, 4, 28) ? orange : blue, 1) }
        expect(hueNear(pick(photo), 220), "colored backdrop wins over a bigger subject")

        // Same photo inside a white frame (like many directory logos).
        let framed = image { x, y in
            if !inBox(x, y, 2, 30) { return (white, 1) }
            return (inBox(x, y, 4, 28) ? orange : blue, 1)
        }
        expect(hueNear(pick(framed), 25), "white frame: edge isn't colored → most common color")

        // A few colored pixels in a black-and-white logo don't count.
        let speck = image { x, y in (x == 16 && y == 16 ? red : (inBox(x, y, 8, 24) ? black : white), 1) }
        expect(pick(speck) == nil, "one colored speck → nil")

        // Mostly gray with a small orange accent (headphones logo): the accent counts.
        let accented = image { x, y in
            if inBox(x, y, 13, 19) { return (RGB(r: 0.96, g: 0.62, b: 0.15), 1) }   // 36 px ≈ 3.5%
            return (inBox(x, y, 4, 28) ? RGB(r: 0.55, g: 0.55, b: 0.55) : white, 1)
        }
        expect(hueNear(pick(accented), 36), "small colored accent on a gray logo → that accent")

        // A hue that straddles two buckets isn't split and outvoted.
        let split = image { x, y in
            if y < 11 { return (RGB(r: 0.9, g: 0.2, b: 0.1), 1) }   // ~7°
            if y < 21 { return (LogoColor.rgb(h: 199.0 / 360, s: 0.7, v: 0.9), 1) }
            return (LogoColor.rgb(h: 201.0 / 360, s: 0.7, v: 0.9), 1)
        }
        expect(hueNear(pick(split), 200), "blue across a bucket edge still wins")

        // Result is bright enough for the dark player.
        let darkNavy = image { _, _ in (RGB(r: 0.05, g: 0.08, b: 0.3), 1) }
        if let c = pick(darkNavy) {
            expect(LogoColor.hsv(c).v >= 0.55, "dark logo color is brightened")
        } else {
            expect(false, "dark navy picks a color")
        }

        let roundTrip = LogoColor.rgb(h: 0.6, s: 0.5, v: 0.8)
        let back = LogoColor.hsv(roundTrip)
        expect(abs(back.h - 0.6) < 0.001 && abs(back.s - 0.5) < 0.001 && abs(back.v - 0.8) < 0.001,
               "hsv ⇄ rgb round trip")
    }

    static func main() {
        runChecks()
        #if os(macOS)
        for path in CommandLine.arguments.dropFirst() { describe(path) }
        #endif
        print(failures == 0 ? "All logo color checks passed" : "\(failures) logo color check(s) failed")
        exit(failures == 0 ? 0 : 1)
    }

    #if os(macOS)
    static func describe(_ path: String) {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { print("?     \(path): can't decode"); return }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
        let px = ctx.data!.bindMemory(to: UInt8.self, capacity: side * side * 4)
        let name = (path as NSString).lastPathComponent
        if let c = LogoColor.pick(pixels: px, side: side) {
            print(String(format: "IMG   %@ → #%02X%02X%02X (hue %.0f°)", name,
                         Int(c.r * 255), Int(c.g * 255), Int(c.b * 255), LogoColor.hsv(c).h * 360))
        } else {
            print("IMG   \(name) → none (accent)")
        }
    }
    #endif
}

