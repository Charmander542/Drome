import CoreGraphics
import Foundation
import ImageIO

// One person per Vibe Tuner station (PersonMatch): the people an artist
// credit names, and photo fingerprints that catch the same picture filed
// under two names. Compiled with the real PersonMatch (see
// run-person-match-tests.sh).

var failures = 0

func check(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) {
    if !condition() {
        failures += 1
        fputs("FAIL: \(message())\n", stderr)
    }
}

// MARK: - Credits

func testCredits() {
    check(PersonMatch.people(in: "Martha High & Speedometer") == ["martha high", "speedometer"],
          "an & credit names both, got \(PersonMatch.people(in: "Martha High & Speedometer"))")
    check(PersonMatch.shareSomeone("Martha High", "Speedometer feat. Martha High"),
          "a feature is still that person")
    check(PersonMatch.shareSomeone("Martha High", "MARTHA HIGH"), "case doesn't matter")
    check(PersonMatch.shareSomeone("Beyoncé", "Beyonce"), "accents don't matter")
    check(PersonMatch.shareSomeone("The Polish Ambassador", "Polish Ambassador"),
          "a leading The doesn't matter")
    check(PersonMatch.shareSomeone("Simon & Garfunkel", "Simon and Garfunkel"),
          "& and 'and' credit the same people")
    check(PersonMatch.shareSomeone("Kaytranada x Kali Uchis", "Kali Uchis"), "an x collab names both")
    check(PersonMatch.shareSomeone("Drake ft. Rihanna", "Rihanna"), "ft. names the guest")
    check(PersonMatch.shareSomeone("Calvin Harris, Dua Lipa", "Dua Lipa"), "a comma list names each")
    check(PersonMatch.people(in: "Lil Nas X") == ["lil nas"],
          "a trailing X doesn't vanish the credit, got \(PersonMatch.people(in: "Lil Nas X"))")
    check(PersonMatch.people(in: "  ").isEmpty, "a blank credit names nobody")

    check(!PersonMatch.shareSomeone("Carter Vail", "Martha High"), "two people stay two people")
    check(!PersonMatch.shareSomeone("Lexsoul Dancemachine", "The Polish Ambassador"),
          "two acts stay two acts")
    check(!PersonMatch.shareSomeone("Andy Shauf", "Andy Bell"), "a shared first name isn't a match")
}

// MARK: - Photos

/// A test picture: a soft left-to-right ramp with a dark disc ("a head")
/// at `head`, drawn at `size`.
func picture(size: Int, head: CGPoint, flip: Bool = false) -> CGImage {
    let context = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let s = CGFloat(size)
    for x in 0..<size {
        let t = CGFloat(x) / s
        let v = flip ? 1 - t : t
        context.setFillColor(red: v, green: v * 0.9, blue: v * 0.8, alpha: 1)
        context.fill(CGRect(x: CGFloat(x), y: 0, width: 1, height: s))
    }
    context.setFillColor(red: 0.05, green: 0.05, blue: 0.05, alpha: 1)
    context.fillEllipse(in: CGRect(x: head.x * s - s * 0.18, y: head.y * s - s * 0.18,
                                   width: s * 0.36, height: s * 0.36))
    return context.makeImage()!
}

/// `image` saved as a JPEG and read back: what a second download of the
/// same picture looks like.
func reencoded(_ image: CGImage, quality: CGFloat) -> CGImage {
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    CGImageDestinationFinalize(dest)
    let source = CGImageSourceCreateWithData(data, nil)!
    return CGImageSourceCreateImageAtIndex(source, 0, nil)!
}

func testPhotos() {
    let original = picture(size: 600, head: CGPoint(x: 0.35, y: 0.55))
    let a = PersonMatch.fingerprint(original)
    check(a != nil, "a photo fingerprints")
    check(PersonMatch.samePhoto(a, PersonMatch.fingerprint(original)), "the same photo matches itself")
    check(PersonMatch.samePhoto(a, PersonMatch.fingerprint(picture(size: 250, head: CGPoint(x: 0.35, y: 0.55)))),
          "the same photo at another size matches")
    check(PersonMatch.samePhoto(a, PersonMatch.fingerprint(reencoded(original, quality: 0.35))),
          "the same photo re-encoded matches")
    check(!PersonMatch.samePhoto(a, PersonMatch.fingerprint(picture(size: 600, head: CGPoint(x: 0.7, y: 0.4), flip: true))),
          "a different photo doesn't match")
    check(!PersonMatch.samePhoto(a, nil), "no fingerprint never matches")
    check(!PersonMatch.samePhoto(nil, nil), "two missing fingerprints aren't a match")
}

@main
struct PersonMatchTests {
    static func main() {
        testCredits()
        testPhotos()
        if failures > 0 {
            fputs("\(failures) failure(s)\n", stderr)
            exit(1)
        }
        print("person match tests passed")
    }
}
