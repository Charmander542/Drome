import SwiftUI
import UIKit

/// Cold-launch intro, after Aura's `SplashScreen` (adrbn/aura, GPL-3.0): black
/// field, soft drifting glows in the accent color blooming in behind, a little
/// film grain, and the wordmark arriving under the mark. Here the logo comes
/// first — it starts on the exact frame the system `UILaunchScreen` leaves
/// (220pt `LaunchLogo`, window-centered) — and a smooth wave rolls across its
/// bars, left to right; then it lifts and "boop" (Comfortaa Bold) rises into place beneath
/// it a letter at a time. Holds a beat, then fades out over 0.8s like Aura's.
/// A tap skips straight to the fade.
///
/// Built on UIKit / Core Animation on purpose: SwiftUI drove the old splash on
/// the main thread, and at launch the main thread is busy building Home, so
/// the animation stalled and skipped frames. Core Animation runs in the render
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
    /// Height of the visible mark inside that image (white pills on black).
    static let markHeight: CGFloat = 74
    static let wordmark = "boop"
    static let wordmarkFont = "Comfortaa-Bold"
    static let wordmarkSize: CGFloat = 52
    static let gap: CGFloat = 14

    /// The wave: two crests roll across the bars, easing in from and back out
    /// to the logo's resting shape.
    static let waveDuration: TimeInterval = 1.3
    static let wavePeriod: TimeInterval = 0.65
    static let waveEase: TimeInterval = 0.32
    /// How far a crest raises each bar, in points (the same for every bar, so
    /// it reads as one wave rather than separate meters).
    static let waveHeight: CGFloat = 18
    /// Each bar trails its left neighbor by this fraction of a wave.
    static let waveLag: Double = 0.14
    /// The lift starts as the wave settles.
    static let liftDelay: TimeInterval = 1.15
    static let liftDuration: TimeInterval = 0.9
    static let textDelay: TimeInterval = 1.37
    static let letterStagger: TimeInterval = 0.06
    static let textDuration: TimeInterval = 0.95
    static let bloomDuration: TimeInterval = 1.8
    /// Like Aura: hold a beat after the wordmark lands (~2.2s here), then fade.
    static let holdUntil: TimeInterval = 2.85
    static let fadeDuration: TimeInterval = 0.8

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

    private let accent: UIColor
    private let onFinished: () -> Void
    private var started = false
    private var running = false
    private var finishing = false
    private var activationObserver: NSObjectProtocol?
    private var readiness: CADisplayLink?
    private var smoothFrames = 0
    private var lastTick: CFTimeInterval = 0
    private var waitStarted: CFTimeInterval = 0

    /// Glows + grain. Starts invisible so frame zero matches the launch screen.
    private let atmosphere = UIView()
    private var blobs: [(layer: CAGradientLayer, size: CGFloat, offset: CGPoint, scale: CGFloat)] = []
    private let grain = CALayer()

    /// Holds the still image (frame zero, identical to the launch screen) and
    /// the bar layers that replace it when the animation starts.
    private let logo = UIView()
    private let still = UIImageView(image: LaunchSplashView.markImage())
    private var barLayers: [CALayer] = []
    /// Clips the letters so they rise out of an invisible edge below the mark.
    private let textClip = UIView()
    private var letters: [UILabel] = []

    init(accent: UIColor, onFinished: @escaping () -> Void) {
        self.accent = accent
        self.onFinished = onFinished
        super.init(frame: .zero)
        backgroundColor = UIColor(named: "LaunchBackground") ?? .black
        accessibilityElementsHidden = true

        atmosphere.alpha = 0
        atmosphere.isUserInteractionEnabled = false
        addSubview(atmosphere)
        buildBlobs()
        grain.backgroundColor = Self.grainTile().map { UIColor(patternImage: $0).cgColor }
        // Overlay like Aura's: specks show on the glows, black stays black.
        // Kept faint: at 0.10 it read as too grainy on a phone.
        grain.compositingFilter = "overlayBlendMode"
        grain.opacity = 0.05
        atmosphere.layer.addSublayer(grain)

        still.contentMode = .scaleAspectFit
        still.frame = CGRect(x: 0, y: 0, width: Self.logoSize, height: Self.logoSize)
        logo.addSubview(still)
        buildBars()
        addSubview(logo)

        textClip.clipsToBounds = true
        textClip.isUserInteractionEnabled = false
        addSubview(textClip)
        buildLetters()

        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(skip)))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: Layout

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

    /// Sized so the word's ink is exactly as wide as the mark's: the "b" starts
    /// where the first bar starts and the "p" ends where the last dot ends.
    private lazy var wordFont: UIFont = {
        let base = UIFont(name: Self.wordmarkFont, size: Self.wordmarkSize)
            ?? UIFont.systemFont(ofSize: Self.wordmarkSize, weight: .bold)
        let ink = Self.inkBounds(of: Self.wordmark, font: base)
        guard ink.width > 0 else { return base }
        return base.withSize(Self.wordmarkSize * (Self.markInk.max - Self.markInk.min) / ink.width)
    }()

    /// How far the mark rises so mark + wordmark sit centered together.
    private var lift: CGFloat {
        (Self.markHeight + Self.gap + wordFont.lineHeight) / 2 - Self.markHeight / 2
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Center on the window, like the launch screen — not the safe area.
        guard let window else { return }
        let center = convert(CGPoint(x: window.bounds.midX, y: window.bounds.midY), from: window)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        atmosphere.frame = bounds
        for blob in blobs {
            blob.layer.bounds = CGRect(x: 0, y: 0, width: blob.size, height: blob.size)
            blob.layer.position = CGPoint(x: center.x + blob.offset.x, y: center.y + blob.offset.y)
        }
        // Oversized so the jitter never shows an edge.
        grain.frame = bounds.insetBy(dx: -64, dy: -64)
        CATransaction.commit()

        logo.bounds = CGRect(x: 0, y: 0, width: Self.logoSize, height: Self.logoSize)
        logo.center = center

        let font = wordFont
        let total = NSAttributedString(string: Self.wordmark, attributes: [.font: font]).size()
        let ink = Self.inkBounds(of: Self.wordmark, font: font)
        let top = center.y - lift + Self.markHeight / 2 + Self.gap
        // Put the word's drawing origin where its ink's left edge meets the
        // mark's, with a little slack inside the clip on both sides.
        let pad: CGFloat = 6
        let origin = center.x - Self.logoSize / 2 + Self.markInk.min - ink.minX
        textClip.frame = CGRect(x: origin - pad, y: top,
                                width: ceil(total.width) + pad * 2, height: ceil(font.lineHeight) + 4)
        for (i, label) in letters.enumerated() {
            // Lay each letter where it sits in the whole word, kerning included.
            let prefix = String(Self.wordmark.prefix(i))
            let x = NSAttributedString(string: prefix, attributes: [.font: font]).size().width
            let w = ceil(label.intrinsicContentSize.width) + 4
            // bounds + center, not frame: the letters carry a transform.
            label.bounds = CGRect(x: 0, y: 0, width: w, height: ceil(font.lineHeight))
            label.center = CGPoint(x: pad + x + w / 2, y: ceil(font.lineHeight) / 2)
        }
    }

    // MARK: Animation

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard let window, !started else { return }
        started = true
        setNeedsLayout()
        layoutIfNeeded()
        // Frame zero matches the launch screen, so waiting is invisible. Starting
        // now would not be: iOS keeps its launch image up until the scene is
        // active and the app has finished its first heavy work, and animations
        // committed meanwhile play out behind it — you'd see a crossfade to the
        // end state instead of the entrance.
        if window.windowScene?.activationState == .foregroundActive {
            waitForSmoothFrames()
        } else {
            activationObserver = NotificationCenter.default.addObserver(
                forName: UIScene.didActivateNotification, object: window.windowScene, queue: .main
            ) { [weak self] _ in
                self?.waitForSmoothFrames()
            }
        }
    }

    /// Starts once the main thread is drawing steadily (a run of on-time
    /// frames), i.e. the launch image is gone and boot work has settled.
    private func waitForSmoothFrames() {
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        activationObserver = nil
        guard readiness == nil, !running else { return }
        waitStarted = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(readinessTick(_:)))
        link.add(to: .main, forMode: .common)
        readiness = link
    }

    @objc private func readinessTick(_ link: CADisplayLink) {
        let frame = max(link.targetTimestamp - link.timestamp, 1.0 / 120)
        // Late if frames were skipped since the last tick, or this one ran late.
        let skipped = lastTick > 0 && link.timestamp - lastTick > frame * 2.5
        let late = CACurrentMediaTime() - link.timestamp > frame * 2.5
        lastTick = link.timestamp
        smoothFrames = (skipped || late) ? 0 : smoothFrames + 1
        // ~0.2s of clean frames also covers the system's launch-screen fade;
        // never wait more than 2.5s.
        if smoothFrames >= 12 || CACurrentMediaTime() - waitStarted > 2.5 {
            link.invalidate()
            readiness = nil
            run()
        }
    }

    private func run() {
        guard !running, !finishing else { return }
        running = true

        UIView.animate(withDuration: 1.1, delay: 0.05, options: [.curveEaseOut]) {
            self.atmosphere.alpha = 1
        }
        bloom()
        jitterGrain()
        waveBars()

        UIView.animate(withDuration: Self.liftDuration, delay: Self.liftDelay,
                       usingSpringWithDamping: 0.86, initialSpringVelocity: 0, options: []) {
            self.logo.transform = CGAffineTransform(translationX: 0, y: -self.lift)
        }

        for (i, letter) in letters.enumerated() {
            let delay = Self.textDelay + Double(i) * Self.letterStagger
            UIView.animate(withDuration: Self.textDuration, delay: delay,
                           usingSpringWithDamping: 0.78, initialSpringVelocity: 0, options: []) {
                letter.transform = .identity
            }
            UIView.animate(withDuration: 0.45, delay: delay, options: [.curveEaseOut]) {
                letter.alpha = 1
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdUntil) { [weak self] in
            self?.finish()
        }
    }

    @objc private func skip() { finish() }

    private func finish() {
        guard !finishing else { return }
        finishing = true
        readiness?.invalidate()
        readiness = nil
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        // The app underneath is usable as soon as the fade starts.
        isUserInteractionEnabled = false
        UIView.animate(withDuration: Self.fadeDuration, delay: 0,
                       options: [.curveEaseOut, .beginFromCurrentState]) {
            self.alpha = 0
        } completion: { _ in
            self.onFinished()
        }
    }

    /// Swaps the still mark for its bars and rolls a smooth wave across them:
    /// every bar rises and falls on the same soft curve, each a little behind
    /// its left neighbor, and the whole thing eases in from and back out to
    /// the logo's shape. Height only (not scale), so the round ends stay round.
    private func waveBars() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        still.isHidden = true
        barLayers.forEach { $0.isHidden = false }
        CATransaction.commit()

        let samples = 96
        let times = (0...samples).map { Double($0) / Double(samples) * Self.waveDuration }
        func smoothstep(_ x: Double) -> Double {
            let t = min(max(x, 0), 1)
            return t * t * (3 - 2 * t)
        }
        for (i, layer) in barLayers.enumerated() {
            // The layer is the piece plus a little slack; only the piece grows.
            let rest = layer.bounds.height
            let wave = CAKeyframeAnimation(keyPath: "bounds.size.height")
            wave.values = times.map { t -> CGFloat in
                let envelope = smoothstep(t / Self.waveEase) * smoothstep((Self.waveDuration - t) / Self.waveEase)
                let phase = t / Self.wavePeriod - Double(i) * Self.waveLag
                let rise = (1 - cos(2 * .pi * phase)) / 2   // 0…1, smooth at both ends
                return rest + Self.waveHeight * CGFloat(envelope * rise)
            }
            wave.duration = Self.waveDuration
            wave.calculationMode = .linear
            layer.add(wave, forKey: "wave")
        }
    }

    /// Glows grow in from 0.6× and wander a little, like Aura's aurora.
    private func bloom() {
        for (i, blob) in blobs.enumerated() {
            let grow = CABasicAnimation(keyPath: "transform.scale")
            grow.fromValue = 0.6
            grow.toValue = blob.scale
            grow.duration = Self.bloomDuration
            grow.timingFunction = CAMediaTimingFunction(name: .easeOut)
            blob.layer.transform = CATransform3DMakeScale(blob.scale, blob.scale, 1)
            blob.layer.add(grow, forKey: "bloom")

            let drift = CABasicAnimation(keyPath: "position")
            drift.isAdditive = true
            drift.fromValue = NSValue(cgPoint: .zero)
            let dx: CGFloat = [30, -25, 20, 60][i % 4]
            let dy: CGFloat = [25, 30, -20, 50][i % 4]
            drift.toValue = NSValue(cgPoint: CGPoint(x: dx, y: dy))
            drift.duration = 2.6 + Double(i) * 0.4
            drift.autoreverses = true
            drift.repeatCount = .infinity
            drift.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            blob.layer.add(drift, forKey: "drift")
        }
    }

    /// Aura redraws its grain ~8×/s; sliding one tile in steps reads the same.
    private func jitterGrain() {
        let base = grain.position
        let shake = CAKeyframeAnimation(keyPath: "position")
        shake.values = [(0, 0), (31, -17), (-23, 41), (47, 9), (-39, -29), (13, 53), (-51, 21), (27, -45)]
            .map { NSValue(cgPoint: CGPoint(x: base.x + CGFloat($0.0), y: base.y + CGFloat($0.1))) }
        shake.calculationMode = .discrete
        shake.duration = 1
        shake.repeatCount = .infinity
        grain.add(shake, forKey: "grain")
    }

    // MARK: Pieces

    /// Aura's four glows (offsets from center, sizes, opacities), tinted with
    /// the accent. Pink was Aura's icon color; ours is whatever the user picked.
    private func buildBlobs() {
        let specs: [(size: CGFloat, offset: CGPoint, scale: CGFloat, inner: CGFloat, mid: CGFloat, white: Bool)] = [
            (440, CGPoint(x: -80, y: -200), 1.15, 0.60, 0.28, false), // top-left
            (380, CGPoint(x: 100, y: 50), 1.10, 0.46, 0.20, false),   // center-right
            (360, CGPoint(x: -40, y: 250), 1.20, 0.34, 0.14, false),  // bottom
            (300, CGPoint(x: 0, y: -50), 1.00, 0.14, 0.0, true),      // highlight
        ]
        // Aura blurs these by 65pt, which spreads them into one wash. A blur at
        // launch is costly, so draw them that way instead: ~1.5× wider with a
        // long, soft falloff and slightly lower peaks.
        let spread: CGFloat = 1.5
        let falloff: [(at: CGFloat, keep: CGFloat)] = [
            (0, 1), (0.18, 0.9), (0.36, 0.66), (0.54, 0.4), (0.72, 0.18), (0.88, 0.05), (1, 0),
        ]
        for spec in specs {
            let layer = CAGradientLayer()
            layer.type = .radial
            layer.startPoint = CGPoint(x: 0.5, y: 0.5)
            layer.endPoint = CGPoint(x: 1, y: 1)
            let base = spec.white ? UIColor.white : accent
            let peak = spec.inner * 0.85
            layer.colors = falloff.map { base.withAlphaComponent(peak * $0.keep).cgColor }
            layer.locations = falloff.map { NSNumber(value: Double($0.at)) }
            atmosphere.layer.addSublayer(layer)
            blobs.append((layer, spec.size * spread, spec.offset, spec.scale))
        }
    }

    /// Each bar is its own slice of the logo image, at the exact spot it was
    /// cut from, so at rest the bars are pixel-for-pixel the still mark (the
    /// logo's pill ends aren't true semicircles; drawn shapes would differ).
    /// Only the straight middle of a slice stretches; the ends never distort.
    private func buildBars() {
        guard let image = still.image, let cg = image.cgImage else { return }
        let scale = image.scale
        let full = CGRect(x: 0, y: 0, width: cg.width, height: cg.height)
        for bar in Self.bars {
            let piece = CGRect(x: (bar.x - bar.width / 2) * scale,
                               y: (Self.logoSize / 2 - bar.height / 2) * scale,
                               width: bar.width * scale, height: bar.height * scale)
            // Whole pixels, with slack for the antialiased edge.
            let px = piece.integral.insetBy(dx: -2, dy: -2).intersection(full)
            guard let slice = cg.cropping(to: px) else { continue }
            let layer = CALayer()
            layer.contents = slice
            layer.contentsScale = scale
            layer.frame = CGRect(x: px.minX / scale, y: px.minY / scale,
                                 width: px.width / scale, height: px.height / scale)
            let end = ceil(bar.width / 2 * scale) + 3
            let middle = max(1, px.height - 2 * end)
            layer.contentsCenter = CGRect(x: 0, y: (px.height - middle) / 2 / px.height,
                                          width: 1, height: middle / px.height)
            layer.isHidden = true
            logo.layer.addSublayer(layer)
            barLayers.append(layer)
        }
    }

    private func buildLetters() {
        let font = wordFont
        for ch in Self.wordmark {
            let label = UILabel()
            label.text = String(ch)
            label.font = font
            label.textColor = .white
            label.alpha = 0
            // Starts below the clip's bottom edge, out of sight.
            label.transform = CGAffineTransform(translationX: 0, y: font.lineHeight * 0.95)
            textClip.addSubview(label)
            letters.append(label)
        }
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

    /// A small tile of random gray specks, drawn once.
    private static func grainTile() -> UIImage? {
        let side = 96, step = 2
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        var rng = SystemRandomNumberGenerator()
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { ctx in
            for y in stride(from: 0, to: side, by: step) {
                for x in stride(from: 0, to: side, by: step) {
                    let v = CGFloat(UInt8.random(in: 0...255, using: &rng)) / 255
                    UIColor(white: v, alpha: 1).setFill()
                    ctx.fill(CGRect(x: x, y: y, width: step, height: step))
                }
            }
        }
    }
}

#Preview {
    LaunchSplash {}
        .ignoresSafeArea()
}
