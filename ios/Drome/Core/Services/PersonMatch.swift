import CoreGraphics
import Foundation

/// Whether two artist credits, or two artist photos, are the same person, so
/// the Vibe Tuner never puts one face on two stations.
enum PersonMatch {
    /// Photo fingerprints this many bits apart (of 64) are the same picture.
    static let photoSlack = 8

    /// The people a credit names, folded: "Martha High & Speedometer" →
    /// ["martha high", "speedometer"]; "Beyoncé" and "beyonce" match; a
    /// leading "The" doesn't count.
    static func people(in credit: String) -> Set<String> {
        var folded = " " + credit
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased() + " "
        for joiner in [" & ", " + ", " / ", ", ", " and ", " feat. ", " feat ", " ft. ", " ft ",
                       " featuring ", " with ", " x ", " vs. ", " vs "] {
            folded = folded.replacingOccurrences(of: joiner, with: "|")
        }
        return Set(folded.split(separator: "|").compactMap { part in
            var name = part.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            if name.hasPrefix("the ") { name.removeFirst(4) }
            return name.isEmpty ? nil : name
        })
    }

    /// Whether two credits share anyone.
    static func shareSomeone(_ a: String, _ b: String) -> Bool {
        !people(in: a).isDisjoint(with: people(in: b))
    }

    /// A 64-bit difference hash of a photo: the same picture filed under two
    /// artist names (a duplicate catalogue entry), even re-encoded or resized,
    /// lands within a few bits.
    static func fingerprint(_ image: CGImage) -> UInt64? {
        let width = 9, height = 8
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var hash: UInt64 = 0
        for y in 0..<height {
            for x in 0..<(width - 1) {
                hash <<= 1
                if pixels[y * width + x] > pixels[y * width + x + 1] { hash |= 1 }
            }
        }
        return hash
    }

    static func samePhoto(_ a: UInt64?, _ b: UInt64?) -> Bool {
        guard let a, let b else { return false }
        return (a ^ b).nonzeroBitCount <= photoSlack
    }
}
