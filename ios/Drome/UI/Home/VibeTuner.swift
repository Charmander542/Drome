import SwiftUI
import WidgetKit

/// Radio dial for moods: five stations, loud → quiet. Play builds a queue
/// on-device from the artists this listener plays, held to the station's
/// energy and mood (`VibeMixBuilder`). The dice plays a random slice of the
/// library. The widget keeps every station; its pick lands on the nearest
/// one here.
struct VibeTuner: View {
    @EnvironmentObject private var session: AppSession
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var selected: MoodVibe = WidgetVibeStore.selectedVibe.tunerStation
    @State private var spinning: MoodVibe?
    @State private var error: String?
    /// AX horizontal pan offset (custom scroller — nested ScrollView ate taps / slow drags).
    @State private var axScrollOffset: CGFloat = 0
    /// Non-nil while an AX pan is in progress; holds offset at touch-down.
    @State private var axDragStartOffset: CGFloat?

    /// Tracks caption2 (11pt at the default size) so dial columns grow with the labels.
    @ScaledMetric(relativeTo: .caption2) private var chipCaptionSizeScaled: CGFloat = 11
    @ScaledMetric(relativeTo: .body) private var stationDotSizeScaled: CGFloat = 22
    @ScaledMetric(relativeTo: .title3) private var stationDotSelectedSizeScaled: CGFloat = 36

    private let vibes = MoodVibe.tunerStations
    private var ax: Bool { dynamicTypeSize.isAccessibilitySize }

    private var chipCaptionSize: CGFloat { chipCaptionSizeScaled }

    /// Minimum AX dial column width so "Focus" fits without turning into "Foc…".
    private var axMinSlotWidth: CGFloat {
        max(96, chipCaptionSize * 4.0 + 12)
    }

    /// Caption under a station. Capped at xxxLarge so an accessibility size
    /// doesn't set caption2 wider than the column, and allowed to tighten
    /// so the whole word stays visible when the column is crowded.
    @ViewBuilder
    private func vibeCaption(_ vibe: MoodVibe, slot: CGFloat?) -> some View {
        let label = Text(vibe.shortLabel)
            .font(.caption2.weight(vibe == selected ? .bold : .medium))
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .foregroundStyle(vibe == selected ? selected.ink : Color.white.opacity(0.38))
            .lineLimit(2)
            .minimumScaleFactor(0.6)
            .allowsTightening(true)
            .multilineTextAlignment(.center)
        if let slot {
            label.frame(width: slot, alignment: .center)
        } else {
            label.frame(maxWidth: .infinity, alignment: .center)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            tuner
            if ax {
                // No room beside Play at accessibility sizes: a labeled row.
                surpriseRow
            }
            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(.horizontal, DromeTheme.Space.lg)
        .padding(.vertical, DromeTheme.Space.lg)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: DromeTheme.Radius.xl, style: .continuous)
                    .fill(DromeTheme.elevated)
                RoundedRectangle(cornerRadius: DromeTheme.Radius.xl, style: .continuous)
                    .fill(selected.wash.opacity(0.28))
                RoundedRectangle(cornerRadius: DromeTheme.Radius.xl, style: .continuous)
                    .stroke(Color.white.opacity(0.08), lineWidth: 1)
            }
        }
        .overlay {
            if spinning != nil {
                RoundedRectangle(cornerRadius: DromeTheme.Radius.xl, style: .continuous)
                    .fill(Color.black.opacity(0.28))
                    .overlay {
                        VStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.large)
                                .tint(.white)
                            Text("Building your mix…")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 20)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Building your mix.")
                    }
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.18), value: spinning != nil)
        .padding(.horizontal, ax ? 0 : 16)
        // AX: asymmetric outer inset — clear the Home account button on the trailing edge.
        .padding(.leading, ax ? 16 : 0)
        .padding(.trailing, ax ? 52 : 0)
        .hoverEffectDisabled()
        .animation(.spring(response: 0.38, dampingFraction: 0.84), value: selected)
        .sensoryFeedback(.selection, trigger: selected)
        .onChange(of: selected) { _, vibe in
            WidgetVibeStore.selectedVibe = vibe
            WidgetCenter.shared.reloadTimelines(ofKind: "VibeTunerWidget")
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("VIBE TUNER")
                    .font(.caption2.weight(.bold))
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .foregroundStyle(Color.white.opacity(0.45))
                Text(selected.title)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 8)
            HStack(alignment: .bottom, spacing: 8) {
                if !ax {
                    surpriseButton
                }
                VStack(spacing: 8) {
                    if !ax {
                        VibeMeter(heights: selected.meterHeights, color: selected.ink)
                    }
                    Button {
                        guard spinning == nil else { return }
                        Task { await play(selected) }
                    } label: {
                        playButtonLabel
                            .foregroundStyle(.black)
                            .padding(.horizontal, ax ? 14 : 16)
                            .padding(.vertical, ax ? 10 : 9)
                            .frame(minWidth: ax ? 72 : 108)
                            .background(selected.ink, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .allowsHitTesting(spinning == nil)
                    .animation(nil, value: spinning)
                    .accessibilityLabel(
                        spinning == nil ? "Play \(selected.title) mix" : "Building \(selected.title) mix")
                    .accessibilityAddTraits(spinning == nil ? [] : .updatesFrequently)
                    .accessibilityIdentifier("drome.home.vibe-play")
                }
            }
        }
    }

    /// Lucky, off the dial: a random slice of the whole library.
    private var surpriseButton: some View {
        let busy = spinning == .lucky
        return Button {
            guard spinning == nil else { return }
            Task { await play(.lucky) }
        } label: {
            ZStack {
                Image(systemName: "dice.fill")
                    .font(.subheadline.weight(.semibold))
                    .opacity(busy ? 0 : 1)
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                    .opacity(busy ? 1 : 0)
            }
            .foregroundStyle(.white)
            .frame(width: 38, height: 38)
            .background(Color.white.opacity(0.1), in: Circle())
            .overlay {
                Circle().stroke(Color.white.opacity(0.14), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .allowsHitTesting(spinning == nil)
        .animation(nil, value: spinning)
        .accessibilityLabel(busy ? "Building a surprise mix" : "Surprise me")
        .accessibilityHint("Plays a random mix from your whole library.")
        .accessibilityAddTraits(busy ? .updatesFrequently : [])
        .accessibilityIdentifier("drome.home.vibe-surprise")
    }

    private var surpriseRow: some View {
        Button {
            guard spinning == nil else { return }
            Task { await play(.lucky) }
        } label: {
            Label(spinning == .lucky ? "Mixing…" : "Surprise me", systemImage: "dice.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.1), in: Capsule())
                .overlay {
                    Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
        .allowsHitTesting(spinning == nil)
        .accessibilityHint("Plays a random mix from your whole library.")
        .accessibilityIdentifier("drome.home.vibe-surprise")
    }

    @ViewBuilder
    private var playButtonLabel: some View {
        // The dice shows its own progress; Play only spins for a station.
        let busy = spinning != nil && spinning != .lucky
        // Fixed min width so Play ↔ Mixing… doesn't jump the capsule.
        let icon = ZStack {
            Image(systemName: "play.fill")
                .font(.caption.weight(.bold))
                .offset(x: 0.5)
                .opacity(busy ? 0 : 1)
            ProgressView()
                .controlSize(.regular)
                .tint(.black)
                .opacity(busy ? 1 : 0)
                .scaleEffect(0.85)
        }
        .frame(width: 14, height: 14)

        let title = Text(busy ? "Mixing…" : "Play")
            .font(.subheadline.weight(.bold))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .contentTransition(.opacity)

        if ax {
            VStack(spacing: 4) {
                icon
                title
            }
        } else {
            HStack(spacing: 7) {
                icon
                title
            }
        }
    }

    @ViewBuilder
    private var tuner: some View {
        if ax {
            axScrollableTuner
        } else {
            standardTuner
        }
    }

    /// Default / XXXL: equal-width dial + captions under icons.
    private var standardTuner: some View {
        VStack(spacing: 8) {
            GeometryReader { geo in
                let n = CGFloat(max(vibes.count, 1))
                let width = geo.size.width.isFinite ? max(0, geo.size.width) : 0
                let slot = width > 0 ? width / n : 0
                let selectedIndex = vibes.firstIndex(of: selected) ?? 0

                ZStack(alignment: .leading) {
                    frequencyMarks
                        .frame(height: 16)
                        .offset(y: -22)

                    if slot > 0 {
                        Capsule()
                            .fill(selected.ink.opacity(0.18))
                            .frame(width: slot, height: 56)
                            .offset(x: slot * CGFloat(selectedIndex))

                        HStack(spacing: 0) {
                            ForEach(vibes) { vibe in
                                station(vibe)
                                    .frame(width: slot, height: 56)
                            }
                        }
                    }
                }
                .contentShape(Rectangle())
                .gesture(scrub(width: width))
                .accessibilityElement(children: .contain)
            }
            .frame(height: 56)

            HStack(spacing: 0) {
                ForEach(vibes) { vibe in
                    vibeCaption(vibe, slot: nil)
                }
            }
        }
    }

    /// AX: wide columns + captions; tap or pan on one high-priority gesture.
    private var axScrollableTuner: some View {
        let dialHeight = max(56, min(stationDotSelectedSizeScaled, 48) + 16)
        let slot = axMinSlotWidth
        let contentWidth = slot * CGFloat(vibes.count)
        let selectedIndex = vibes.firstIndex(of: selected) ?? 0
        let rowHeight = dialHeight + 8 + chipCaptionSize + 4

        return GeometryReader { geo in
            let visible = geo.size.width.isFinite ? max(0, geo.size.width) : 0
            let maxOffset = max(0, contentWidth - visible)
            let shownOffset = min(max(axScrollOffset, 0), maxOffset)

            ZStack(alignment: .topLeading) {
                ZStack(alignment: .leading) {
                    frequencyMarks
                        .frame(width: contentWidth, height: 16)
                        .offset(y: -22)
                    Capsule()
                        .fill(selected.ink.opacity(0.18))
                        .frame(width: slot, height: dialHeight)
                        .offset(x: slot * CGFloat(selectedIndex))
                }
                .frame(width: contentWidth, height: dialHeight, alignment: .leading)
                .allowsHitTesting(false)

                VStack(spacing: 8) {
                    HStack(spacing: 0) {
                        ForEach(vibes) { vibe in
                            station(vibe)
                                .frame(width: slot, height: dialHeight)
                                .allowsHitTesting(false)
                        }
                    }
                    HStack(spacing: 0) {
                        ForEach(vibes) { vibe in
                            vibeCaption(vibe, slot: slot)
                                .allowsHitTesting(false)
                        }
                    }
                }
            }
            .offset(x: -shownOffset)
            .frame(width: visible, height: rowHeight, alignment: .topLeading)
            .clipped()
            .contentShape(Rectangle())
            .highPriorityGesture(axTapOrPanGesture(slot: slot, maxOffset: maxOffset))
            .onChange(of: maxOffset) { _, newMax in
                axScrollOffset = min(axScrollOffset, newMax)
            }
            .accessibilityElement(children: .contain)
        }
        .frame(height: rowHeight)
    }

    /// Tap → select chip under finger; horizontal pan → scroll (including slow drags).
    private func axTapOrPanGesture(slot: CGFloat, maxOffset: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height
                guard abs(dx) >= 6, abs(dx) >= abs(dy) else { return }
                let start = axDragStartOffset ?? axScrollOffset
                if axDragStartOffset == nil { axDragStartOffset = start }
                axScrollOffset = min(max(start - dx, 0), maxOffset)
            }
            .onEnded { value in
                let start = axDragStartOffset ?? axScrollOffset
                axDragStartOffset = nil

                let dx = value.translation.width
                let dy = value.translation.height
                let distance = hypot(dx, dy)

                if distance < 8 {
                    axScrollOffset = min(max(start, 0), maxOffset)
                    let xInContent = value.startLocation.x + start
                    selectAxVibe(atContentX: xInContent, slot: slot)
                    return
                }

                guard abs(dx) >= abs(dy) else {
                    axScrollOffset = min(max(start, 0), maxOffset)
                    return
                }
                axScrollOffset = min(max(start - dx, 0), maxOffset)
            }
    }

    private func selectAxVibe(atContentX x: CGFloat, slot: CGFloat) {
        guard spinning == nil, slot > 0, !vibes.isEmpty else { return }
        let idx = Int((x / slot).rounded(.down))
        let clamped = min(max(idx, 0), vibes.count - 1)
        let vibe = vibes[clamped]
        if vibe != selected {
            selected = vibe
            WidgetVibeStore.selectedVibe = vibe
        }
    }

    private var frequencyMarks: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(0..<24, id: \.self) { i in
                    Rectangle()
                        .fill(Color.white.opacity(i.isMultiple(of: 4) ? 0.28 : 0.1))
                        .frame(width: 1, height: i.isMultiple(of: 4) ? 10 : 5)
                    if i < 23 { Spacer(minLength: 0) }
                }
            }
            .padding(.horizontal, 4)
            Capsule()
                .fill(Color.white.opacity(0.14))
                .frame(height: 2)
        }
    }

    private func station(_ vibe: MoodVibe) -> some View {
        let on = vibe == selected
        let dot: CGFloat = {
            if ax {
                return on ? min(stationDotSelectedSizeScaled, 48) : min(stationDotSizeScaled, 32)
            }
            return on ? 36 : 22
        }()
        return ZStack {
            Circle()
                .fill(vibe.wash)
                .overlay {
                    Circle().stroke(vibe.ink.opacity(on ? 0.9 : 0.35), lineWidth: on ? 2 : 1)
                }
                .frame(width: dot, height: dot)
            Image(systemName: vibe.symbol)
                .font((on ? Font.footnote : Font.caption2).weight(.semibold))
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .foregroundStyle(vibe.ink)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .accessibilityLabel(vibe.title)
        .accessibilityAddTraits(on ? [.isSelected, .isButton] : .isButton)
        .accessibilityHint("Selects this mood. Use Play to start the mix.")
        .accessibilityAction {
            guard spinning == nil else { return }
            selected = vibe
        }
    }

    private func scrub(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard spinning == nil else { return }
                let distance = hypot(value.translation.width, value.translation.height)
                guard distance >= 6 else { return }
                selectVibe(atX: value.location.x, width: width)
            }
            .onEnded { value in
                guard spinning == nil else { return }
                let distance = hypot(value.translation.width, value.translation.height)
                if distance < 6 {
                    selectVibe(atX: value.location.x, width: width)
                }
            }
    }

    private func selectVibe(atX x: CGFloat, width: CGFloat) {
        let n = vibes.count
        guard width > 0, n > 0 else { return }
        let idx = Int((x / width) * CGFloat(n))
        let clamped = min(max(idx, 0), n - 1)
        let vibe = vibes[clamped]
        if vibe != selected {
            selected = vibe
            WidgetVibeStore.selectedVibe = vibe
        }
    }

    private func play(_ vibe: MoodVibe) async {
        error = nil
        spinning = vibe
        defer { spinning = nil }
        let ok = await MoodPlayer.play(vibe, session: session)
        if !ok {
            error = vibe == .lucky
                ? "Couldn't reach your library — try again in a moment."
                : "Couldn't find tracks for that vibe — try another, or add more music."
        }
    }
}

private struct VibeMeter: View {
    let heights: [CGFloat]
    let color: Color

    var body: some View {
        HStack(alignment: .bottom, spacing: 2.5) {
            ForEach(Array(heights.enumerated()), id: \.offset) { _, h in
                Capsule()
                    .fill(color)
                    .frame(width: 3, height: h)
            }
        }
        .frame(height: 18, alignment: .bottom)
        .accessibilityHidden(true)
    }
}
