#if os(macOS)
import AVFoundation
import Foundation

/// The Mac has no audio session: output follows the system's Sound settings,
/// and nothing interrupts, ducks or reroutes an app the way a phone call or
/// Bluetooth does on iOS. This stand-in (it shadows AVFAudio's iOS-only class
/// in this module) answers the shared player code's questions with the Mac's
/// steady answers, so the players compile unchanged and simply never see an
/// interruption or route change.
final class AVAudioSession: NSObject, @unchecked Sendable {
    struct Category: RawRepresentable, Hashable, Sendable {
        let rawValue: String
        init(rawValue: String) { self.rawValue = rawValue }
        static let ambient = Category(rawValue: "AVAudioSessionCategoryAmbient")
        static let soloAmbient = Category(rawValue: "AVAudioSessionCategorySoloAmbient")
        static let playback = Category(rawValue: "AVAudioSessionCategoryPlayback")
        static let record = Category(rawValue: "AVAudioSessionCategoryRecord")
        static let playAndRecord = Category(rawValue: "AVAudioSessionCategoryPlayAndRecord")
        static let multiRoute = Category(rawValue: "AVAudioSessionCategoryMultiRoute")
    }

    struct Mode: RawRepresentable, Hashable, Sendable {
        let rawValue: String
        init(rawValue: String) { self.rawValue = rawValue }
        static let `default` = Mode(rawValue: "AVAudioSessionModeDefault")
        static let spokenAudio = Mode(rawValue: "AVAudioSessionModeSpokenAudio")
        static let moviePlayback = Mode(rawValue: "AVAudioSessionModeMoviePlayback")
        static let measurement = Mode(rawValue: "AVAudioSessionModeMeasurement")
        static let voiceChat = Mode(rawValue: "AVAudioSessionModeVoiceChat")
        static let videoChat = Mode(rawValue: "AVAudioSessionModeVideoChat")
        static let gameChat = Mode(rawValue: "AVAudioSessionModeGameChat")
        static let videoRecording = Mode(rawValue: "AVAudioSessionModeVideoRecording")
        static let voicePrompt = Mode(rawValue: "AVAudioSessionModeVoicePrompt")
    }

    struct CategoryOptions: OptionSet, Sendable {
        let rawValue: UInt
        init(rawValue: UInt) { self.rawValue = rawValue }
        static let mixWithOthers = CategoryOptions(rawValue: 0x1)
        static let duckOthers = CategoryOptions(rawValue: 0x2)
        static let allowBluetooth = CategoryOptions(rawValue: 0x4)
        static let allowBluetoothHFP = CategoryOptions(rawValue: 0x4)
        static let defaultToSpeaker = CategoryOptions(rawValue: 0x8)
        static let interruptSpokenAudioAndMixWithOthers = CategoryOptions(rawValue: 0x11)
        static let allowBluetoothA2DP = CategoryOptions(rawValue: 0x20)
        static let allowAirPlay = CategoryOptions(rawValue: 0x40)
        static let overrideMutedMicrophoneInterruption = CategoryOptions(rawValue: 0x80)
        static let bluetoothHighQualityRecording = CategoryOptions(rawValue: 1 << 19)
    }

    struct SetActiveOptions: OptionSet, Sendable {
        let rawValue: UInt
        init(rawValue: UInt) { self.rawValue = rawValue }
        static let notifyOthersOnDeactivation = SetActiveOptions(rawValue: 1)
    }

    enum RouteSharingPolicy: UInt, Sendable {
        case `default` = 0, longFormAudio = 1, independent = 2, longFormVideo = 3
    }

    enum InterruptionType: UInt, Sendable {
        case began = 1, ended = 0
    }

    struct InterruptionOptions: OptionSet, Sendable {
        let rawValue: UInt
        init(rawValue: UInt) { self.rawValue = rawValue }
        static let shouldResume = InterruptionOptions(rawValue: 1)
    }

    enum InterruptionReason: UInt, Sendable {
        case `default` = 0, appWasSuspended = 1, builtInMicMuted = 2, routeDisconnected = 4
    }

    enum RouteChangeReason: UInt, Sendable {
        case unknown = 0, newDeviceAvailable = 1, oldDeviceUnavailable = 2, categoryChange = 3
        case override = 4, wakeFromSleep = 6, noSuitableRouteForCategory = 7, routeConfigurationChange = 8
    }

    enum PortOverride: UInt, Sendable {
        case none = 0, speaker = 0x73706b72
    }

    struct Port: RawRepresentable, Hashable, Sendable {
        let rawValue: String
        init(rawValue: String) { self.rawValue = rawValue }
        static let lineIn = Port(rawValue: "LineIn")
        static let builtInMic = Port(rawValue: "MicrophoneBuiltIn")
        static let headsetMic = Port(rawValue: "MicrophoneWired")
        static let lineOut = Port(rawValue: "LineOut")
        static let headphones = Port(rawValue: "Headphones")
        static let bluetoothA2DP = Port(rawValue: "BluetoothA2DPOutput")
        static let builtInReceiver = Port(rawValue: "Receiver")
        static let builtInSpeaker = Port(rawValue: "Speaker")
        static let HDMI = Port(rawValue: "HDMIOutput")
        static let airPlay = Port(rawValue: "AirPlay")
        static let bluetoothLE = Port(rawValue: "BluetoothLE")
        static let bluetoothHFP = Port(rawValue: "BluetoothHFP")
        static let usbAudio = Port(rawValue: "USBAudio")
        static let carAudio = Port(rawValue: "CarAudio")
        static let virtual = Port(rawValue: "Virtual")
        static let PCI = Port(rawValue: "PCI")
        static let fireWire = Port(rawValue: "FireWire")
        static let displayPort = Port(rawValue: "DisplayPort")
        static let AVB = Port(rawValue: "AVB")
        static let thunderbolt = Port(rawValue: "Thunderbolt")
    }

    final class PortDescription: NSObject, @unchecked Sendable {
        let portType: Port
        let portName: String
        let uid: String

        init(portType: Port, portName: String, uid: String) {
            self.portType = portType
            self.portName = portName
            self.uid = uid
        }
    }

    final class RouteDescription: NSObject, @unchecked Sendable {
        let inputs: [PortDescription]
        let outputs: [PortDescription]

        init(inputs: [PortDescription], outputs: [PortDescription]) {
            self.inputs = inputs
            self.outputs = outputs
        }
    }

    static let interruptionNotification = Notification.Name("BoopMacAudioSessionInterruption")
    static let routeChangeNotification = Notification.Name("BoopMacAudioSessionRouteChange")
    static let mediaServicesWereLostNotification = Notification.Name("BoopMacAudioSessionMediaServicesLost")
    static let mediaServicesWereResetNotification = Notification.Name("BoopMacAudioSessionMediaServicesReset")
    static let silenceSecondaryAudioHintNotification = Notification.Name("BoopMacAudioSessionSilenceHint")

    private static let shared = AVAudioSession()

    static func sharedInstance() -> AVAudioSession { shared }

    private let lock = NSLock()
    private var storedCategory: Category = .playback
    private var storedMode: Mode = .default
    private var storedOptions: CategoryOptions = []
    private var storedPolicy: RouteSharingPolicy = .default

    var category: Category { lock.withLock { storedCategory } }
    var mode: Mode { lock.withLock { storedMode } }
    var categoryOptions: CategoryOptions { lock.withLock { storedOptions } }
    var routeSharingPolicy: RouteSharingPolicy { lock.withLock { storedPolicy } }

    /// The Mac's output, as far as the shared code needs to know: one local device.
    var currentRoute: RouteDescription {
        RouteDescription(
            inputs: [],
            outputs: [PortDescription(portType: .builtInSpeaker, portName: "Mac", uid: "boop-mac-output")])
    }

    var outputLatency: TimeInterval { 0 }
    var inputLatency: TimeInterval { 0 }
    var ioBufferDuration: TimeInterval { 0.005 }
    var sampleRate: Double { 48_000 }
    var preferredSampleRate: Double { 48_000 }
    var outputVolume: Float { 1 }
    var isOtherAudioPlaying: Bool { false }
    var secondaryAudioShouldBeSilencedHint: Bool { false }
    var isInputAvailable: Bool { true }
    var availableInputs: [PortDescription]? { nil }
    var preferredInput: PortDescription? { nil }

    func setCategory(_ category: Category) throws {
        lock.withLock { storedCategory = category }
    }

    func setCategory(_ category: Category, options: CategoryOptions) throws {
        lock.withLock {
            storedCategory = category
            storedOptions = options
        }
    }

    func setCategory(_ category: Category, mode: Mode, options: CategoryOptions = []) throws {
        lock.withLock {
            storedCategory = category
            storedMode = mode
            storedOptions = options
        }
    }

    func setCategory(_ category: Category, mode: Mode, policy: RouteSharingPolicy,
                     options: CategoryOptions = []) throws {
        lock.withLock {
            storedCategory = category
            storedMode = mode
            storedPolicy = policy
            storedOptions = options
        }
    }

    func setMode(_ mode: Mode) throws {
        lock.withLock { storedMode = mode }
    }

    func setActive(_ active: Bool, options: SetActiveOptions = []) throws {}
    func setPreferredSampleRate(_ sampleRate: Double) throws {}
    func setPreferredIOBufferDuration(_ duration: TimeInterval) throws {}
    func setPreferredInput(_ port: PortDescription?) throws {}
    func overrideOutputAudioPort(_ port: PortOverride) throws {}
    func setPrefersNoInterruptionsFromSystemAlerts(_ prefers: Bool) throws {}
    func setPrefersInterruptionOnRouteDisconnect(_ prefers: Bool) throws {}
    func setAllowHapticsAndSystemSoundsDuringRecording(_ allow: Bool) throws {}
}

// The userInfo keys of the notifications above (never posted on the Mac).
let AVAudioSessionInterruptionTypeKey = "AVAudioSessionInterruptionTypeKey"
let AVAudioSessionInterruptionOptionKey = "AVAudioSessionInterruptionOptionKey"
let AVAudioSessionInterruptionReasonKey = "AVAudioSessionInterruptionReasonKey"
let AVAudioSessionInterruptionWasSuspendedKey = "AVAudioSessionInterruptionWasSuspendedKey"
let AVAudioSessionRouteChangeReasonKey = "AVAudioSessionRouteChangeReasonKey"
let AVAudioSessionRouteChangePreviousRouteKey = "AVAudioSessionRouteChangePreviousRouteKey"
let AVAudioSessionSilenceSecondaryAudioHintTypeKey = "AVAudioSessionSilenceSecondaryAudioHintTypeKey"
/// The Objective-C names some code uses for the route types.
typealias AVAudioSessionRouteDescription = AVAudioSession.RouteDescription
typealias AVAudioSessionPortDescription = AVAudioSession.PortDescription
#endif
