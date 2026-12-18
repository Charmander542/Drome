#if os(iOS) || os(macOS)
import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Shared pieces for Boop Arcade. The look borrows from the rest of Boop on
/// purpose: the logo's bars are the audio visualiser, Archivo (the
/// editorial covers' type) sets titles and scores, and the listener's
/// accent colour leads.
enum ArcadeStyle {
    static let right = Color(red: 0.30, green: 0.86, blue: 0.56)
    static let wrong = Color(red: 1.0, green: 0.38, blue: 0.38)
    static let gold = Color(red: 1.0, green: 0.78, blue: 0.28)

    /// Archivo Expanded Black, scaled with Dynamic Type.
    static func display(_ size: CGFloat, relativeTo style: Font.TextStyle = .title) -> Font {
        .custom(CoverFont.wide, size: size, relativeTo: style)
    }

    /// Archivo Extra Condensed Black for big numbers.
    static func numerals(_ size: CGFloat, relativeTo style: Font.TextStyle = .largeTitle) -> Font {
        .custom(CoverFont.title, size: size, relativeTo: style)
    }

    static func label(_ size: CGFloat = 12) -> Font {
        .custom(CoverFont.label, size: size, relativeTo: .caption)
    }

    static func haptic(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        UINotificationFeedbackGenerator().notificationOccurred(type)
    }

    static func tap() {
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
    }
}

// MARK: - The Boop bars

/// The Boop logo's five bars and dot, rolling in a wave while audio plays
/// and settling back into the logo when it stops.
struct BoopBars: View {
    var active: Bool
    var color: Color
    var height: CGFloat = 120

    /// The mark's proportions (from the launch logo): x, width, height.
    private static let pieces: [(x: CGFloat, width: CGFloat, height: CGFloat)] = [
        (58.87, 20.53, 35.52),
        (81.39, 20.51, 20.49),
        (103.89, 20.46, 57.51),
        (126.41, 20.44, 73.87),
        (148.93, 20.52, 35.52),
        (166.25, 10.29, 10.21),
    ]
    private static let span: (min: CGFloat, max: CGFloat) = (48.6, 171.4)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !active || reduceMotion)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            Canvas { canvas, size in
                let scale = size.height / 74
                let width = (Self.span.max - Self.span.min) * scale
                let originX = (size.width - width) / 2
                for (index, piece) in Self.pieces.enumerated() {
                    var barHeight = piece.height
                    if active && !reduceMotion {
                        // Two crests rolling left to right.
                        let phase = time * 5.2 - Double(index) * 0.9
                        let wave = 0.5 + 0.5 * sin(phase)
                        let lift = 0.35 + 0.65 * wave * (0.75 + 0.25 * sin(time * 1.9 + Double(index)))
                        let peak: CGFloat = index == 5 ? 34 : 74
                        barHeight = max(piece.width * 0.9, piece.height * 0.55 + (peak - piece.height * 0.55) * lift)
                    }
                    let w = piece.width * scale
                    let h = barHeight * scale
                    let x = originX + (piece.x - Self.span.min) * scale - w / 2
                    let rect = CGRect(x: x, y: (size.height - h) / 2, width: w, height: h)
                    canvas.fill(Path(roundedRect: rect, cornerRadius: w / 2), with: .color(color))
                }
            }
        }
        .frame(height: height)
        .frame(maxWidth: height * 1.75)
        .animation(.spring(response: 0.45, dampingFraction: 0.7), value: active)
        .accessibilityHidden(true)
    }
}

/// Redraws its content as the clip plays. The game models own the clip
/// player, and SwiftUI only redraws for objects a view observes itself.
struct ClipObserver<Content: View>: View {
    @ObservedObject var clips: GameClipPlayer
    @ViewBuilder var content: (GameClipPlayer) -> Content

    var body: some View {
        content(clips)
    }
}

// MARK: - Reveal ladder

/// Segments for 1s, 2s, 4s… Unlocked segments fill; the playing one fills as
/// the clip runs.
struct RevealLadder: View {
    var lengths: [Double]
    var step: Int
    var elapsed: Double
    var playing: Bool
    var tint: Color

    var body: some View {
        let total = lengths.last ?? 1
        GeometryReader { proxy in
            HStack(spacing: 3) {
                ForEach(lengths.indices, id: \.self) { index in
                    let start = index == 0 ? 0 : lengths[index - 1]
                    let share = (lengths[index] - start) / total
                    let fill: Double = {
                        guard index <= step else { return 0 }
                        guard playing else { return 1 }
                        return min(1, max(0, (elapsed - start) / max(0.01, lengths[index] - start)))
                    }()
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(index <= step ? 0.22 : 0.08))
                        Capsule().fill(tint).frame(width: max(0, (proxy.size.width - 3 * CGFloat(lengths.count - 1)) * share * fill))
                    }
                    .frame(width: max(4, (proxy.size.width - 3 * CGFloat(lengths.count - 1)) * share))
                }
            }
        }
        .frame(height: 6)
        .overlay(alignment: .bottom) {
            HStack(spacing: 0) {
                ForEach(lengths.indices, id: \.self) { index in
                    Text(Self.label(lengths[index]))
                        .font(ArcadeStyle.label(10))
                        .foregroundStyle(index <= step ? Color.white : DromeTheme.muted.opacity(0.6))
                        .frame(maxWidth: .infinity, alignment: index == lengths.count - 1 ? .trailing : .leading)
                }
            }
            .offset(y: 18)
        }
        .padding(.bottom, 18)
        .accessibilityElement()
        .accessibilityLabel("Clip length \(Self.label(lengths[min(step, lengths.count - 1)]))")
    }

    static func label(_ seconds: Double) -> String {
        seconds < 1 ? "½s" : "\(Int(seconds))s"
    }
}

// MARK: - Choices

struct GameChoiceButton: View {
    enum Mark { case none, right, wrong, dimmed }

    var title: String
    var subtitle: String?
    var mark: Mark
    var tint: Color
    /// Shorter, for screens that also hold a board.
    var compact = false
    var action: () -> Void

    @State private var shake: CGFloat = 0

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: compact ? 2 : 3) {
                Text(title)
                    .font(compact ? .subheadline.weight(.semibold) : .headline)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(compact ? .caption : .subheadline)
                        .foregroundStyle(.white.opacity(0.65))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: compact ? 46 : 64, alignment: .leading)
            .padding(.horizontal, compact ? 12 : 16)
            .padding(.vertical, compact ? 8 : 12)
            .background(
                RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous)
                    .fill(background)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous)
                    .strokeBorder(border, lineWidth: mark == .none ? 1 : 2)
            )
            .overlay(alignment: .topTrailing) {
                if mark == .right || mark == .wrong {
                    Image(systemName: mark == .right ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(mark == .right ? ArcadeStyle.right : ArcadeStyle.wrong)
                        .padding(8)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .opacity(mark == .dimmed ? 0.35 : 1)
            .contentShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous))
        }
        .buttonStyle(ArcadePressStyle())
        .disabled(mark != .none)
        .modifier(ShakeEffect(travel: shake))
        .onChange(of: mark) { _, newValue in
            guard newValue == .wrong else { return }
            withAnimation(.linear(duration: 0.4)) { shake += 1 }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: mark)
        .accessibilityLabel([title, subtitle].compactMap { $0 }.joined(separator: ", "))
        .accessibilityValue(mark == .right ? "Right" : mark == .wrong ? "Wrong" : "")
    }

    private var background: Color {
        switch mark {
        case .right: return ArcadeStyle.right.opacity(0.22)
        case .wrong: return ArcadeStyle.wrong.opacity(0.18)
        default: return Color.white.opacity(0.07)
        }
    }

    private var border: Color {
        switch mark {
        case .right: return ArcadeStyle.right
        case .wrong: return ArcadeStyle.wrong.opacity(0.8)
        default: return Color.white.opacity(0.1)
        }
    }
}

struct ShakeEffect: GeometryEffect {
    var travel: CGFloat
    var animatableData: CGFloat {
        get { travel }
        set { travel = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 8 * sin(travel * .pi * 6), y: 0))
    }
}

/// Springy press for big game buttons.
struct ArcadePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.65), value: configuration.isPressed)
    }
}

/// The accent pill, game-sized.
struct ArcadeButton: View {
    var title: String
    var symbol: String?
    var tint: Color
    var filled = true
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.headline)
                }
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(filled ? DromeTheme.contrastingInk(on: tint) : Color.white)
            .frame(maxWidth: .infinity, minHeight: 54)
            .padding(.horizontal, 20)
            .background(Capsule().fill(filled ? tint : Color.white.opacity(0.12)))
            .contentShape(Capsule())
        }
        .buttonStyle(ArcadePressStyle())
    }
}

// MARK: - Cover reveal

/// The album cover, blurred until the answer is out.
struct CoverReveal: View {
    var url: URL?
    var revealed: Bool
    var side: CGFloat = 200

    var body: some View {
        RemoteImage(url: url)
            .frame(width: side, height: side)
            .blur(radius: revealed ? 0 : 26)
            .saturation(revealed ? 1 : 0.4)
            .overlay {
                if !revealed {
                    Image(systemName: "questionmark")
                        .font(.system(size: side * 0.3, weight: .heavy))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.lg, style: .continuous))
            .shadow(color: .black.opacity(0.45), radius: 18, y: 10)
            .animation(.easeOut(duration: 0.55), value: revealed)
            .accessibilityHidden(!revealed)
    }
}

// MARK: - Small labels

struct RarityTag: View {
    var rarity: GameRarity

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
            Text(rarity.label)
            if rarity.multiplier > 1 {
                Text("×" + String(format: rarity.multiplier.truncatingRemainder(dividingBy: 1) == 0 ? "%.0f" : "%.2g", rarity.multiplier))
                    .monospacedDigit()
            }
        }
        .font(.caption.weight(.bold))
        .foregroundStyle(color)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(color.opacity(0.16)))
    }

    private var symbol: String {
        switch rarity {
        case .heavyRotation: return "flame.fill"
        case .regular: return "music.note"
        case .deepCut: return "water.waves"
        case .fresh: return "sparkle"
        }
    }

    private var color: Color {
        switch rarity {
        case .heavyRotation: return Color(red: 1, green: 0.55, blue: 0.3)
        case .regular: return Color.white.opacity(0.8)
        case .deepCut: return Color(red: 0.45, green: 0.75, blue: 1)
        case .fresh: return ArcadeStyle.gold
        }
    }
}

/// Animated score number.
struct ArcadeScore: View {
    var value: Int
    var size: CGFloat = 44

    var body: some View {
        Text(value.formatted())
            .font(ArcadeStyle.numerals(size))
            .monospacedDigit()
            .contentTransition(.numericText(value: Double(value)))
            .animation(.spring(response: 0.5, dampingFraction: 0.8), value: value)
    }
}

/// One square per round for the share grid and results: first second,
/// quick, late, missed.
enum StepGlyph {
    static func emoji(_ step: Int) -> String {
        switch step {
        case 0: return "🟩"
        case 1...2: return "🟨"
        case 3...: return "🟧"
        default: return "⬛"
        }
    }

    static func color(_ step: Int) -> Color {
        switch step {
        case 0: return ArcadeStyle.right
        case 1...2: return ArcadeStyle.gold
        case 3...: return Color(red: 1, green: 0.55, blue: 0.3)
        default: return Color.white.opacity(0.15)
        }
    }
}

struct StepStrip: View {
    var steps: [Int]
    var size: CGFloat = 14

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(StepGlyph.color(step))
                    .frame(width: size, height: size)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("\(steps.filter { $0 >= 0 }.count) of \(steps.count) right")
    }
}

// MARK: - Sharing

/// Share sheet for game results and challenges. Rich link previews come
/// from the Boop share system when the companion server is set up.
enum GameShare {
    @MainActor
    static func present(text: String, url: URL?) {
        var items: [Any] = [text]
        if let url { items.append(url) }
        #if os(macOS)
        MacSharePicker.show(items: items)
        #else
        let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
        guard let presenter = SongShare.topViewController() else { return }
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        presenter.present(sheet, animated: true)
        #endif
    }
}
#endif
