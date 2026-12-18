#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

extension UIColor {
    /// UIKit's `getHue`, returning whether the colour had an HSB form. A Mac
    /// converts to sRGB first: NSColor raises on catalog and grey colours, and
    /// its own `getHue` returns nothing.
    @discardableResult
    func readHSBA(_ hue: inout CGFloat, _ saturation: inout CGFloat,
                  _ brightness: inout CGFloat, _ alpha: inout CGFloat) -> Bool {
        #if os(macOS)
        guard let rgb = usingColorSpace(.sRGB) else { return false }
        rgb.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        return true
        #else
        return getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        #endif
    }

    /// UIKit's `getRed`, with the same Mac conversion as `readHSBA`.
    @discardableResult
    func readRGBA(_ red: inout CGFloat, _ green: inout CGFloat,
                  _ blue: inout CGFloat, _ alpha: inout CGFloat) -> Bool {
        #if os(macOS)
        guard let rgb = usingColorSpace(.sRGB) else { return false }
        rgb.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return true
        #else
        return getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        #endif
    }
}
