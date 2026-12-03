import SwiftUI
import UIKit

/// Short cold-launch flourish that picks up exactly where the system
/// `UILaunchScreen` leaves off: same 220pt `LaunchLogo` on `LaunchBackground`,
/// centered on the whole screen. The mark warms from white to the accent
/// color, swells a little, and fades. It never takes touches, so the UI
/// underneath is usable from the first frame.
///
/// Built on UIKit / Core Animation on purpose: SwiftUI drove this on the main
/// thread, and at launch the main thread is busy building Home, so the
/// animation stalled and skipped frames. Core Animation runs in the render
/// server and stays smooth while the app boots.
struct LaunchSplash: UIViewRepresentable {
    var onFinished: () -> Void

    /// Skipped for Reduce Motion and UI tests.
    static var shouldShow: Bool {
        if UIAccessibility.isReduceMotionEnabled { return false }
        return !ProcessInfo.processInfo.arguments.contains { $0.hasPrefix("-UITest") }
    }

    func makeUIView(context: Context) -> LaunchSplashView {
        LaunchSplashView(accent: UIColor(AccentStore.shared.color), onFinished: onFinished)
    }

    func updateUIView(_ uiView: LaunchSplashView, context: Context) {}
}

final class LaunchSplashView: UIView {
    /// The system launch image's natural point size (220pt @1x).
    static let logoSize: CGFloat = 220
    static let holdDuration: TimeInterval = 0.12
    static let tintDuration: TimeInterval = 0.25
    static let fadeDuration: TimeInterval = 0.30

    private let plain = UIImageView(image: UIImage(named: "LaunchLogo"))
    private let tinted: UIImageView
    private let logo = UIView()
    private let onFinished: () -> Void
    private var started = false

    init(accent: UIColor, onFinished: @escaping () -> Void) {
        self.onFinished = onFinished
        // The PNG is a white mark on opaque black, so multiplying by the accent
        // keeps black black and turns the mark the accent color.
        tinted = UIImageView(image: Self.multiplied(UIImage(named: "LaunchLogo"), by: accent))
        super.init(frame: .zero)
        backgroundColor = UIColor(named: "LaunchBackground") ?? .black
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        tinted.alpha = 0
        for view in [plain, tinted] {
            view.frame = CGRect(x: 0, y: 0, width: Self.logoSize, height: Self.logoSize)
            logo.addSubview(view)
        }
        addSubview(logo)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Center on the window, like the launch screen — not the safe area.
        guard let window else { return }
        let center = convert(CGPoint(x: window.bounds.midX, y: window.bounds.midY), from: window)
        logo.bounds = CGRect(x: 0, y: 0, width: Self.logoSize, height: Self.logoSize)
        logo.center = center
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, !started else { return }
        started = true
        setNeedsLayout()
        layoutIfNeeded()
        UIView.animate(withDuration: Self.tintDuration, delay: Self.holdDuration,
                       options: [.curveEaseOut]) {
            self.tinted.alpha = 1
            self.logo.transform = CGAffineTransform(scaleX: 1.05, y: 1.05)
        } completion: { _ in
            UIView.animate(withDuration: Self.fadeDuration, delay: 0, options: [.curveEaseIn]) {
                self.alpha = 0
                self.logo.transform = CGAffineTransform(scaleX: 1.12, y: 1.12)
            } completion: { _ in
                self.onFinished()
            }
        }
    }

    private static func multiplied(_ image: UIImage?, by color: UIColor) -> UIImage? {
        guard let image else { return nil }
        let format = UIGraphicsImageRendererFormat(for: .current)
        format.scale = image.scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: image.size, format: format).image { ctx in
            image.draw(at: .zero)
            color.setFill()
            ctx.fill(CGRect(origin: .zero, size: image.size), blendMode: .multiply)
        }
    }
}

#Preview {
    LaunchSplash {}
        .ignoresSafeArea()
}
