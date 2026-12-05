import SwiftUI

// Shared by the phone lyrics sheet and the Apple TV lyrics stage.

/// How far through a word the singer is (0…1), attached to that word's
/// glyphs for `KaraokeSweepRenderer`.
struct KaraokeSweepProgress: TextAttribute {
    var value: Double
}

/// Draws tagged words dim, then the sung part bright through a gradient
/// mask whose edge moves left to right, so each word fills as it's sung
/// and the soft edge carries on into the next. Untagged runs draw as-is.
struct KaraokeSweepRenderer: TextRenderer {
    var unlitOpacity: Double
    /// Width of the soft edge, in points.
    var feather: CGFloat

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line {
                guard let progress = run[KaraokeSweepProgress.self]?.value else {
                    context.draw(run)
                    continue
                }
                if progress >= 1 {
                    context.draw(run)
                    continue
                }
                var dim = context
                dim.opacity = unlitOpacity
                dim.draw(run)
                guard progress > 0 else { continue }

                let bounds = run.typographicBounds.rect
                // Edge travels from just before the word to just past it, so
                // 0 shows nothing lit and 1 is fully lit with no fade left.
                let edge = bounds.minX - feather
                    + (bounds.width + 2 * feather) * CGFloat(progress)
                var lit = context
                lit.clipToLayer { mask in
                    mask.fill(
                        Path(bounds.insetBy(dx: -feather, dy: -feather)),
                        with: .linearGradient(
                            Gradient(colors: [.black, .clear]),
                            startPoint: CGPoint(x: edge - feather, y: bounds.midY),
                            endPoint: CGPoint(x: edge + feather, y: bounds.midY)))
                }
                lit.draw(run)
            }
        }
    }
}
