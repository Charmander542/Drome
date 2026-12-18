#if os(iOS) || os(macOS)
import SwiftUI

/// One line for the page that opened a sheet: "Saved on this phone…".
struct RadioMessage: Equatable {
    var text: String
    var tone: RadioNotice.Tone = .info
}

/// The one way the Radio pages say something went wrong (or worked): a
/// quiet caption line with an optional action such as Try again or Undo.
struct RadioNotice: View {
    enum Tone { case problem, info }

    let text: String
    var tone: Tone = .problem
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    @Environment(\.dromeAccent) private var accent

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: tone == .problem ? "exclamationmark.circle" : "checkmark.circle")
                .foregroundStyle(tone == .problem ? Color.orange : accent)
                .accessibilityHidden(true)
            Text(text)
                .foregroundStyle(DromeTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .fontWeight(.semibold)
                    .foregroundStyle(accent)
                    .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .font(DromeTheme.captionFont)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A section title in Home's style, with an optional line under it and an
/// optional control on the right.
struct RadioSectionHeader<Accessory: View>: View {
    let title: String
    var detail: String? = nil
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        HStack(alignment: .center, spacing: DromeTheme.Space.sm) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(DromeTheme.headlineFont)
                    .foregroundStyle(.white)
                    .accessibilityAddTraits(.isHeader)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(DromeTheme.captionFont)
                        .foregroundStyle(DromeTheme.muted)
                }
            }
            Spacer(minLength: 0)
            accessory()
        }
        .padding(.horizontal, DromeTheme.Space.screen)
    }
}

extension RadioSectionHeader where Accessory == EmptyView {
    init(title: String, detail: String? = nil) {
        self.init(title: title, detail: detail) { EmptyView() }
    }
}

/// What a tap on a station does anywhere on the Radio pages: play it, or
/// pause/resume when it's the one on air.
@MainActor
enum RadioTap {
    static func play(_ station: RadioStationInfo, radio: RadioPlayer) {
        if radio.isCurrent(station) {
            radio.playPause()
        } else {
            radio.play(station.playable)
            RadioDiscovery.shared.notePlayed(station)
        }
    }
}

/// Waveform while the station plays, a spinner while it tunes in.
struct RadioOnAirMark: View {
    @EnvironmentObject private var radio: RadioPlayer
    @Environment(\.dromeAccent) private var accent

    var body: some View {
        Group {
            if radio.isBuffering && !radio.isPlaying {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "waveform")
                    .foregroundStyle(accent)
                    .symbolEffect(.variableColor.iterative, isActive: radio.isPlaying)
            }
        }
        .frame(width: 22)
        .accessibilityHidden(true)
    }
}

/// The + that keeps a station; a check once it's yours.
struct RadioSaveButton: View {
    let name: String
    let isSaved: Bool
    let action: () -> Void

    @Environment(\.dromeAccent) private var accent

    var body: some View {
        Button {
            if !isSaved { action() }
        } label: {
            Image(systemName: isSaved ? "checkmark.circle.fill" : "plus.circle")
                .font(.title3)
                .foregroundStyle(isSaved ? accent : Color.white.opacity(0.85))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.success, trigger: isSaved) { old, new in !old && new }
        .accessibilityLabel(isSaved ? "\(name) is in your stations" : "Add \(name) to your stations")
    }
}

/// A station in a list: logo, name, a short "Place · Genre" line, and a +
/// to keep it. Tapping the row plays it.
struct RadioStationRow: View {
    let station: RadioStationInfo
    let subtitle: String?
    let isSaved: Bool
    let onSave: () -> Void

    @EnvironmentObject private var radio: RadioPlayer
    @Environment(\.dromeAccent) private var accent
    @ScaledMetric(relativeTo: .subheadline) private var tile: CGFloat = 52

    var body: some View {
        let current = radio.isCurrent(station)
        let playing = current && radio.isPlaying
        HStack(spacing: 4) {
            Button {
                RadioTap.play(station, radio: radio)
            } label: {
                HStack(spacing: DromeTheme.Space.md) {
                    StationTile(station: station.playable, cornerRadius: DromeTheme.Radius.sm,
                                directoryFavicon: station.favicon)
                        .frame(width: tile, height: tile)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(station.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(current ? accent : .white)
                            .lineLimit(1)
                        if let subtitle {
                            Text(subtitle)
                                .font(DromeTheme.captionFont)
                                .foregroundStyle(DromeTheme.muted)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    if current { RadioOnAirMark() }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(playing ? "Pause \(station.name)" : "Listen to \(station.name)")
            .accessibilityValue(subtitle ?? "")

            RadioSaveButton(name: station.name, isSaved: isSaved, action: onSave)
        }
        .contextMenu {
            Button {
                RadioTap.play(station, radio: radio)
            } label: {
                Label(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill")
            }
            if !isSaved {
                Button(action: onSave) {
                    Label("Add to Your Stations", systemImage: "plus.circle")
                }
            }
            if let home = station.homePageURL {
                Link(destination: home) {
                    Label("Open Website", systemImage: "safari")
                }
            }
        }
    }
}

/// A station in Your stations: logo flush left, name beside it.
struct RadioStationCard: View {
    let station: RadioStationInfo

    @EnvironmentObject private var radio: RadioPlayer
    @Environment(\.dromeAccent) private var accent
    @ScaledMetric(relativeTo: .subheadline) private var side: CGFloat = 56

    var body: some View {
        let current = radio.isCurrent(station)
        HStack(spacing: 10) {
            StationTile(station: station.playable, cornerRadius: 0, directoryFavicon: station.favicon)
                .frame(width: side, height: side)
            Text(station.name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(current ? accent : .white)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            if current {
                RadioOnAirMark().padding(.trailing, 8)
            }
        }
        .frame(maxWidth: .infinity, minHeight: side, alignment: .leading)
        .background(DromeTheme.elevated)
        .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.sm, style: .continuous))
    }
}

/// A big tile with the name under it, for Recently played.
struct RadioTile: View {
    let station: RadioStationInfo
    var size: CGFloat = 120

    @EnvironmentObject private var radio: RadioPlayer
    @Environment(\.dromeAccent) private var accent

    var body: some View {
        let current = radio.isCurrent(station)
        VStack(alignment: .leading, spacing: 8) {
            StationTile(station: station.playable, cornerRadius: DromeTheme.Radius.sm,
                        directoryFavicon: station.favicon)
                .frame(width: size, height: size)
                .overlay(alignment: .bottomTrailing) {
                    if current {
                        RadioOnAirMark()
                            .padding(6)
                            .background(Circle().fill(Color.black.opacity(0.55)))
                            .padding(6)
                    }
                }
            Text(station.name)
                .font(.caption.weight(.semibold))
                .foregroundStyle(current ? accent : .white)
                .lineLimit(1)
                .frame(width: size, alignment: .leading)
        }
    }
}

/// A sideways shelf of station rows, a few to a page, with the next page
/// peeking in. Pages may carry a small label (Easy add's flavours).
struct RadioShelfPager<Row: View>: View {
    let pages: [RadioCatalog.Page]
    var rows: Int = 3
    @ViewBuilder let row: (RadioStationInfo) -> Row

    @ScaledMetric(relativeTo: .subheadline) private var rowHeight: CGFloat = 64

    private var showsTitles: Bool { pages.contains { $0.title != nil } }

    private var height: CGFloat {
        let tallest = pages.map(\.stations.count).max() ?? 0
        return CGFloat(max(1, min(rows, tallest))) * rowHeight + (showsTitles ? 20 : 0)
    }

    var body: some View {
        GeometryReader { geo in
            // Like the artist page's song pages: pad with content margins,
            // never the stack, or viewAligned snaps pages off the left edge.
            let leading = DromeTheme.Space.screen
            let peek: CGFloat = 28
            let pageWidth = max(geo.size.width - leading - peek, 260)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: DromeTheme.Space.md) {
                    ForEach(pages) { page in
                        VStack(alignment: .leading, spacing: 0) {
                            if showsTitles {
                                Text(page.title?.uppercased() ?? "")
                                    .font(DromeTheme.overlineFont)
                                    .foregroundStyle(DromeTheme.muted)
                                    .frame(height: 20, alignment: .topLeading)
                                    .accessibilityAddTraits(.isHeader)
                            }
                            ForEach(page.stations) { station in
                                row(station)
                                    .frame(height: rowHeight)
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(width: pageWidth, alignment: .topLeading)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .contentMargins(.leading, leading, for: .scrollContent)
            .contentMargins(.trailing, peek, for: .scrollContent)
            .dromeIgnoreMiniPlayerScrollMargin()
        }
        .frame(height: height)
    }
}

/// Genre chips that open a list of stations.
struct RadioGenreChips: View {
    let genres: [RadioCatalog.Genre]
    let library: RadioLibrary

    var body: some View {
        ChipFlowLayout(spacing: DromeTheme.Space.sm) {
            ForEach(genres) { genre in
                NavigationLink {
                    RadioGenreView(genre: genre, library: library)
                } label: {
                    Text(genre.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.white.opacity(0.1)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, DromeTheme.Space.screen)
    }
}

/// Radio Browser's credit, at the foot of directory results.
struct RadioDirectoryCredit: View {
    var body: some View {
        Text("Stations from radio-browser.info")
            .font(.caption2)
            .foregroundStyle(DromeTheme.muted)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, DromeTheme.Space.lg)
    }
}
#endif
