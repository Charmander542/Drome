#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

#if os(macOS)
/// The Mac has no launch intro (`LaunchSplash` is a UIKit view), but sign-in
/// draws the intro's lockup from the same measurements.
enum LaunchSplashView {}
#endif

#if os(iOS) || os(macOS)
/// The launch intro's lockup: the mark's geometry in the 220pt launch image
/// and the wordmark beside it. Sign-in draws the same lockup from these.
extension LaunchSplashView {
    /// The system launch image's natural point size (220pt @1x).
    static let logoSize: CGFloat = 220
    /// Height of the visible mark inside that image (white pills on black).
    static let markHeight: CGFloat = 74
    static let wordmark = "boop"
    static let wordmarkFont = "Comfortaa-Bold"
    static let wordmarkSize: CGFloat = 52
    static let gap: CGFloat = 14

    /// The mark's pieces in the 220pt launch image, measured from the @3x PNG:
    /// center x, width, height, all on one center line at y = 110. The dots
    /// stretch into short bars as the wave passes and settle back into circles.
    static let bars: [(x: CGFloat, width: CGFloat, height: CGFloat)] = [
        (58.87, 20.53, 35.52),
        (81.39, 20.51, 20.49),
        (103.89, 20.46, 57.51),
        (126.41, 20.44, 73.87),
        (148.93, 20.52, 35.52),
        (166.25, 10.29, 10.21),
    ]

    /// Left and right edges of the mark's ink in the 220pt logo.
    static let markInk: (min: CGFloat, max: CGFloat) = (
        bars.map { $0.x - $0.width / 2 }.min() ?? 0,
        bars.map { $0.x + $0.width / 2 }.max() ?? logoSize
    )

    /// The word's ink (not its advance box) relative to its drawing origin.
    static func inkBounds(of text: String, font: UIFont) -> CGRect {
        NSAttributedString(string: text, attributes: [.font: font]).boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesDeviceMetrics], context: nil)
    }

    /// `LaunchLogo` is a white mark on opaque black. Over the glows the black
    /// square would show, so keep only the mark: its brightness becomes alpha.
    /// Over plain black it is pixel-identical to the launch image. Sign-in
    /// shows it too, over its own glow.
    static func markImage() -> UIImage? {
        guard let source = UIImage(named: "LaunchLogo"), let cg = source.cgImage,
              let gray = CGContext(data: nil, width: cg.width, height: cg.height,
                                   bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpaceCreateDeviceGray(),
                                   bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return UIImage(named: "LaunchLogo") }
        gray.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        guard let mask = gray.makeImage() else { return source }
        let format = UIGraphicsImageRendererFormat()
        format.scale = source.scale
        format.opaque = false
        let size = source.size
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let c = ctx.cgContext
            c.translateBy(x: 0, y: size.height)
            c.scaleBy(x: 1, y: -1)
            c.clip(to: CGRect(origin: .zero, size: size), mask: mask)
            c.setFillColor(UIColor.white.cgColor)
            c.fill(CGRect(origin: .zero, size: size))
        }
    }
}
#endif
