#if os(iOS)
import Combine
import SwiftUI
import UIKit

/// Karaoke on the big screen. With a TV attached (AirPlay screen mirroring
/// to an Apple TV, or a cable), the lane, lyrics and score go on the TV and
/// the phone becomes the mic. The TV mirrors the phone the rest of the time.
///
/// iOS 27 offers the TV only while a view controller asks for it (a scene
/// accessory, registered by `KaraokeStageHost`). Earlier versions hand every
/// app a scene for the TV; the stage shows there only while a song is on.
@MainActor
final class KaraokeStageCenter: ObservableObject {
    static let shared = KaraokeStageCenter()

    /// The song being sung, if any.
    @Published var model: KaraokeGameModel? {
        didSet { refreshShowing() }
    }

    /// TV windows showing the stage right now.
    @Published private(set) var showingCount = 0

    func stageAppeared() {
        showingCount += 1
        refreshShowing()
    }

    func stageDisappeared() {
        showingCount = max(0, showingCount - 1)
        refreshShowing()
    }

    private func refreshShowing() {
        model?.stageShowing = showingCount > 0
    }
}

// MARK: - TV scene

final class KaraokeStageSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var accessory = false
    private var watching: AnyCancellable?
    private var counted = false

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        // Scene accessories are iOS 27 SDK API (Xcode 27, Swift 6.4); Xcode 26
        // builds take the iOS 26 path, where the system offers every app the TV.
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            accessory = connectionOptions.sceneAccessoryUserInfo != nil
        }
        #endif
        MainActor.assumeIsolated {
            let center = KaraokeStageCenter.shared
            if accessory {
                // Asked for by a karaoke screen: always the stage.
                show(on: windowScene)
            } else {
                // Offered by the system (iOS 26 and earlier): stay out of the
                // way, so the TV mirrors the phone, until a song starts.
                watching = center.$model
                    .map { $0 != nil }
                    .removeDuplicates()
                    .receive(on: RunLoop.main)
                    .sink { [weak self, weak windowScene] active in
                        guard let self, let windowScene else { return }
                        MainActor.assumeIsolated {
                            if active { self.show(on: windowScene) } else { self.hide() }
                        }
                    }
            }
        }
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        watching = nil
        MainActor.assumeIsolated { hide() }
    }

    @MainActor
    private func show(on scene: UIWindowScene) {
        guard window == nil else { return }
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: KaraokeStageRoot())
        host.view.backgroundColor = .black
        window.rootViewController = host
        window.isUserInteractionEnabled = false
        window.overrideUserInterfaceStyle = .dark
        window.isHidden = false
        self.window = window
        if !counted {
            counted = true
            KaraokeStageCenter.shared.stageAppeared()
        }
    }

    /// Takes the stage down; the TV goes back to mirroring the phone (the
    /// window has to leave the scene for that, not just hide).
    @MainActor
    private func hide() {
        window?.isHidden = true
        window?.windowScene = nil
        window = nil
        if counted {
            counted = false
            KaraokeStageCenter.shared.stageDisappeared()
        }
    }
}

// MARK: - Asking for the TV (iOS 27)

/// Sits behind the karaoke screen. On iOS 27 it registers the scene
/// accessory that puts the stage on a connected TV; leaving the screen
/// takes the stage away again.
struct KaraokeStageHost: UIViewControllerRepresentable {
    @ObservedObject var model: KaraokeGameModel

    func makeUIViewController(context: Context) -> KaraokeStageHostController {
        let controller = KaraokeStageHostController()
        controller.view.isUserInteractionEnabled = false
        controller.view.backgroundColor = .clear
        return controller
    }

    func updateUIViewController(_ controller: KaraokeStageHostController, context: Context) {
        // Only once there's something to sing (no point lighting up the TV
        // for a spinner or an error), and through the results.
        controller.wantsStage = model.judge != nil
    }
}

final class KaraokeStageHostController: UIViewController {
    var wantsStage = false {
        didSet {
            guard wantsStage != oldValue else { return }
            update()
        }
    }

    private var registration: AnyObject?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        update()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        unregister()
    }

    private func update() {
        if wantsStage, viewIfLoaded?.window != nil {
            register()
        } else {
            unregister()
        }
    }

    private func register() {
        guard registration == nil else { return }
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            let configuration = UISceneConfiguration(name: "Boop-KaraokeStage",
                                                     sessionRole: .windowExternalDisplayNonInteractive)
            configuration.delegateClass = KaraokeStageSceneDelegate.self
            let accessory = UISceneAccessory.externalNonInteractive(sceneConfiguration: configuration,
                                                                    userInfo: "karaoke-stage" as NSString)
            registration = registerSceneAccessory(accessory)
        }
        #endif
    }

    private func unregister() {
        guard let registration else { return }
        #if compiler(>=6.4)
        if #available(iOS 27.0, *), let registration = registration as? UISceneAccessoryRegistration {
            unregisterSceneAccessory(registration)
        }
        #else
        _ = registration
        #endif
        self.registration = nil
    }
}

// MARK: - What the TV shows

/// Follows whichever song is on; a quiet title card between songs.
struct KaraokeStageRoot: View {
    @ObservedObject private var center = KaraokeStageCenter.shared

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let model = center.model {
                KaraokeStageView(model: model)
            } else {
                idle
            }
        }
        .preferredColorScheme(.dark)
    }

    private var idle: some View {
        VStack(spacing: 18) {
            Image(systemName: "music.mic")
                .font(.system(size: 80, weight: .semibold))
            Text("Boop Karaoke")
                .font(ArcadeStyle.display(54))
        }
        .foregroundStyle(.white.opacity(0.85))
    }
}

struct KaraokeStageView: View {
    @ObservedObject var model: KaraokeGameModel
    @Environment(\.dromeAccent) private var accent

    var body: some View {
        ZStack {
            ArcadeBackdrop(accent: accent)
            switch model.phase {
            case .results:
                if let result = model.result {
                    KaraokeStageResults(model: model, result: result, accent: accent)
                }
            case .scoring:
                VStack(spacing: 24) {
                    ProgressView().controlSize(.large).tint(.white)
                    Text("Scoring…").font(.system(size: 40, weight: .bold)).foregroundStyle(.white)
                }
            case .failed:
                titleCard
            case .loading:
                titleCard
            default:
                singing
            }
        }
    }

    private var titleCard: some View {
        HStack(spacing: 48) {
            RemoteImage(url: model.artworkURL)
                .frame(width: 360, height: 360)
                .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                .shadow(color: accent.opacity(0.5), radius: 40)
            VStack(alignment: .leading, spacing: 12) {
                Text("UP NEXT")
                    .font(ArcadeStyle.label(22))
                    .foregroundStyle(.white.opacity(0.7))
                Text(model.launch.song.title)
                    .font(ArcadeStyle.display(64))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.5)
                Text(model.artistName)
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .padding(80)
    }

    private var singing: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.launch.song.title)
                        .font(.system(size: 34, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text([model.artistName, model.launch.difficulty.title].filter { !$0.isEmpty }
                        .joined(separator: " · "))
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(.white.opacity(0.7))
                }
                Spacer()
                KaraokeScoreBadge(score: model.liveScore, combo: model.combo, big: true)
            }
            .padding(.horizontal, 64)
            .padding(.top, 40)
            ZStack(alignment: .top) {
                KaraokeLane(model: model, accent: accent, big: true)
                    .padding(.vertical, 24)
                KaraokeJudgementFlash(flash: model.flash, big: true)
                    .padding(.top, 8)
                if model.isParty {
                    TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                        KaraokePartyBanner(model: model, big: true)
                    }
                    .padding(.top, 16)
                }
            }
            .frame(maxHeight: .infinity)
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !model.isLive)) { _ in
                KaraokeLyricsPanel(lines: model.lyrics, nowMs: model.lyricsNowMs, big: true)
                    .padding(.horizontal, 80)
            }
            .frame(height: 200)
            .padding(.bottom, 40)
        }
        .overlay {
            if case .countdown(let count) = model.phase {
                Text("\(count)")
                    .font(ArcadeStyle.numerals(260))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.black.opacity(0.5))
            } else if case .paused(let reason) = model.phase {
                Text(reason)
                    .font(.system(size: 56, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.black.opacity(0.6))
            }
        }
    }
}

/// The score for the room: big number, grade, the party board.
struct KaraokeStageResults: View {
    @ObservedObject var model: KaraokeGameModel
    let result: KaraokeResult
    let accent: Color
    @State private var shown: Double = 0

    var body: some View {
        HStack(spacing: 80) {
            VStack(spacing: 16) {
                Text(model.launch.song.title.uppercased())
                    .font(ArcadeStyle.label(24))
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
                Text(shown, format: .number.precision(.fractionLength(2)))
                    .font(ArcadeStyle.numerals(200))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .contentTransition(.numericText(value: shown))
                Text(result.grade)
                    .font(ArcadeStyle.display(48))
                    .foregroundStyle(DromeTheme.contrastingInk(on: accent))
                    .padding(.horizontal, 28)
                    .frame(height: 72)
                    .background(Capsule().fill(accent))
                if let match = result.voiceMatch {
                    Text("Sounds \(Int(match.rounded()))% like \(model.artistName.isEmpty ? "the artist" : model.artistName)")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            if model.isParty {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(Array(model.players.sorted { $0.result.total > $1.result.total }.enumerated()),
                            id: \.element.id) { place, player in
                        HStack(spacing: 20) {
                            Circle().fill(PartyColors.color(player.id)).frame(width: 28, height: 28)
                            Text(player.name)
                                .font(.system(size: 40, weight: .bold))
                                .foregroundStyle(.white)
                            Spacer(minLength: 24)
                            Text(player.result.total, format: .number.precision(.fractionLength(2)))
                                .font(ArcadeStyle.numerals(52))
                                .foregroundStyle(place == 0 ? ArcadeStyle.gold : .white)
                        }
                    }
                }
                .frame(maxWidth: 560)
            }
        }
        .padding(80)
        .onAppear {
            withAnimation(.easeOut(duration: 1.6)) { shown = result.total }
        }
    }
}
#endif
