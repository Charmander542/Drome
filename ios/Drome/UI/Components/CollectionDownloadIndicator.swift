import SwiftUI

/// Where an album or playlist download stands, for the animated download glyph.
enum CollectionDownloadPhase: Equatable {
    /// Not (fully) downloaded and nothing in flight.
    case idle
    /// Tapped, but no file has started yet (songs are still being looked up).
    case preparing
    /// Files are coming down; overall fraction of the collection, 0...1.
    case downloading(Double)
    /// Every song is on the phone.
    case done

    /// Phase without the fraction, so progress ticks don't re-run the
    /// phase-change spring.
    var kind: Int {
        switch self {
        case .idle: 0
        case .preparing: 1
        case .downloading: 2
        case .done: 3
        }
    }

    var isWorking: Bool { kind == 1 || kind == 2 }
}

/// Watches a set of songs and hands the current phase to `content`.
/// `requested` bridges the gap between the tap and the first file starting;
/// it clears itself once progress shows up, or after a timeout if nothing does.
struct CollectionDownloadObserver<Content: View>: View {
    let songIDs: [String]
    @Binding var requested: Bool
    @ViewBuilder var content: (CollectionDownloadPhase) -> Content

    @EnvironmentObject private var downloads: DownloadManager

    var body: some View {
        Inner(songIDs: songIDs, requested: $requested,
              progress: downloads.liveProgress, content: content)
    }

    private struct Inner: View {
        let songIDs: [String]
        @Binding var requested: Bool
        @ObservedObject var progress: DownloadProgressStore
        let content: (CollectionDownloadPhase) -> Content
        @EnvironmentObject private var downloads: DownloadManager

        var body: some View {
            let phase = phase
            content(phase)
                .onChange(of: phase.kind) { _, kind in
                    if kind == 2 || kind == 3 { requested = false }
                }
                .task(id: requested) {
                    guard requested else { return }
                    // Nothing started (offline, cancelled, no URL): stop spinning.
                    try? await Task.sleep(for: .seconds(20))
                    if !Task.isCancelled { requested = false }
                }
        }

        private var phase: CollectionDownloadPhase {
            guard !songIDs.isEmpty else { return .idle }
            var finished = 0
            var partial = 0.0
            var inFlight = false
            for id in songIDs {
                if downloads.isDownloaded(id) {
                    finished += 1
                } else if let fraction = progress.values[id] {
                    inFlight = true
                    partial += fraction
                }
            }
            if finished == songIDs.count { return .done }
            if inFlight {
                return .downloading((Double(finished) + partial) / Double(songIDs.count))
            }
            return requested ? .preparing : .idle
        }
    }
}

/// Download icon that turns into a filling ring with an arrow dropping
/// through it while the collection downloads, then pops into a filled badge.
struct DownloadProgressGlyph: View {
    let phase: CollectionDownloadPhase
    var size: CGFloat = 22
    var tint: Color = .white
    /// Shown when idle; `nil` draws nothing (header badges).
    var idleSymbol: String? = "arrow.down.circle"
    var doneSymbol: String = "arrow.down.circle.fill"
    var doneTint: Color? = nil

    var body: some View {
        ZStack {
            switch phase {
            case .idle:
                if let idleSymbol {
                    Image(systemName: idleSymbol)
                        .font(.system(size: size * 0.92))
                        .foregroundStyle(tint)
                        .transition(.opacity)
                }
            case .preparing:
                ring(fraction: nil)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            case .downloading(let fraction):
                ring(fraction: fraction)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            case .done:
                Image(systemName: doneSymbol)
                    .font(.system(size: size * 0.92))
                    .foregroundStyle(doneTint ?? DromeTheme.accent)
                    .transition(.scale(scale: 0.3).combined(with: .opacity))
            }
        }
        .frame(width: size, height: size)
        .animation(.spring(response: 0.38, dampingFraction: 0.58), value: phase.kind)
        #if os(iOS)
        .sensoryFeedback(trigger: phase.kind) { old, new in
            old == 2 && new == 3 ? .success : nil
        }
        #endif
    }

    /// `fraction == nil` spins an open arc (waiting); otherwise the ring fills.
    private func ring(fraction: Double?) -> some View {
        let line = max(2, size * 0.11)
        return TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            ZStack {
                Circle()
                    .stroke(tint.opacity(0.22), lineWidth: line)

                if let fraction {
                    Circle()
                        .trim(from: 0, to: max(0.04, min(1, fraction)))
                        .stroke(DromeTheme.accent,
                                style: StrokeStyle(lineWidth: line, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.easeOut(duration: 0.45), value: fraction)
                } else {
                    Circle()
                        .trim(from: 0, to: 0.28)
                        .stroke(DromeTheme.accent,
                                style: StrokeStyle(lineWidth: line, lineCap: .round))
                        .rotationEffect(.degrees((t.truncatingRemainder(dividingBy: 0.9) / 0.9) * 360))
                }

                fallingArrow(t: t, line: line)
            }
        }
        .accessibilityElement()
        .accessibilityLabel(fraction.map { "Downloading, \(Int($0 * 100)) percent" } ?? "Preparing download")
    }

    /// Arrow that slides down through the ring on a loop, clipped to its inside.
    private func fallingArrow(t: TimeInterval, line: CGFloat) -> some View {
        let cycle = 1.15
        let p = t.truncatingRemainder(dividingBy: cycle) / cycle
        let travel = size * 0.95
        // Ease in so it lingers near the middle, then drops out.
        let eased = p < 0.5 ? 2 * p * p : 1 - pow(-2 * p + 2, 2) / 2
        let y = -travel / 2 + eased * travel
        let fade = min(1, min(p, 1 - p) * 5)
        return Image(systemName: "arrow.down")
            .font(.system(size: size * 0.46, weight: .bold))
            .foregroundStyle(tint)
            .offset(y: y)
            .opacity(fade)
            .frame(width: size, height: size)
            .mask(Circle().padding(line * 1.4))
    }
}
