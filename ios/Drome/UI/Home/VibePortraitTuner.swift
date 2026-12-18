import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import WidgetKit

// MARK: - Who opens each station

/// The artist each tuner station opens with: one of this listener's strongest
/// artists for the vibe whose photo shows a person (Vision finds a face in it).
/// A station takes turns through its strongest few, moving on after every
/// Play, whoever hasn't opened a mix yet first. One person never fronts two
/// stations; a station with nobody left shows its art.
@MainActor
final class VibeLeadStore: ObservableObject {
    static let shared = VibeLeadStore()

    struct Lead {
        /// The seed artist's key (`VibeEngine.artistKey`), for taking turns.
        let key: String
        let artist: ArtistRef
        let portrait: CoverPortrait
        /// The photo's fingerprint, to tell the same picture under two names.
        let print: UInt64?
        /// Their songs that fit the vibe, best first: Play opens on one when
        /// the mix itself has none of theirs.
        let songs: [Song]
    }

    @Published private(set) var leads: [MoodVibe: Lead] = [:]

    /// The artists each station takes turns with: the strongest few this
    /// listener plays for it.
    private var circles: [MoodVibe: [VibeEngine.SeedArtist]] = [:]
    /// Other artists in the library in each station's genres, for when nobody
    /// in its circle can take a turn. Looked up the first time they're needed.
    private var backups: [MoodVibe: [VibeEngine.SeedArtist]] = [:]
    private var loadedKey: String?
    private var loadedAt = Date.distantPast
    private var loading = false
    private static let freshFor: TimeInterval = 6 * 3600
    /// Artists a station takes turns with; those whose photo shows nobody
    /// are passed over.
    private static let circleSize = 10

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
        circles = seeds.mapValues { Array($0.prefix(Self.circleSize)) }
        backups = [:]
        let opened = Dictionary(uniqueKeysWithValues: stations.map {
            ($0, VibeLeadRotation.opened($0, userKey: key))
        })
        // The station on screen first, then the thinnest, so an artist two
        // stations share goes where it's needed most.
        let order = stations.filter { $0 == first } + stations.filter { $0 != first }
            .sorted { (seeds[$0]?.count ?? 0) < (seeds[$1]?.count ?? 0) }
        var found: [MoodVibe: Lead] = [:]
        var pictured = Pictured()
        var checked: [String: Photo?] = [:]

        /// Each station still without a face gets the first of its
        /// `candidates` whose photo shows someone no other station has.
        func assign(_ candidates: (MoodVibe) async -> [VibeEngine.SeedArtist]) async {
            for vibe in order where found[vibe] == nil {
                let pool = await candidates(vibe).filter { !pictured.names($0) }
                guard let (seed, photo) = await firstPerson(
                    in: pool, besides: pictured, checked: &checked) else {
                    continue
                }
                pictured.add(seed, print: photo.print)
                let lead = Self.lead(for: seed, photo: photo, on: vibe)
                found[vibe] = lead
                publish(lead, for: vibe)
            }
        }

        // Whose turn it is: someone they play, a different person per
        // station, and not whoever opened its last mix.
        await assign { VibeEngine.nextLeads(self.circles[$0] ?? [], opened: opened[$0] ?? []) }
        // Nobody? Someone else from the library in the vibe's genres.
        await assign { await self.backupTurns($0, opened: opened[$0] ?? [], session: session) }
        // Still nobody? Whoever opened the last mix after all.
        await assign { vibe in
            ((self.circles[vibe] ?? []) + (self.backups[vibe] ?? []))
                .filter { $0.key == opened[vibe]?.last }
        }
        for vibe in MoodVibe.tunerStations where found[vibe] == nil { leads[vibe] = nil }
        loadedKey = key
        loadedAt = Date()
    }

    /// Who opens `vibe`'s next mix once one has opened with `lead`: the next
    /// whose turn it is, with a photo of someone no other station shows. Nil
    /// when there's nobody else, or the station has moved on already.
    func next(after lead: Lead, on vibe: MoodVibe, session: AppSession) async -> Lead? {
        // A load under way may still hand its people to other stations.
        while loading, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(150))
        }
        guard leads[vibe]?.key == lead.key, let circle = circles[vibe] else { return nil }
        var pictured = Pictured()
        for (other, shown) in leads where other != vibe { pictured.add(shown) }
        // Nor the same face again under another name.
        pictured.add(lead)
        let opened = VibeLeadRotation.noting(
            lead.key, in: VibeLeadRotation.opened(vibe, userKey: session.account.userKey))
        var checked: [String: Photo?] = [:]
        let own = VibeEngine.nextLeads(circle, opened: opened).filter { !pictured.names($0) }
        if let (seed, photo) = await firstPerson(in: own, besides: pictured, checked: &checked) {
            return Self.lead(for: seed, photo: photo, on: vibe)
        }
        let backup = await backupTurns(vibe, opened: opened, session: session)
            .filter { !pictured.names($0) }
        if let (seed, photo) = await firstPerson(in: backup, besides: pictured, checked: &checked) {
            return Self.lead(for: seed, photo: photo, on: vibe)
        }
        return nil
    }

    /// `vibe`'s backups in turn order: library artists in its genres who
    /// aren't in its circle.
    private func backupTurns(
        _ vibe: MoodVibe, opened: [String], session: AppSession
    ) async -> [VibeEngine.SeedArtist] {
        if backups[vibe] == nil {
            let library = await VibeMixBuilder.librarySeeds(for: vibe, session: session)
            let own = Set((circles[vibe] ?? []).map(\.key))
            backups[vibe] = Array(library.filter { !own.contains($0.key) }.prefix(Self.circleSize))
        }
        return VibeEngine.nextLeads(backups[vibe] ?? [], opened: opened)
    }

    /// A mix on `vibe` has just opened with `lead`: it's `next`'s turn now.
    func opened(_ lead: Lead, on vibe: MoodVibe, next: Lead?, userKey: String) {
        VibeLeadRotation.noteOpened(lead.key, vibe: vibe, userKey: userKey)
        guard let next, leads[vibe]?.key == lead.key else { return }
        publish(next, for: vibe)
    }

    private static func lead(
        for seed: VibeEngine.SeedArtist, photo: Photo, on vibe: MoodVibe
    ) -> Lead {
        let taste = VibeEngine.taste(for: vibe)
        let songs = seed.songs
            .map { ($0, VibeEngine.songFit($0, spec: taste)) }
            .filter { $0.1 > 0 }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
        return Lead(key: seed.key, artist: seed.ref, portrait: photo.portrait,
                    print: photo.print, songs: songs)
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

    /// The first of `seeds` whose photo shows a person no other station
    /// pictures, three looked up at once. `checked` holds the artists already
    /// looked at: their photo if it shows a person.
    private func firstPerson(
        in seeds: [VibeEngine.SeedArtist], besides pictured: Pictured,
        checked: inout [String: Photo?]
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

    mutating func add(_ lead: VibeLeadStore.Lead) {
        keys.insert(lead.key)
        people.formUnion(PersonMatch.people(in: lead.artist.name))
        if let print = lead.print { prints.append(print) }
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
/// to edge and up under the status bar. Swipe the photo or the circles, or tap
/// a circle or its name, to change station.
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
                withAnimation(.smooth(duration: 0.3)) { page = vibe }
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
            // `.never`: a Mac with a mouse still draws a scroller for `.hidden`.
            .scrollIndicators(.never)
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

            // Checked against the photos, not `selected`: a circle tapped while
            // they coast away from it after a swipe still brings them back.
            TunerDial(vibes: vibes, selected: selected, scroll: scroll) { vibe in
                guard spinning == nil, vibe != page else { return }
                withAnimation(.smooth(duration: 0.3)) { page = vibe }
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
        let store = store
        let session = session
        let lead = store.leads[vibe]
        let userKey = session.account.userKey
        // Who opens the next one, found while this one builds: the station
        // moves on to them as soon as this mix starts.
        let upNext = lead.map { lead in
            Task { await store.next(after: lead, on: vibe, session: session) }
        }
        let opener = lead.map {
            MoodPlayer.Opener(artistId: $0.artist.artistId, name: $0.artist.name, songs: $0.songs)
        }
        let started = await MoodPlayer.play(vibe, session: session, opener: opener)
        spinning = nil
        guard started else {
            upNext?.cancel()
            error = "Couldn't find tracks for that vibe — try another, or add more music."
            return
        }
        if let lead, let upNext {
            store.opened(lead, on: vibe, next: await upNext.value, userKey: userKey)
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

    /// Who the photo shows: follows `lead`, fading from one person to the next.
    @State private var shown: VibeLeadStore.Lead?
    /// The person before, held under the new photo until it has faded in.
    /// (A photo fading out shows the vibe's colour through both instead.)
    @State private var under: VibeLeadStore.Lead?

    init(
        vibe: MoodVibe, lead: VibeLeadStore.Lead?, busy: Bool,
        topInset: CGFloat, gearRow: CGFloat, onPlay: @escaping () -> Void
    ) {
        self.vibe = vibe
        self.lead = lead
        self.busy = busy
        self.topInset = topInset
        self.gearRow = gearRow
        self.onPlay = onPlay
        _shown = State(initialValue: lead)
    }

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
        .onChange(of: lead?.key) {
            let before = shown
            under = before
            withAnimation(.easeInOut(duration: 0.45)) {
                shown = lead
            } completion: {
                if under?.key == before?.key { under = nil }
            }
        }
    }

    /// Wider than the page so it can lag behind a swipe.
    @ViewBuilder
    private func picture(_ size: CGSize) -> some View {
        Group {
            if let name = vibe.fixedPhoto {
                FixedPhoto(name: name, width: size.width * 1.45,
                           pageHeight: size.height, centerY: size.height * 0.42)
            } else {
                ZStack {
                    if let under {
                        portrait(under, size)
                    }
                    if let shown {
                        portrait(shown, size)
                            // A new person is a new picture, fading in over
                            // the last rather than sliding into its framing.
                            .id(shown.key)
                            .transition(.opacity)
                    }
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .scrollTransition(axis: .horizontal) { content, phase in
            content.offset(x: -phase.value * size.width * 0.15)
        }
    }

    private func portrait(_ lead: VibeLeadStore.Lead, _ size: CGSize) -> some View {
        MonoPortrait(
            portrait: lead.portrait,
            box: CGSize(width: size.width * 1.3, height: size.height),
            target: CGPoint(x: 0.5, y: 0.34))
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
        GeometryReader { geo in
            let width = geo.size.width
            let slot = width / CGFloat(max(vibes.count, 1))
            let (i, j, t) = scroll.between(vibes.count)
            let glide = Self.glide(t)
            let position = Double(i) + glide
            VStack(spacing: 6) {
                ZStack(alignment: .leading) {
                    Circle()
                        .stroke(vibes[i].ink.mix(with: vibes[j].ink, by: glide), lineWidth: 2.5)
                        .frame(width: Self.ring, height: Self.ring)
                        .offset(x: slot * CGFloat(position) + (slot - Self.ring) / 2)
                    HStack(spacing: 0) {
                        ForEach(Array(vibes.enumerated()), id: \.element) { index, vibe in
                            station(vibe, lit: Self.lit(index, at: position))
                                .frame(width: slot, height: Self.ring)
                        }
                    }
                }
                .frame(height: Self.ring)
                HStack(spacing: 0) {
                    ForEach(Array(vibes.enumerated()), id: \.element) { index, vibe in
                        let lit = Self.lit(index, at: position)
                        Text(vibe.shortLabel)
                            .font(.caption.weight(lit > 0.5 ? .bold : .medium))
                            .foregroundStyle(Color.white.opacity(0.5).mix(with: vibe.ink, by: lit))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .frame(maxWidth: .infinity)
                    }
                }
                .frame(height: Self.label)
                .accessibilityHidden(true)
            }
            // The whole column answers a tap, the name under a circle too, and
            // a drag along it. A drag up or down is left to Home's scroll.
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { location in
                select(atX: location.x, width: width)
            }
            .gesture(SidewaysDrag { x in select(atX: x, width: width) })
        }
        .frame(height: Self.height)
    }

    /// How far the ring has got from one station to the next when the photos
    /// are `t` of the way: it lingers at a circle, crosses the gap quickly,
    /// and is all but there while the photo is still settling.
    static func glide(_ t: Double) -> Double {
        t - 0.6 * sin(2 * .pi * t) / (2 * .pi)
    }

    /// How lit a station is with the ring at `position`: fully under it,
    /// fading out as it moves to a neighbour.
    static func lit(_ index: Int, at position: Double) -> Double {
        max(0, 1 - abs(position - Double(index)))
    }

    /// The circle's colour follows the ring as it moves, not the station
    /// picked once the photos come to rest.
    private func station(_ vibe: MoodVibe, lit: Double) -> some View {
        let on = vibe == selected
        return Image(systemName: vibe.symbol)
            .font(.system(size: 19, weight: .semibold))
            .foregroundStyle(Color.white.opacity(0.7).mix(with: vibe.ink, by: lit))
            .frame(width: Self.dot, height: Self.dot)
            .background {
                ZStack {
                    Circle().fill(Color.white.opacity(0.07)).opacity(1 - lit)
                    Circle().fill(vibe.ink.opacity(0.16)).opacity(lit)
                }
            }
            .overlay {
                ZStack {
                    Circle().stroke(Color.white.opacity(0.12), lineWidth: 1).opacity(1 - lit)
                    Circle().stroke(vibe.ink.opacity(0.45), lineWidth: 1).opacity(lit)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .accessibilityElement()
            .accessibilityLabel(vibe.title)
            .accessibilityAddTraits(on ? [.isSelected, .isButton] : .isButton)
            .accessibilityAction { onSelect(vibe) }
    }

    /// Hands on the station under `x` every time; the tuner skips the one it
    /// is already on. Mid-drag, `selected` here can be a station behind.
    private func select(atX x: CGFloat, width: CGFloat) {
        guard width > 0, !vibes.isEmpty else { return }
        let index = min(max(Int(x / width * CGFloat(vibes.count)), 0), vibes.count - 1)
        onSelect(vibes[index])
    }
}

/// A drag along the dial that only starts sideways. A SwiftUI drag here would
/// take any finger put down on the circles, so Home couldn't be scrolled from
/// them; this one gives up straight away on a drag up or down.
#if os(macOS)
/// A drag along the dial. Mac scrolling never starts as a drag, so a plain
/// drag gesture can't steal it.
private struct SidewaysDrag: Gesture {
    let onMove: (CGFloat) -> Void

    var body: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in onMove(value.location.x) }
    }
}
#else
private struct SidewaysDrag: UIGestureRecognizerRepresentable {
    let onMove: (CGFloat) -> Void

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        guard recognizer.state == .began || recognizer.state == .changed else { return }
        onMove(context.converter.localLocation.x)
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
            let velocity = pan.velocity(in: pan.view)
            return abs(velocity.x) > abs(velocity.y)
        }
    }
}
#endif
