#if os(iOS) || os(macOS)
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Small alerts for links opened from outside the app: "Play this station?"
/// before a link starts audio from an address it names, and "not on your
/// server" when a shared album or artist can't be found.
#if os(macOS)
@MainActor
enum LinkPrompt {
    /// True when the person clicks `action`. False on "Not Now".
    static func confirm(title: String, message: String?, action: String) async -> Bool {
        // The app may still be coming to the front from the link.
        try? await Task.sleep(nanoseconds: 350_000_000)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message ?? ""
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Not Now")
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else {
            return alert.runModal() == .alertFirstButtonReturn
        }
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                continuation.resume(returning: response == .alertFirstButtonReturn)
            }
        }
    }

    static func notice(title: String, message: String) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = message
            alert.addButton(withTitle: "OK")
            if let window = NSApp.keyWindow ?? NSApp.mainWindow {
                alert.beginSheetModal(for: window) { _ in }
            } else {
                alert.runModal()
            }
        }
    }
}
#else
@MainActor
enum LinkPrompt {
    /// True when the person taps `action`. False on "Not Now", or when there
    /// was nowhere to show the alert.
    static func confirm(title: String, message: String?, action: String) async -> Bool {
        // The app may still be coming to the front from the link.
        try? await Task.sleep(nanoseconds: 350_000_000)
        guard let presenter = SongShare.topViewController(), !presenter.isBeingDismissed else { return false }
        return await withCheckedContinuation { continuation in
            let once = Once(continuation)
            let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Not Now", style: .cancel) { _ in once.resume(false) })
            let yes = UIAlertAction(title: action, style: .default) { _ in once.resume(true) }
            alert.addAction(yes)
            alert.preferredAction = yes
            presenter.present(alert, animated: true)
            // If UIKit couldn't show it (another sheet was mid-transition), don't wait forever.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                if alert.presentingViewController == nil { once.resume(false) }
            }
        }
    }

    static func notice(title: String, message: String) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let presenter = SongShare.topViewController(), !presenter.isBeingDismissed else { return }
            let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            presenter.present(alert, animated: true)
        }
    }

    /// Resumes its continuation at most once.
    private final class Once {
        private var continuation: CheckedContinuation<Bool, Never>?

        init(_ continuation: CheckedContinuation<Bool, Never>) {
            self.continuation = continuation
        }

        func resume(_ value: Bool) {
            continuation?.resume(returning: value)
            continuation = nil
        }
    }
}
#endif
#endif
