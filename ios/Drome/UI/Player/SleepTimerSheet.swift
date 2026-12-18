import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Sleep timer sheet — duration chips plus the fade / shake toggles.
/// Opens tall enough to show every option without scrolling (see
/// `sleepSheetPresentation`). Chip grid pattern adapted from Blinkist-style
/// pill selectors:
/// https://mobbin.com/screens/e3328e46-be3d-41b2-8731-9fa04b4300bb
struct SleepTimerSheet: View {
    @EnvironmentObject private var sleepTimer: SleepTimerController
    @Environment(\.dismiss) private var dismiss

    var onSet: ((Int) -> Void)?
    var onCleared: (() -> Void)?
    /// "End of chapter" for audiobooks.
    var endOfTrackTitle: String = "End of track"
    /// Audiobooks: offer the automatic bedtime timer.
    var showsBedtime = false

    @State private var fadeOut = SleepTimerPreferences.fadeOut
    @State private var shakeToExtend = SleepTimerPreferences.shakeToExtend
    @State private var bedtime = SleepTimerPreferences.bedtimeEnabled
    @State private var bedtimeStart = SleepTimerPreferences.bedtimeStartHour
    @State private var bedtimeEnd = SleepTimerPreferences.bedtimeEndHour
    @State private var bedtimeMinutes = SleepTimerPreferences.bedtimeMinutes

    var body: some View {
        sheetContent.macSheetSize(width: 400, height: 480)
    }

    @ViewBuilder
    private var sheetContent: some View {
        NavigationStack {
            ScrollView {
                optionsColumn
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(DromeTheme.background.ignoresSafeArea())
            .navigationTitle("Sleep timer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    DromeSheetCloseButton { dismiss() }
                }
            }
            .tint(.white)
            .preferredColorScheme(.dark)
            .accessibilityIdentifier("drome.sleep.screen")
        }
        .presentationBackground(DromeTheme.background)
    }

    /// Two rows of three. A lazy grid inside the scroll view reports a bad height.
    private var presetRows: [[Int]] {
        let presets = SleepTimerController.presets
        return stride(from: 0, to: presets.count, by: 3).map { start in
            Array(presets[start..<min(start + 3, presets.count)])
        }
    }

    /// Ideal height of the options (not the nav bar). The presentation reads
    /// this and opens a detent tall enough to show the toggles.
    private var optionsColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            if sleepTimer.isActive {
                statusBanner
            }

            Text("Stop audio in")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(DromeTheme.muted)

            VStack(spacing: 8) {
                ForEach(presetRows, id: \.self) { row in
                    HStack(spacing: 8) {
                        ForEach(row, id: \.self) { minutes in
                            durationChip(minutes: minutes)
                        }
                    }
                }
            }

            fullWidthChip(
                title: endOfTrackTitle,
                selected: sleepTimer.isEndOfTrack,
                systemImage: "forward.end"
            ) {
                sleepTimer.scheduleEndOfTrack()
                onSet?(0)
                dismiss()
            }

            fullWidthChip(
                title: "Off",
                selected: !sleepTimer.isActive,
                systemImage: "moon.zzz",
                muted: true
            ) {
                if sleepTimer.isActive {
                    sleepTimer.cancel()
                    onCleared?()
                }
                dismiss()
            }

            options
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 8)
        // Ideal height only — a stretched column would report the detent and grow forever.
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .top)
        .background {
            GeometryReader { geo in
                Color.clear.preference(key: SleepTimerContentHeightKey.self, value: geo.size.height)
            }
        }
    }

    // MARK: Options

    private var options: some View {
        VStack(spacing: 0) {
            optionToggle("Fade out", detail: "Books, podcasts and radio ease out over the last 30 seconds.",
                         isOn: $fadeOut)
                .onChange(of: fadeOut) { _, on in SleepTimerPreferences.fadeOut = on }
            Divider().overlay(Color.white.opacity(0.08))
            optionToggle("Shake to add time", detail: "Shake your phone to restart the timer, even just after it stops.",
                         isOn: $shakeToExtend)
                .onChange(of: shakeToExtend) { _, on in SleepTimerPreferences.shakeToExtend = on }
            if showsBedtime {
                Divider().overlay(Color.white.opacity(0.08))
                optionToggle("Bedtime timer",
                             detail: "Starts a timer by itself when you play a book at night.",
                             isOn: $bedtime)
                    .onChange(of: bedtime) { _, on in SleepTimerPreferences.bedtimeEnabled = on }
                if bedtime {
                    bedtimeRow("From", selection: $bedtimeStart, values: Array(0..<24), label: hourLabel)
                        .onChange(of: bedtimeStart) { _, v in SleepTimerPreferences.bedtimeStartHour = v }
                    bedtimeRow("Until", selection: $bedtimeEnd, values: Array(0..<24), label: hourLabel)
                        .onChange(of: bedtimeEnd) { _, v in SleepTimerPreferences.bedtimeEndHour = v }
                    bedtimeRow("Stop after", selection: $bedtimeMinutes,
                               values: SleepTimerController.presets + [90],
                               label: { $0 >= 60 && $0 % 60 == 0 ? "\($0 / 60) hr" : "\($0) min" })
                        .onChange(of: bedtimeMinutes) { _, v in SleepTimerPreferences.bedtimeMinutes = v }
                }
            }
        }
        .padding(.horizontal, 14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(DromeTheme.elevated2)
        )
        .animation(.easeInOut(duration: 0.2), value: bedtime)
    }

    private func optionToggle(_ title: String, detail: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(DromeTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .tint(DromeTheme.accent)
        .padding(.vertical, 8)
    }

    private func bedtimeRow(
        _ title: String,
        selection: Binding<Int>,
        values: [Int],
        label: @escaping (Int) -> String
    ) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))
            Spacer()
            Picker(title, selection: selection) {
                ForEach(values, id: \.self) { Text(label($0)).tag($0) }
            }
            .pickerStyle(.menu)
            .tint(DromeTheme.accent)
        }
        .padding(.leading, 12)
        .padding(.vertical, 2)
    }

    private func hourLabel(_ hour: Int) -> String {
        var parts = DateComponents()
        parts.hour = hour
        let date = Calendar.current.date(from: parts) ?? Date()
        return date.formatted(date: .omitted, time: .shortened)
    }

    private var statusBanner: some View {
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            HStack(spacing: 10) {
                Image(systemName: "moon.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DromeTheme.accent)
                Text(sleepTimer.remainingLabel ?? "Timer on")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(DromeTheme.elevated)
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(DromeTheme.accent.opacity(0.35), lineWidth: 1)
                    }
            )
        }
        .accessibilityElement(children: .combine)
    }

    private func durationChip(minutes: Int) -> some View {
        let selected = sleepTimer.selectedMinutes == minutes
        let title = minutes == 60 ? "1 hr" : "\(minutes) min"
        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            sleepTimer.schedule(minutes: minutes)
            onSet?(minutes)
            dismiss()
        } label: {
            Text(title)
                .font(.subheadline.weight(.bold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(selected ? DromeTheme.accent : DromeTheme.elevated2)
                )
                .foregroundStyle(selected ? .black : .white.opacity(0.9))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(minutes == 60 ? "1 hour" : "\(minutes) minutes")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func fullWidthChip(
        title: String,
        selected: Bool,
        systemImage: String,
        muted: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.body.weight(.semibold))
                Text(title)
                    .font(.body.weight(.semibold))
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.bold))
                }
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(selected && !muted
                          ? DromeTheme.accent
                          : DromeTheme.elevated2)
            )
            .foregroundStyle(
                selected && !muted
                    ? Color.black
                    : (muted && selected
                       ? Color.white.opacity(0.55)
                       : Color.white.opacity(0.9))
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SleepTimerContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

extension View {
    /// Sizes the sleep sheet to its options, up to the large detent, so the
    /// fade and shake toggles are on screen at Large through xxLarge.
    func sleepSheetPresentation() -> some View {
        modifier(SleepSheetPresentationModifier())
    }
}

private struct SleepSheetPresentationModifier: ViewModifier {
    /// Tall enough for the toggles at xxLarge before the real height arrives.
    /// Measurement then hugs the content, or switches to large when it doesn't fit.
    @State private var fittedHeight: CGFloat? = 640
    @State private var detent: PresentationDetent = .height(640)
    @State private var appliedContentHeight: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(SleepTimerContentHeightKey.self) { height in
                guard height > 1, abs(height - appliedContentHeight) > 8 else { return }
                let resolved = Self.resolve(contentHeight: height)
                var txn = Transaction()
                txn.disablesAnimations = true
                withTransaction(txn) {
                    appliedContentHeight = height
                    fittedHeight = resolved.fitted
                    detent = resolved.detent
                }
            }
            .presentationDetents(detentSet, selection: $detent)
            .presentationDragIndicator(.visible)
    }

    private var detentSet: Set<PresentationDetent> {
        if let fittedHeight {
            return [.height(fittedHeight), .large]
        }
        return [.large]
    }

    private struct ResolvedDetent: Equatable {
        var detent: PresentationDetent
        /// Non-nil when `detent` is a custom height that must also be in the set.
        var fitted: CGFloat?
    }

    /// Nav bar + grabber + a little air under the last row, plus the home indicator.
    private static func resolve(contentHeight height: CGFloat) -> ResolvedDetent {
        sheetDetent(needed: height + 112 + bottomSafeInset)
    }

    private static func sheetDetent(needed: CGFloat) -> ResolvedDetent {
        let screen = screenHeight
        if needed >= screen - 8 {
            return ResolvedDetent(detent: .large, fitted: nil)
        }
        let value = min(needed, screen - 8)
        return ResolvedDetent(detent: .height(value), fitted: value)
    }

    private static var screenHeight: CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first
        let height = window?.bounds.height ?? 0
        return height > 1 ? height : 852
    }

    private static var bottomSafeInset: CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first
        return window?.safeAreaInsets.bottom ?? 0
    }
}
