#if os(macOS)
import AppKit
import SwiftUI

// The iPhone app's code names UIKit types throughout. On the Mac those names
// map onto their AppKit counterparts (or harmless stand-ins), so the shared
// code compiles unchanged and the iPhone build never sees any of this.

// MARK: - Images

typealias UIImage = NSImage

extension NSImage {
    enum Orientation: Int {
        case up, down, left, right, upMirrored, downMirrored, leftMirrored, rightMirrored
    }

    convenience init?(systemName: String) {
        self.init(systemSymbolName: systemName, accessibilityDescription: nil)
    }

    convenience init(cgImage: CGImage) {
        self.init(cgImage: cgImage, size: .zero)
    }

    convenience init(cgImage: CGImage, scale: CGFloat, orientation: Orientation) {
        let factor = max(scale, 1)
        self.init(cgImage: cgImage,
                  size: NSSize(width: CGFloat(cgImage.width) / factor,
                               height: CGFloat(cgImage.height) / factor))
    }

    var imageOrientation: Orientation { .up }

    /// Pixels per point of the best representation (UIKit's `scale`).
    var scale: CGFloat {
        guard size.width > 0, let rep = representations.first else { return 1 }
        let pixels = CGFloat(rep.pixelsWide)
        return pixels > 0 ? pixels / size.width : 1
    }

    var cgImage: CGImage? {
        var rect = CGRect(origin: .zero, size: size)
        return cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    func pngData() -> Data? {
        guard let cgImage else { return nil }
        return NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
    }

    func jpegData(compressionQuality: CGFloat) -> Data? {
        guard let cgImage else { return nil }
        return NSBitmapImageRep(cgImage: cgImage)
            .representation(using: .jpeg, properties: [.compressionFactor: compressionQuality])
    }

    func preparingThumbnail(of target: CGSize) -> NSImage? {
        resizedForCompat(to: target)
    }

    func byPreparingThumbnail(ofSize target: CGSize) async -> NSImage? {
        resizedForCompat(to: target)
    }

    func byPreparingForDisplay() async -> NSImage? { self }

    func preparingForDisplay() -> NSImage? { self }

    func withRenderingMode(_ mode: RenderingMode) -> NSImage {
        let copy = (self.copy() as? NSImage) ?? self
        copy.isTemplate = mode == .alwaysTemplate
        return copy
    }

    enum RenderingMode { case automatic, alwaysOriginal, alwaysTemplate }

    /// Drawn upright in the top-left-origin renderer context, like UIKit.
    func draw(at point: CGPoint) {
        draw(in: CGRect(origin: point, size: size), from: .zero, operation: .sourceOver,
             fraction: 1, respectFlipped: true, hints: nil)
    }

    func draw(in rect: CGRect, blendMode: CGBlendMode, alpha: CGFloat) {
        draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha,
             respectFlipped: true, hints: nil)
    }

    fileprivate func resizedForCompat(to target: CGSize) -> NSImage? {
        guard target.width > 0, target.height > 0, let source = cgImage else { return nil }
        let width = Int(target.width.rounded()), height = Int(target.height.rounded())
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { return nil }
        return NSImage(cgImage: scaled, size: target)
    }
}

extension Image {
    init(uiImage: NSImage) {
        self.init(nsImage: uiImage)
    }
}

extension ImageRenderer {
    /// UIKit's name for the rendered bitmap.
    @MainActor var uiImage: NSImage? { nsImage }
}

/// UIKit's image renderer: a top-left-origin context like UIKit's, drawn into
/// a bitmap and handed back as an image.
final class UIGraphicsImageRendererFormat {
    enum Range { case unspecified, automatic, extended, standard }
    /// Retina; renderers also run off the main thread, where NSScreen can't be asked.
    var scale: CGFloat = 2
    var opaque = false
    var preferredRange: Range = .standard

    init() {}

    static func `default`() -> UIGraphicsImageRendererFormat { UIGraphicsImageRendererFormat() }
    static func preferred() -> UIGraphicsImageRendererFormat { UIGraphicsImageRendererFormat() }
}

final class UIGraphicsImageRendererContext {
    let cgContext: CGContext
    let format: UIGraphicsImageRendererFormat

    init(cgContext: CGContext, format: UIGraphicsImageRendererFormat) {
        self.cgContext = cgContext
        self.format = format
    }

    func fill(_ rect: CGRect) { cgContext.fill(rect) }

    func fill(_ rect: CGRect, blendMode: CGBlendMode) {
        cgContext.saveGState()
        cgContext.setBlendMode(blendMode)
        cgContext.fill(rect)
        cgContext.restoreGState()
    }

    func stroke(_ rect: CGRect) { cgContext.stroke(rect) }

    func clip(to rect: CGRect) { cgContext.clip(to: rect) }
}

final class UIGraphicsImageRenderer {
    let size: CGSize
    let format: UIGraphicsImageRendererFormat

    init(size: CGSize, format: UIGraphicsImageRendererFormat = UIGraphicsImageRendererFormat()) {
        self.size = size
        self.format = format
    }

    convenience init(bounds: CGRect, format: UIGraphicsImageRendererFormat = UIGraphicsImageRendererFormat()) {
        self.init(size: bounds.size, format: format)
    }

    func image(actions: (UIGraphicsImageRendererContext) -> Void) -> NSImage {
        guard let context = makeContext() else { return NSImage(size: size) }
        draw(into: context, actions: actions)
        guard let rendered = context.makeImage() else { return NSImage(size: size) }
        return NSImage(cgImage: rendered, size: size)
    }

    func pngData(actions: (UIGraphicsImageRendererContext) -> Void) -> Data {
        image(actions: actions).pngData() ?? Data()
    }

    func jpegData(withCompressionQuality quality: CGFloat,
                  actions: (UIGraphicsImageRendererContext) -> Void) -> Data {
        image(actions: actions).jpegData(compressionQuality: quality) ?? Data()
    }

    private func makeContext() -> CGContext? {
        let scale = max(format.scale, 1)
        let width = Int((size.width * scale).rounded())
        let height = Int((size.height * scale).rounded())
        guard width > 0, height > 0 else { return nil }
        let alpha: CGImageAlphaInfo = format.opaque ? .noneSkipLast : .premultipliedLast
        return CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: alpha.rawValue)
    }

    private func draw(into context: CGContext, actions: (UIGraphicsImageRendererContext) -> Void) {
        let scale = max(format.scale, 1)
        context.scaleBy(x: scale, y: scale)
        // UIKit draws from the top-left corner.
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        actions(UIGraphicsImageRendererContext(cgContext: context, format: format))
        NSGraphicsContext.restoreGraphicsState()
    }
}

func UIRectFill(_ rect: CGRect) {
    NSGraphicsContext.current?.cgContext.fill(rect)
}

// MARK: - Colours and fonts

typealias UIColor = NSColor

extension Color {
    init(uiColor: NSColor) {
        self.init(nsColor: uiColor)
    }
}

extension NSColor {
    static var label: NSColor { .labelColor }
    static var secondaryLabel: NSColor { .secondaryLabelColor }
    static var tertiaryLabel: NSColor { .tertiaryLabelColor }
    static var systemBackground: NSColor { .windowBackgroundColor }
    static var secondarySystemBackground: NSColor { .controlBackgroundColor }
    static var systemGroupedBackground: NSColor { .windowBackgroundColor }
    static var separator: NSColor { .separatorColor }
    static var systemFill: NSColor { .quaternaryLabelColor }
}

typealias UIFont = NSFont

extension NSFont {
    /// UIKit's line height: ascender to descender plus leading.
    var lineHeight: CGFloat { ceil(ascender - descender + leading) }
}

/// Mac text doesn't follow Dynamic Type, so metrics scale by 1.
struct UIFontMetrics {
    static let `default` = UIFontMetrics(forTextStyle: .body)

    init(forTextStyle style: NSFont.TextStyle) {}

    func scaledValue(for value: CGFloat) -> CGFloat { value }
    func scaledFont(for font: NSFont) -> NSFont { font }
}

/// UIKit's insets (AppKit's `NSEdgeInsets` has no `.zero`).
struct UIEdgeInsets: Equatable, Sendable {
    var top: CGFloat = 0
    var left: CGFloat = 0
    var bottom: CGFloat = 0
    var right: CGFloat = 0

    static let zero = UIEdgeInsets()

    init() {}

    init(top: CGFloat, left: CGFloat, bottom: CGFloat, right: CGFloat) {
        self.top = top
        self.left = left
        self.bottom = bottom
        self.right = right
    }
}

// MARK: - The application, the device, the screen

struct UIBackgroundTaskIdentifier: Hashable, Sendable {
    let rawValue: Int
    static let invalid = UIBackgroundTaskIdentifier(rawValue: 0)
}

/// What the shared code asks of `UIApplication`, answered by AppKit. Scenes
/// don't exist on the Mac, so code that walks them finds none and moves on.
@preconcurrency @MainActor
final class UIApplication {
    enum State { case active, inactive, background }

    static let shared = UIApplication()

    // AppKit's own notification names (the raw strings, so no main-actor hop is needed).
    nonisolated static let didEnterBackgroundNotification = Notification.Name("NSApplicationDidResignActiveNotification")
    nonisolated static let willEnterForegroundNotification = Notification.Name("NSApplicationWillBecomeActiveNotification")
    nonisolated static let didBecomeActiveNotification = Notification.Name("NSApplicationDidBecomeActiveNotification")
    nonisolated static let willResignActiveNotification = Notification.Name("NSApplicationWillResignActiveNotification")
    nonisolated static let willTerminateNotification = Notification.Name("NSApplicationWillTerminateNotification")
    nonisolated static let didReceiveMemoryWarningNotification = Notification.Name("BoopMacDidReceiveMemoryWarning")
    nonisolated static let openSettingsURLString = "x-apple.systempreferences:"

    var applicationState: State {
        guard let app = NSApp else { return .active }
        if app.isHidden { return .background }
        return app.isActive ? .active : .inactive
    }

    /// The Mac never dims for an idle player; kept so the shared code can set it.
    var isIdleTimerDisabled = false

    /// The Mac app's windows, presented as one scene.
    var connectedScenes: [UIScene] { [UIWindowScene()] }

    func open(_ url: URL, options: [AnyHashable: Any] = [:],
              completionHandler: ((Bool) -> Void)? = nil) {
        let opened = NSWorkspace.shared.open(url)
        completionHandler?(opened)
    }

    func open(_ url: URL) async -> Bool {
        NSWorkspace.shared.open(url)
    }

    func canOpenURL(_ url: URL) -> Bool {
        NSWorkspace.shared.urlForApplication(toOpen: url) != nil
    }

    func beginBackgroundTask(withName name: String? = nil,
                             expirationHandler: (() -> Void)? = nil) -> UIBackgroundTaskIdentifier {
        .invalid
    }

    func beginBackgroundTask(expirationHandler: (() -> Void)? = nil) -> UIBackgroundTaskIdentifier {
        .invalid
    }

    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {}

    @discardableResult
    func sendAction(_ action: Selector, to target: Any?, from sender: Any?, for event: Any?) -> Bool {
        NSApp?.sendAction(action, to: target, from: sender) ?? false
    }
}

/// UIKit scenes, answered from the Mac app's windows so the shared code's
/// "key window" lookups (safe areas, window height) get real numbers.
@preconcurrency @MainActor
class UIScene {
    enum ActivationState { case unattached, foregroundActive, foregroundInactive, background }

    var activationState: ActivationState {
        guard let app = NSApp else { return .foregroundActive }
        if app.isHidden { return .background }
        return app.isActive ? .foregroundActive : .foregroundInactive
    }
}

@preconcurrency @MainActor
final class UIWindowScene: UIScene {
    var windows: [UIWindow] {
        (NSApp?.windows ?? []).filter(\.isVisible).map(UIWindow.init)
    }

    var keyWindow: UIWindow? {
        (NSApp?.keyWindow ?? NSApp?.mainWindow).map(UIWindow.init)
    }
}

@preconcurrency @MainActor
final class UIWindow {
    let nsWindow: NSWindow

    init(_ window: NSWindow) {
        nsWindow = window
    }

    var isKeyWindow: Bool { nsWindow.isKeyWindow }

    var bounds: CGRect { nsWindow.contentView?.bounds ?? CGRect(origin: .zero, size: nsWindow.frame.size) }

    var safeAreaInsets: UIEdgeInsets {
        guard let insets = nsWindow.contentView?.safeAreaInsets else { return .zero }
        return UIEdgeInsets(top: insets.top, left: insets.left, bottom: insets.bottom, right: insets.right)
    }
}

/// `#selector(UIResponder.resignFirstResponder)` and the keyboard notification
/// names, which the Mac never posts.
class UIResponder: NSObject {
    static let keyboardWillShowNotification = Notification.Name("BoopMacKeyboardWillShow")
    static let keyboardWillHideNotification = Notification.Name("BoopMacKeyboardWillHide")
    static let keyboardDidShowNotification = Notification.Name("BoopMacKeyboardDidShow")
    static let keyboardDidHideNotification = Notification.Name("BoopMacKeyboardDidHide")
    static let keyboardFrameEndUserInfoKey = "BoopMacKeyboardFrameEnd"

    @objc func resignFirstResponder() -> Bool { false }
}

enum UIUserInterfaceIdiom {
    case unspecified, phone, pad, tv, carPlay, mac, vision
}

@preconcurrency @MainActor
final class UIDevice {
    enum BatteryState { case unknown, unplugged, charging, full }

    static let current = UIDevice()

    var name: String { Host.current().localizedName ?? "Mac" }
    var model: String { "Mac" }
    var localizedModel: String { "Mac" }
    var systemName: String { "macOS" }
    var systemVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }
    var userInterfaceIdiom: UIUserInterfaceIdiom { .mac }
    var isBatteryMonitoringEnabled = false
    var batteryLevel: Float { -1 }
    var batteryState: BatteryState { .unknown }

    /// A stable per-install identifier, as `identifierForVendor` is on iOS.
    var identifierForVendor: UUID? {
        let key = "boop.mac.identifierForVendor"
        if let raw = UserDefaults.standard.string(forKey: key), let id = UUID(uuidString: raw) {
            return id
        }
        let id = UUID()
        UserDefaults.standard.set(id.uuidString, forKey: key)
        return id
    }
}

@preconcurrency @MainActor
final class UIScreen {
    static let main = UIScreen()
    var bounds: CGRect { NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900) }
    var scale: CGFloat { NSScreen.main?.backingScaleFactor ?? 2 }
    var nativeScale: CGFloat { scale }
    var brightness: CGFloat = 1
}

final class UIPasteboard {
    static let general = UIPasteboard()

    var string: String? {
        get { NSPasteboard.general.string(forType: .string) }
        set {
            NSPasteboard.general.clearContents()
            if let newValue { NSPasteboard.general.setString(newValue, forType: .string) }
        }
    }

    var url: URL? {
        get { NSPasteboard.general.string(forType: .URL).flatMap(URL.init(string:)) }
        set {
            NSPasteboard.general.clearContents()
            if let newValue { NSPasteboard.general.setString(newValue.absoluteString, forType: .URL) }
        }
    }

    var image: NSImage? {
        get { NSImage(pasteboard: NSPasteboard.general) }
        set {
            NSPasteboard.general.clearContents()
            if let newValue { NSPasteboard.general.writeObjects([newValue]) }
        }
    }

    var hasStrings: Bool { NSPasteboard.general.string(forType: .string) != nil }
    var hasURLs: Bool { NSPasteboard.general.string(forType: .URL) != nil }
}

// MARK: - Haptics → the trackpad

@preconcurrency @MainActor
final class UIImpactFeedbackGenerator {
    enum FeedbackStyle { case light, medium, heavy, soft, rigid }
    init(style: FeedbackStyle = .medium) {}
    func prepare() {}
    func impactOccurred() {
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }
    func impactOccurred(intensity: CGFloat) { impactOccurred() }
}

@preconcurrency @MainActor
final class UINotificationFeedbackGenerator {
    enum FeedbackType { case success, warning, error }
    init() {}
    func prepare() {}
    func notificationOccurred(_ type: FeedbackType) {
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }
}

@preconcurrency @MainActor
final class UISelectionFeedbackGenerator {
    init() {}
    func prepare() {}
    func selectionChanged() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
}

// MARK: - Accessibility

enum UIAccessibility {
    struct Notification: Hashable {
        let rawValue: String
        static let announcement = Notification(rawValue: "announcement")
        static let screenChanged = Notification(rawValue: "screenChanged")
        static let layoutChanged = Notification(rawValue: "layoutChanged")
    }

    static let reduceMotionStatusDidChangeNotification =
        Foundation.Notification.Name("NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification")
    static let voiceOverStatusDidChangeNotification = Foundation.Notification.Name("BoopMacVoiceOverStatus")

    static var isReduceMotionEnabled: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    static var isVoiceOverRunning: Bool {
        NSWorkspace.shared.isVoiceOverEnabled
    }

    static var isReduceTransparencyEnabled: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    }

    static func post(notification: Notification, argument: Any?) {
        guard notification == .announcement, let text = argument as? String else { return }
        DispatchQueue.main.async {
            guard let window = NSApp?.keyWindow else { return }
            NSAccessibility.post(element: window, notification: .announcementRequested,
                                 userInfo: [.announcement: text,
                                            .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
    }
}

// MARK: - Text input

/// AutoFill hints: AppKit's type has the same names (username, password, URL…).
typealias UITextContentType = NSTextContentType

enum UIKeyboardType {
    case `default`, asciiCapable, numbersAndPunctuation, URL, numberPad, phonePad,
         namePhonePad, emailAddress, decimalPad, twitter, webSearch, asciiCapableNumberPad
}

#endif
