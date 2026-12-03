import SwiftUI
import UIKit

/// Puts "Drome" in the share sheet's app row (next to Messages and Mail).
/// Tapping it opens the send screen inside the share sheet, so a hand-off
/// to someone on the same server is one more share target, not its own menu.
final class DromeHandoffActivity: UIActivity {
    private let song: Song
    private let session: AppSession

    init(song: Song, session: AppSession) {
        self.song = song
        self.session = session
        super.init()
    }

    override class var activityCategory: UIActivity.Category { .share }

    override var activityType: UIActivity.ActivityType? {
        UIActivity.ActivityType("drome.handoff")
    }

    override var activityTitle: String? { "Drome" }

    override var activityImage: UIImage? { Self.icon }

    override func canPerform(withActivityItems activityItems: [Any]) -> Bool { true }

    override var activityViewController: UIViewController? {
        let view = NavigationStack {
            SendHandoffView(song: song) { [weak self] in
                self?.activityDidFinish(true)
            }
        }
        .dromeSession(session)
        .preferredColorScheme(.dark)
        let host = UIHostingController(rootView: view)
        host.overrideUserInterfaceStyle = .dark
        return host
    }

    /// The Drome mark on the launch background, as a square app-style tile.
    private static let icon: UIImage? = {
        guard let logo = UIImage(named: "LaunchLogo") else { return nil }
        let side: CGFloat = 120
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
            .image { _ in
                // The share sheet doesn't mask custom icons, so round it like
                // the app icons beside it.
                let tile = CGRect(x: 0, y: 0, width: side, height: side)
                UIBezierPath(roundedRect: tile, cornerRadius: side * 0.225).addClip()
                (UIColor(named: "LaunchBackground") ?? .black).setFill()
                UIRectFill(tile)
                let fit = side * 0.7
                let scale = min(fit / logo.size.width, fit / logo.size.height)
                let size = CGSize(width: logo.size.width * scale, height: logo.size.height * scale)
                logo.draw(in: CGRect(
                    x: (side - size.width) / 2, y: (side - size.height) / 2,
                    width: size.width, height: size.height))
            }
    }()
}
