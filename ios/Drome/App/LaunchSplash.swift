import SwiftUI
import UIKit

/// Short cold-launch flourish that picks up exactly where the system
/// `UILaunchScreen` leaves off: same 220pt `LaunchLogo`, centered, on
/// `LaunchBackground`. The mark warms from white to the accent color, swells
/// a little, and fades — 0.55s total. It never takes touches, so the UI
/// underneath is usable from the first frame.
struct LaunchSplash: View {
    var onFinished: () -> Void

    @State private var tinted = false
    @State private var gone = false

    /// Matches the system launch image's natural point size (220pt @1x).
    private static let logoSize: CGFloat = 220
    private static let tintDuration = 0.25
    private static let fadeDuration = 0.30

    /// Skipped for Reduce Motion and UI tests.
    static var shouldShow: Bool {
        if UIAccessibility.isReduceMotionEnabled { return false }
        return !ProcessInfo.processInfo.arguments.contains { $0.hasPrefix("-UITest") }
    }

    var body: some View {
        ZStack {
            Color("LaunchBackground")
                .ignoresSafeArea()
            Image("LaunchLogo")
                .resizable()
                .interpolation(.high)
                .frame(width: Self.logoSize, height: Self.logoSize)
                .colorMultiply(tinted ? AccentStore.shared.color : .white)
                .scaleEffect(gone ? 1.12 : (tinted ? 1.05 : 1))
        }
        // Flatten first: the logo PNG is opaque black, so fading the layers
        // separately would show its square as a darker box over the UI.
        .compositingGroup()
        .opacity(gone ? 0 : 1)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task {
            withAnimation(.easeOut(duration: Self.tintDuration)) { tinted = true }
            try? await Task.sleep(for: .seconds(Self.tintDuration))
            withAnimation(.easeIn(duration: Self.fadeDuration)) { gone = true }
            try? await Task.sleep(for: .seconds(Self.fadeDuration))
            onFinished()
        }
    }
}

#Preview {
    LaunchSplash {}
}
