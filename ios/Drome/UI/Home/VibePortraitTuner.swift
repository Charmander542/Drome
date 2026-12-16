import SwiftUI
import UIKit
import WidgetKit

// MARK: - Who opens each station

/// The artist each tuner station opens with: this listener's strongest artist
/// for the vibe whose photo shows a person (Vision finds a face in it). One
/// person never fronts two stations; a station with nobody left shows its art.
@MainActor
final class VibeLeadStore: ObservableObject {
    static let shared = VibeLeadStore()

    struct Lead {
        let artist: ArtistRef
        let portrait: CoverPortrait
        /// The photo's fingerprint, to tell the same picture under two names.
        let print: UInt64?
        /// Their songs that fit the vibe, best first: Play opens on one when
        /// the mix itself has none of theirs.
        let songs: [Song]
    }

    @Published private(set) var leads: [MoodVibe: Lead] = [:]

    private var loadedKey: String?
    private var loadedAt = Date.distantPast
    private var loading = false
    private static let freshFor: TimeInterval = 6 * 3600
    /// Seed artists tried per station before it goes without a face.
    private static let triesPerStation = 8

    func load(session: AppSession, first: MoodVibe) async {
        let key = session.account.userKey
        guard !loading else { return }
        if loadedKey == key, Date().timeIntervalSince(loadedAt) < Self.freshFor { return }
        loading = true
        defer { loading = false }
        if loadedKey != key { leads = [:] }

        // Focus has its own photo instead of a person.
        let stations = MoodVibe.tunerStations.filter { $0.fixedPhoto == nil }
        let seeds = await VibeMixBuilder.leadSeeds(for: stations, session: session)
        // The station on screen first, then the thinnest, so an artist two
        // stations share goes where it's needed most.
        let order = stations.filter { $0 == first } + stations.filter { $0 != first }
            .sorted { (seeds[$0]?.count ?? 0) < (seeds[$1]?.count ?? 0) }
        var found: [MoodVibe: Lead] = [:]
        var pictured = Pictured()
        checked = [:]

        func assign(_ candidates: [MoodVibe: [VibeEngine.SeedArtist]]) async {
            for vibe in order where found[vibe] == nil {
                let pool = (candidates[vibe] ?? []).filter { !pictured.names($0) }
                guard let (seed, photo) = await firstPerson(
                    in: Array(pool.prefix(Self.triesPerStation)), besides: pictured) else {
                    continue
                }
                pictured.add(seed, print: photo.print)
                let taste = VibeEngine.taste(for: vibe)
                let songs = seed.songs
                    .map { ($0, VibeEngine.songFit($0, spec: taste)) }
                    .filter { $0.1 > 0 }
                    .sorted { $0.1 > $1.1 }
                    .map(\.0)
                let lead = Lead(artist: seed.ref, portrait: photo.portrait, print: photo.print, songs: songs)
                found[vibe] = lead
                publish(lead, for: vibe)
            }
        }

        // Someone they play, a different person per station.
        await assign(seeds)
        // Nobody left with a photo? Someone from the library in the vibe's genres.
        var fromLibrary: [MoodVibe: [VibeEngine.SeedArtist]] = [:]
        for vibe in order where found[vibe] == nil {
            fromLibrary[vibe] = await VibeMixBuilder.librarySeeds(for: vibe, session: session)
        }
        await assign(fromLibrary)
        for vibe in MoodVibe.tunerStations where found[vibe] == nil { leads[vibe] = nil }
        checked = [:]
        loadedKey = key
        loadedAt = Date()
    }

    /// Shows `lead` on `vibe`. A station still showing the last load's pick
    /// of the same person lets go of them, so no two show one face even
    /// while a reload is under way.
    private func publish(_ lead: Lead, for vibe: MoodVibe) {
        for (other, old) in leads where other != vibe && Self.samePerson(old, lead) {
            leads[other] = nil
        }
        leads[vibe] = lead
    }

    private struct Photo: Sendable {
        let portrait: CoverPortrait
        let print: UInt64?
    }

    /// Artists already looked at in this load: their photo if it shows a person.
    private var checked: [String: Photo?] = [:]

    /// The strongest of `seeds` whose photo shows a person no other station
    /// pictures, three looked up at once.
    private func firstPerson(
        in seeds: [VibeEngine.SeedArtist], besides pictured: Pictured
    ) async -> (VibeEngine.SeedArtist, Photo)? {
        var start = 0
        while start < seeds.count {
            let batch = Array(seeds[start..<min(start + 3, seeds.count)])
            let fresh = batch.filter { checked[$0.key] == nil }
            let loaded = await withTaskGroup(of: (String, Photo?).self) { group in
                for seed in fresh {
                    let ref = seed.ref
                    let key = seed.key
                    group.addTask {
                        guard let portrait = await CoverPortraits.load(ref, subject: false),
                              Self.showsPerson(portrait) else { return (key, nil) }
                        let print = portrait.image.cgImage.flatMap(PersonMatch.fingerprint)
                        return (key, Photo(portrait: portrait, print: print))
                    }
                }
                var out: [String: Photo?] = [:]
                for await (key, photo) in group { out[key] = photo }
                return out
            }
            for (key, photo) in loaded { checked.updateValue(photo, forKey: key) }
            for seed in batch {
                if let hit = checked[seed.key], let photo = hit, !pictured.shows(photo.print) {
                    return (seed, photo)
                }
            }
            start += 3
        }
        return nil
    }

    /// A face big enough to carry the picture: not a crowd, a logo or a gig poster.
    nonisolated static func showsPerson(_ portrait: CoverPortrait) -> Bool {
        guard let face = portrait.face else { return false }
        return face.height >= 0.09 && face.width <= 0.7
    }

    nonisolated static func samePerson(_ a: Lead, _ b: Lead) -> Bool {
        if let id = a.artist.artistId, id == b.artist.artistId { return true }
        return PersonMatch.shareSomeone(a.artist.name, b.artist.name)
            || PersonMatch.samePhoto(a.print, b.print)
    }
}

/// Who a load has already put on a station, by every way the same person
/// could come back: the artist entry, a name in the credit, or the photo.
private struct Pictured {
    private var keys = Set<String>()
    private var people = Set<String>()
    private var prints: [UInt64] = []

    func names(_ seed: VibeEngine.SeedArtist) -> Bool {
        keys.contains(seed.key) || !people.isDisjoint(with: PersonMatch.people(in: seed.name))
    }

    func shows(_ print: UInt64?) -> Bool {
        prints.contains { PersonMatch.samePhoto($0, print) }
    }

    mutating func add(_ seed: VibeEngine.SeedArtist, print: UInt64?) {
        keys.insert(seed.key)
        people.formUnion(PersonMatch.people(in: seed.name))
        if let print { prints.append(print) }
    }
}

private extension VibeEngine.SeedArtist {
    var ref: ArtistRef { ArtistRef(artistId: id, name: name) }
}

private extension MoodVibe {
    /// A station pictured by a fixed photo instead of an artist: Focus is
    /// mostly instrumental, so hands at a piano. (Photo: Jamille Queiroz,
    /// CC0, via Unsplash / Wikimedia Commons "Pianist's hands in black and
    /// white (Unsplash).jpg"; cropped, the maker's mark softened out.)
    var fixedPhoto: String? { self == .focus ? "FocusPiano" : nil }
}

/// How far the tuner's photos have been swiped, in pages (fractional
/// mid-swipe). Kept out of the tuner's own state so only the views that ride
/// it redraw while a finger is down.
@MainActor @Observable
private final class TunerScroll {
    var progress: CGFloat
    init(progress: CGFloat) { self.progress = progress }

    /// The two stations either side of `progress`, and how far between them.
    func between(_ count: Int) -> (Int, Int, Double) {
        let p = min(max(progress, 0), CGFloat(max(count - 1, 0)))
        let i = Int(p.rounded(.down))
        return (i, min(i + 1, count - 1), Double(p - CGFloat(i)))
    }
}

/// How far Home has been pulled down past its top.
@MainActor @Observable
private final class HeaderPull {
    var distance: CGFloat = 0
}

/// Lets the strip of photo under the status bar go while Home is pulled
/// down: the refresh spinner sits there, behind the photo.
private struct PullMask: View {
    let pull: HeaderPull
    let overhang: CGFloat
    let height: CGFloat

    var body: some View {
        let shown = 1 - min(1, pull.distance / 36)
        LinearGradient(stops: [
            .init(color: .black.opacity(shown), location: 0),
            .init(color: .black.opacity(shown), location: overhang / max(height, 1)),
            .init(color: .black, location: min(1, (overhang + 44) / max(height, 1))),
        ], startPoint: .top, endPoint: .bottom)
    }
}

// MARK: - Tuner

/// The Vibe Tuner as the top of Home: each station is a black-and-white photo
/// of the artist its mix opens with, washed in the vibe's colour, running edge
/// to edge and up under the status bar. Swipe the photo or the circles to
/// change station.
struct VibePortraitTuner: View {
    /// The status bar's height: the photos run up under it.
    let topInset: CGFloat
    /// Height of the Settings gear's row below the status bar; the top fade
    /// stays dark behind it.
    let gearRow: CGFloat
    /// The tuner's height below the status bar.
    let height: CGFloat

    @EnvironmentObject private var session: AppSession
    @ObservedObject private var store = VibeLeadStore.shared

    @State private var selected: MoodVibe
    @State private var page: MoodVibe?
    @State private var scroll: TunerScroll
    @State private var spinning: MoodVibe?
    @State private var error: String?
    @State private var pull = HeaderPull()

    private let vibes = MoodVibe.tunerStations
    /// Where the photos open: the station picked last time.
    private let startAnchor: UnitPoint

    init(topInset: CGFloat, gearRow: CGFloat, height: CGFloat) {
        self.topInset = topInset
        self.gearRow = gearRow
        self.height = height
        let start = WidgetVibeStore.selectedVibe.tunerStation
        let index = CGFloat(MoodVibe.tunerStations.firstIndex(of: start) ?? 0)
        _selected = State(initialValue: start)
        _page = State(initialValue: start)
        _scroll = State(initialValue: TunerScroll(progress: index))
        startAnchor = UnitPoint(x: index / CGFloat(max(MoodVibe.tunerStations.count - 1, 1)), y: 0.5)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            hero
            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, DromeTheme.Space.screen)
            }
        }
        .task(id: session.account.userKey) {
            await store.load(session: session, first: selected)
        }
        .onChange(of: selected) { _, vibe in
            if page != vibe {
                withAnimation(.smooth(duration: 0.5)) { page = vibe }
            }
            WidgetVibeStore.selectedVibe = vibe
            WidgetCenter.shared.reloadTimelines(ofKind: "VibeTunerWidget")
        }
        .sensoryFeedback(.selection, trigger: selected)
    }

    private var hero: some View {
        ZStack(alignment: .bottom) {
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(vibes) { vibe in
                        PosterPage(
                            vibe: vibe, lead: store.leads[vibe], busy: spinning == vibe,
                            topInset: topInset, gearRow: gearRow
                        ) {
                            guard spinning == nil else { return }
                            Task { await play(vibe) }
                        }
                        .containerRelativeFrame(.horizontal)
                        .id(vibe)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $page)
            .defaultScrollAnchor(startAnchor, for: .initialOffset)
            .scrollIndicators(.hidden)
            .onScrollGeometryChange(for: CGFloat.self) { geo in
                geo.containerSize.width > 0 ? geo.contentOffset.x / geo.containerSize.width : 0
            } action: { _, value in
                scroll.progress = value
            }
            // The station changes where a swipe comes to rest, not on each
            // photo it passes on the way.
            .onScrollPhaseChange { _, phase in
                guard phase == .idle else { return }
                let index = min(max(Int(scroll.progress.rounded()), 0), vibes.count - 1)
                if vibes[index] != selected { selected = vibes[index] }
            }

            TunerDial(vibes: vibes, selected: selected, scroll: scroll) { vibe in
                guard spinning == nil else { return }
                selected = vibe
            }
            .padding(.horizontal, DromeTheme.Space.screen)
            .padding(.bottom, TunerDial.bottomInset)
        }
        .frame(height: topInset + height)
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { minY in
            let distance = max(0, minY)
            if pull.distance != distance { pull.distance = distance }
        }
        .mask { PullMask(pull: pull, overhang: topInset, height: topInset + height) }
        // Up under the status bar, edge to edge.
        .padding(.top, -topInset)
    }

    private func play(_ vibe: MoodVibe) async {
        error = nil
        spinning = vibe
        defer { spinning = nil }
        let opener = store.leads[vibe].map {
            MoodPlayer.Opener(artistId: $0.artist.artistId, name: $0.artist.name, songs: $0.songs)
        }
        if !(await MoodPlayer.play(vibe, session: session, opener: opener)) {
            error = "Couldn't find tracks for that vibe — try another, or add more music."
        }
    }
}

// MARK: - Page

/// One station: its photo edge to edge, coming out of the dark at the top and
/// going back into the page at the bottom, the vibe's hue rising under the
/// title.
private struct PosterPage: View {
    let vibe: MoodVibe
    let lead: VibeLeadStore.Lead?
    let busy: Bool
    let topInset: CGFloat
    let gearRow: CGFloat
    let onPlay: () -> Void

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack(alignment: .bottomLeading) {
                if vibe.fixedPhoto == nil {
                    VibeArt(vibe: vibe)
                }
                picture(size)
                LinearGradient(stops: [
                    .init(color: vibe.ink.opacity(0.1), location: 0.2),
                    .init(color: vibe.ink.opacity(0.8), location: 0.85),
                ], startPoint: .top, endPoint: .bottom)
                .blendMode(.color)
                fades(size.height)
                HStack(alignment: .bottom, spacing: 12) {
                    TunerCaption(vibe: vibe, lead: lead)
                    Spacer(minLength: 0)
                    TunerPlayButton(vibe: vibe, busy: busy, action: onPlay)
                }
                .padding(.horizontal, DromeTheme.Space.screen + 2)
                .padding(.bottom, TunerDial.height + TunerDial.bottomInset + 22)
                .scrollTransition(axis: .horizontal) { content, phase in
                    content
                        .opacity(1 - abs(phase.value) * 0.8)
                        .offset(x: phase.value * 40)
                }
            }
            .compositingGroup()
            .animation(.easeInOut(duration: 0.45), value: lead?.artist)
        }
        .clipped()
        // Clipping doesn't stop taps: without this the next station's photo,
        // wider than its page, lies over this page's Play button and eats it.
        .contentShape(Rectangle())
    }

    /// Wider than the page so it can lag behind a swipe.
    @ViewBuilder
    private func picture(_ size: CGSize) -> some View {
        Group {
            if let name = vibe.fixedPhoto {
                FixedPhoto(name: name, width: size.width * 1.45,
                           pageHeight: size.height, centerY: size.height * 0.42)
            } else if let lead {
                MonoPortrait(
                    portrait: lead.portrait,
                    box: CGSize(width: size.width * 1.3, height: size.height),
                    target: CGPoint(x: 0.5, y: 0.34))
                .transition(.opacity)
            }
        }
        .frame(width: size.width, height: size.height)
        .scrollTransition(axis: .horizontal) { content, phase in
            content.offset(x: -phase.value * size.width * 0.15)
        }
    }

    /// Dark under the clock and the gear, easing into the photo; then the
    /// photo easing back into the page behind the title and the dial.
    private func fades(_ height: CGFloat) -> some View {
        // Home sits on the system's black, not the theme's near-black.
        let page = Color.black
        let top = topInset + gearRow
        let dial = height - TunerDial.height - TunerDial.bottomInset
        func at(_ y: CGFloat) -> CGFloat { min(max(y / max(height, 1), 0), 1) }
        return LinearGradient(stops: [
            .init(color: page.opacity(0.92), location: 0),
            .init(color: page.opacity(0.45), location: at(top)),
            .init(color: page.opacity(0), location: at(top + 90)),
            .init(color: page.opacity(0), location: at(dial - 230)),
            .init(color: page.opacity(0.78), location: at(dial - 70)),
            .init(color: page, location: at(dial + 6)),
        ], startPoint: .top, endPoint: .bottom)
    }
}

// MARK: - Pieces

private struct TunerCaption: View {
    let vibe: MoodVibe
    let lead: VibeLeadStore.Lead?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(vibe.title.uppercased())
                .font(.custom(CoverFont.title, size: 78, relativeTo: .largeTitle))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            Group {
                if let lead {
                    Text("Starts with \(Text(lead.artist.name).fontWeight(.bold))")
                } else {
                    Text(vibe.blurb)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.white.opacity(0.88))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
        .shadow(color: .black.opacity(0.35), radius: 6)
        .accessibilityElement(children: .combine)
    }
}

private struct TunerPlayButton: View {
    let vibe: MoodVibe
    let busy: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(vibe.ink)
                // The symbol already sits a touch right of centre so the
                // triangle reads as centred; nudging it further pushed it off.
                Image(systemName: "play.fill")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(.black)
                    .opacity(busy ? 0 : 1)
                ProgressView()
                    .tint(.black)
                    .opacity(busy ? 1 : 0)
            }
            .frame(width: 60, height: 60)
            .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(busy ? "Building \(vibe.title) mix" : "Play \(vibe.title) mix")
    }
}

/// A portrait in black and white, framed on the face.
private struct MonoPortrait: View {
    let portrait: CoverPortrait
    let box: CGSize
    var target = CGPoint(x: 0.5, y: 0.38)

    var body: some View {
        FramedPortrait(
            image: portrait.image,
            framing: CoverFraming(portrait, box: box, target: target),
            box: box)
        .grayscale(1)
        .contrast(1.12)
    }
}

/// A station's fixed photo (3:2, landscape), laid across the middle of the
/// page in black and white, melting into the dark above and below, so the
/// whole scene reads instead of a sliver of it.
private struct FixedPhoto: View {
    let name: String
    let width: CGFloat
    let pageHeight: CGFloat
    let centerY: CGFloat

    var body: some View {
        let height = width * 2 / 3
        Image(name)
            .resizable()
            .frame(width: width, height: height)
            .grayscale(1)
            .contrast(1.15)
            .mask {
                LinearGradient(stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 0.25),
                    .init(color: .black, location: 0.72),
                    .init(color: .clear, location: 1),
                ], startPoint: .top, endPoint: .bottom)
            }
            .offset(y: centerY - height / 2)
            .frame(width: width, height: pageHeight, alignment: .top)
    }
}

/// A station with nobody to picture (yet): the vibe's colour and symbol.
private struct VibeArt: View {
    let vibe: MoodVibe

    var body: some View {
        ZStack {
            vibe.wash
            RadialGradient(
                colors: [vibe.ink.opacity(0.45), .clear],
                center: UnitPoint(x: 0.7, y: 0.35), startRadius: 0, endRadius: 320)
            Image(systemName: vibe.symbol)
                .font(.system(size: 140, weight: .bold))
                .foregroundStyle(vibe.ink.opacity(0.22))
                .offset(x: 60, y: -60)
        }
    }
}

// MARK: - Dial

/// The stations as circles along the bottom of the photo, quiet until picked:
/// a ring in the vibe's colour rides the swipe from one to the next.
private struct TunerDial: View {
    let vibes: [MoodVibe]
    let selected: MoodVibe
    let scroll: TunerScroll
    let onSelect: (MoodVibe) -> Void

    static let dot: CGFloat = 48
    static let ring: CGFloat = 62
    static let label: CGFloat = 18
    /// The dial with its labels, for laying the title out above it.
    static let height: CGFloat = ring + 6 + label
    static let bottomInset: CGFloat = 6

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                let width = geo.size.width
                let slot = width / CGFloat(max(vibes.count, 1))
                let (i, j, t) = scroll.between(vibes.count)
                let position = CGFloat(i) + CGFloat(t)
                ZStack(alignment: .leading) {
                    Circle()
                        .stroke(vibes[i].ink.mix(with: vibes[j].ink, by: t), lineWidth: 2.5)
                        .frame(width: Self.ring, height: Self.ring)
                        .offset(x: slot * position + (slot - Self.ring) / 2)
                    HStack(spacing: 0) {
                        ForEach(vibes) { vibe in
                            station(vibe)
                                .frame(width: slot, height: Self.ring)
                        }
                    }
                }
                .contentShape(Rectangle())
                .gesture(scrub(width: width))
            }
            .frame(height: Self.ring)
            HStack(spacing: 0) {
                ForEach(vibes) { vibe in
                    Text(vibe.shortLabel)
                        .font(.caption.weight(vibe == selected ? .bold : .medium))
                        .foregroundStyle(vibe == selected ? vibe.ink : Color.white.opacity(0.5))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(height: Self.label)
            .accessibilityHidden(true)
        }
        .animation(.easeOut(duration: 0.2), value: selected)
    }

    private func station(_ vibe: MoodVibe) -> some View {
        let on = vibe == selected
        return Image(systemName: vibe.symbol)
            .font(.system(size: 19, weight: .semibold))
            .foregroundStyle(on ? vibe.ink : Color.white.opacity(0.7))
            .frame(width: Self.dot, height: Self.dot)
            .background(on ? vibe.ink.opacity(0.16) : Color.white.opacity(0.07), in: Circle())
            .overlay {
                Circle().stroke(on ? vibe.ink.opacity(0.45) : Color.white.opacity(0.12), lineWidth: 1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .accessibilityElement()
            .accessibilityLabel(vibe.title)
            .accessibilityAddTraits(on ? [.isSelected, .isButton] : .isButton)
            .accessibilityAction { onSelect(vibe) }
    }

    private func scrub(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard hypot(value.translation.width, value.translation.height) >= 6 else { return }
                select(atX: value.location.x, width: width)
            }
            .onEnded { value in
                if hypot(value.translation.width, value.translation.height) < 6 {
                    select(atX: value.location.x, width: width)
                }
            }
    }

    private func select(atX x: CGFloat, width: CGFloat) {
        guard width > 0, !vibes.isEmpty else { return }
        let index = min(max(Int(x / width * CGFloat(vibes.count)), 0), vibes.count - 1)
        if vibes[index] != selected { onSelect(vibes[index]) }
    }
}
