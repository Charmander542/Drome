import SwiftUI
import UIKit

/// Sleep timer half-sheet — compact duration chips (fits the same `.medium`
/// detent as EQ / Connect) instead of a tall radio list.
/// Chip grid pattern adapted from Blinkist-style pill selectors:
/// https://mobbin.com/screens/e3328e46-be3d-41b2-8731-9fa04b4300bb
struct SleepTimerSheet: View {
    @EnvironmentObject private var sleepTimer: SleepTimerController
    @Environment(\.dismiss) private var dismiss

    var onSet: ((Int) -> Void)?
    var onCleared: (() -> Void)?
    /// "End of chapter" for audiobooks.
    var endOfTrackTitle: String = "End of track"

    private let columns = Array(
        repeating: GridItem(.flexible(), spacing: 10),
        count: 3
    )

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                if sleepTimer.isActive {
                    statusBanner
                }

                Text("Stop audio in")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DromeTheme.muted)

                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(SleepTimerController.presets, id: \.self) { minutes in
                        durationChip(minutes: minutes)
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

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(DromeTheme.background.ignoresSafeArea())
            .navigationTitle("Sleep timer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .foregroundStyle(.white)
                }
            }
            .tint(.white)
            .preferredColorScheme(.dark)
            .accessibilityIdentifier("drome.sleep.screen")
        }
        .presentationBackground(DromeTheme.background)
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
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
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
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity)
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
