import SwiftUI
import os
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

// MARK: - Exclusive art tags for Made for you

/// Tags an artist photo / album cover to one Made for you mix so neighbouring
/// cards never settle on the same face or cover.
enum MixCoverTags {
    /// `artKey` (artist id or `album:<coverArt>`) → owning mix id.
    private static let claimed = OSAllocatedUnfairLock(initialState: [String: String]())

    /// Drop claims for mixes no longer on the shelf; keep current owners.
    static func beginShelf(mixIds: [String]) {
        let keep = Set(mixIds)
        claimed.withLock { map in
            map = map.filter { keep.contains($0.value) }
        }
    }

    /// True when `artKey` is free or already owned by `mixId`.
    static func canUse(_ artKey: String, for mixId: String) -> Bool {
        claimed.withLock { map in
            guard let owner = map[artKey] else { return true }
            return owner == mixId
        }
    }

    /// Atomically claim `artKey` for `mixId`. Fails when another mix holds it.
    @discardableResult
    static func tag(_ artKey: String, for mixId: String) -> Bool {
        claimed.withLock { map in
            if let owner = map[artKey], owner != mixId { return false }
            // One mix → one tagged portrait; release any prior claim first.
            map = map.filter { $0.value != mixId }
            map[artKey] = mixId
            return true
        }
    }

    static func untag(mixId: String) {
        claimed.withLock { map in
            map = map.filter { $0.value != mixId }
        }
    }
}

// MARK: - Artists of a song list

enum CoverArtists {
    /// The artists of `songs`, most frequent first, ties in order of appearance.
    static func ranked(_ songs: [Song]) -> [ArtistRef] {
        var counts: [String: Int] = [:]
        var order: [ArtistRef] = []
        for song in songs {
            guard let ref = lead(of: song) else { continue }
            if counts[ref.id] == nil { order.append(ref) }
            counts[ref.id, default: 0] += 1
        }
        return order.enumerated()
            .sorted { a, b in
                let (ca, cb) = (counts[a.element.id] ?? 0, counts[b.element.id] ?? 0)
                return ca != cb ? ca > cb : a.offset < b.offset
            }
            .map(\.element)
    }

    /// Mixes shown side by side, each led by an artist none of the ones before it leads.
    static func distinctLeads(_ mixes: [DailyMix]) -> [DailyMix] {
        var leading = Set<String>()
        return mixes.map { mix in
            let order = CoverArtists.ranked(mix.songs)
            let reordered = order.filter { !leading.contains($0.id) } + order.filter { leading.contains($0.id) }
            if let lead = reordered.first { leading.insert(lead.id) }
            // DailyMix has no stored coverArtists — ranking is recomputed in MixCoverSpec;
            // distinctLeads only exists so a rail can reshuffle song order for cover variety.
            guard let preferred = reordered.first else { return mix }
            let preferredId = preferred.id
            var songs = mix.songs
            if let idx = songs.firstIndex(where: { CoverArtists.lead(of: $0)?.id == preferredId }), idx > 0 {
                let song = songs.remove(at: idx)
                songs.insert(song, at: 0)
                return DailyMix(
                    id: mix.id, index: mix.index, title: mix.title, subtitle: mix.subtitle,
                    colors: mix.colors, coverArtIds: mix.coverArtIds, songs: songs)
            }
            return mix
        }
    }

    /// The song's main artist. `artists` credits each name on its own; `artist` runs every
    /// name together, so it only stands in when the server predates the credits.
    static func lead(of song: Song) -> ArtistRef? {
        if let first = song.artists?.first, !first.id.isEmpty { return first }
        guard let id = song.artistId, !id.isEmpty else { return nil }
        return ArtistRef(artistId: id, name: song.artist ?? "")
    }
}

extension Song {
    /// Cover art id for editorial fallbacks — album art when the track has none.
    var displayCoverArt: String? {
        if let coverArt, !coverArt.isEmpty { return coverArt }
        if let albumId, !albumId.isEmpty { return albumId }
        return nil
    }
}

// MARK: - Mix

/// What a mix's cover shows, worked out from the mix alone.
struct MixCoverSpec {
    enum Kind {
        case genre
        case timeOfDay
        case mood
        case discovery
        case handoffs
        case mixtape
        case retrospective
        case generic
    }

    enum Template {
        case mix(kicker: String, title: String)
        case genre(words: [String])
        case year(period: String)
    }

    let template: Template
    /// Most-played first; the first with a photo leads the cover.
    let artists: [ArtistRef]
    let seed: String
    /// Song / cover fingerprint so regenerated packs reload art.
    let contentSignature: String
    /// Album covers to try when no free artist photo is available (unique, lead-first).
    let fallbackCoverArts: [(id: String, url: URL?)]
    /// Nonstop's infinity in place of the play mark.
    var symbol: String? { seed == "mfy.nonstop" ? "infinity" : nil }

    /// Artists tried for the photo before settling for an album cover.
    private static let photoCandidates = 5
    private static let albumFallbacks = 6

    init(_ mix: DailyMix, artworkURL: ((String) -> URL?)? = nil) {
        let ranked = CoverArtists.ranked(mix.songs)
        seed = mix.id
        contentSignature = mix.contentSignature
        artists = ranked
        var covers: [(id: String, url: URL?)] = []
        var seenCovers = Set<String>()
        // Prefer covers from ranked artists, then remaining songs.
        var songOrder: [Song] = []
        var takenSongs = Set<String>()
        for artist in ranked {
            if let song = mix.songs.first(where: { CoverArtists.lead(of: $0)?.id == artist.id }),
               takenSongs.insert(song.id).inserted {
                songOrder.append(song)
            }
        }
        for song in mix.songs where takenSongs.insert(song.id).inserted {
            songOrder.append(song)
        }
        for song in songOrder {
            guard let coverId = song.displayCoverArt, seenCovers.insert(coverId).inserted else { continue }
            covers.append((coverId, artworkURL?(coverId)))
            if covers.count >= Self.albumFallbacks { break }
        }
        fallbackCoverArts = covers

        let kind = Self.kind(for: mix)
        let key = Self.templateSeed(for: mix)
        switch kind {
        case .genre:
            let words = (key.isEmpty ? mix.title : key)
                .split(whereSeparator: { $0 == " " || $0 == "/" })
                .prefix(3).map(String.init)
            template = .genre(words: words.isEmpty ? [mix.title] : words)
        case .timeOfDay:
            template = .mix(kicker: String(localized: "Mix"), title: Self.daypart(key))
        case .mood:
            template = .mix(kicker: String(localized: "Mix"), title: Self.mood(key))
        case .discovery:
            template = .mix(kicker: String(localized: "For You"), title: String(localized: "New Picks"))
        case .handoffs:
            template = .mix(kicker: String(localized: "Inbox"), title: String(localized: "Sent to You"))
        case .mixtape:
            template = .mix(kicker: String(localized: "Mixtape"), title: mix.title)
        case .retrospective:
            template = .year(period: key.isEmpty ? mix.title : key)
        case .generic:
            template = .mix(
                kicker: mix.id == "mfy.nonstop" ? "" : String(localized: "Mix"),
                title: mix.coverTitle ?? mix.title)
        }
    }

    var candidates: [ArtistRef] { Array(artists.prefix(Self.photoCandidates)) }

    /// First album cover id — kept for call sites that only need a single fallback.
    var fallbackCoverArt: String? { fallbackCoverArts.first?.id }
    var fallbackCoverURL: URL? { fallbackCoverArts.first?.url }

    /// The colour the cover is built on, for the page around it.
    func accent(_ art: MixCoverArt?) -> UIColor {
        switch template {
        case .mix: return art?.portrait.band ?? CoverPalette.hashed(seed)
        case .genre: return CoverPalette.duotone(for: seed).light
        case .year: return CoverPalette.ui(0xC2185B)
        }
    }

    var needsSubject: Bool {
        if case .year = template { return true }
        return false
    }

    /// Changes whenever the cover would: template, lead artists, or pack songs.
    var taskKey: String {
        "\(seed)|\(candidates.map(\.id).joined(separator: ","))|\(contentSignature)"
    }

    private static func kind(for mix: DailyMix) -> Kind {
        let id = mix.id
        if id.hasPrefix("mfy.daypart.") { return .timeOfDay }
        if id == "mfy.newpicks" || id == "mfy.discovery" { return .discovery }
        if id == HandoffInbox.cardId { return .handoffs }
        if id.hasPrefix(Mixtape.cardPrefix) { return .mixtape }
        if id.hasPrefix("mfy.vibe.") { return .mood }
        if id.hasPrefix("mfy.genre.") { return .genre }
        if id.hasPrefix("mfy.wrapped.") || id.hasPrefix("mfy.year.") { return .retrospective }
        return .generic
    }

    private static func templateSeed(for mix: DailyMix) -> String {
        let id = mix.id
        if id.hasPrefix("mfy.daypart.") { return String(id.dropFirst("mfy.daypart.".count)) }
        if id.hasPrefix("mfy.vibe.") { return String(id.dropFirst("mfy.vibe.".count)) }
        if id.hasPrefix("mfy.genre.") { return String(id.dropFirst("mfy.genre.".count)) }
        if id.hasPrefix("mfy.wrapped.") { return String(id.dropFirst("mfy.wrapped.".count)) }
        if id.hasPrefix("mfy.year.") { return String(id.dropFirst("mfy.year.".count)) }
        return ""
    }

    private static func daypart(_ key: String) -> String {
        switch key {
        case "morning": return String(localized: "Morning")
        case "afternoon": return String(localized: "Afternoon")
        case "evening", "dusk": return String(localized: "Evening")
        default: return String(localized: "Late Night")
        }
    }

    private static func mood(_ key: String) -> String {
        switch key {
        case "chill": return String(localized: "Chill")
        case "focus": return String(localized: "Focus")
        case "feel_good": return String(localized: "Feel Good")
        default: return String(localized: "Energy")
        }
    }
}

/// A photo read for a mix cover, with the genre treatment already applied when needed.
struct MixCoverArt {
    let portrait: CoverPortrait
    let duotone: UIImage?
    let duotoneTopIsLight: Bool

    private final class Box: @unchecked Sendable {
        let art: MixCoverArt
        init(_ art: MixCoverArt) { self.art = art }
    }

    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 48
        return cache
    }()

    static func cached(_ spec: MixCoverSpec) -> MixCoverArt? {
        cache.object(forKey: spec.taskKey as NSString)?.art
    }

    static func load(_ spec: MixCoverSpec) async -> MixCoverArt? {
        if let hit = cached(spec) {
            // Re-assert the tag so a remounted rail keeps exclusive ownership.
            _ = MixCoverTags.tag(hit.portrait.artistId, for: spec.seed)
            return hit
        }

        var found: CoverPortrait?
        for artist in spec.candidates {
            if Task.isCancelled { return nil }
            guard MixCoverTags.canUse(artist.id, for: spec.seed) else { continue }
            guard let portrait = await CoverPortraits.load(artist, subject: spec.needsSubject)
            else { continue }
            guard MixCoverTags.tag(artist.id, for: spec.seed) else { continue }
            found = portrait
            break
        }

        if found == nil {
            for cover in spec.fallbackCoverArts {
                if Task.isCancelled { return nil }
                let key = "album:\(cover.id)"
                guard MixCoverTags.canUse(key, for: spec.seed) else { continue }
                guard let portrait = await CoverPortraits.album(
                    cover.id, subject: spec.needsSubject, url: cover.url)
                else { continue }
                guard MixCoverTags.tag(key, for: spec.seed) else { continue }
                found = portrait
                break
            }
        }

        guard let portrait = found else { return nil }
        var art = MixCoverArt(portrait: portrait, duotone: nil, duotoneTopIsLight: false)
        if case .genre = spec.template {
            let pair = CoverPalette.duotone(for: spec.seed)
            art = await Task.detached(priority: .utility) {
                let tinted = CoverImaging.duotone(portrait.image, dark: pair.dark, light: pair.light)
                let top = tinted?.cgImage.map { CoverImaging.average(of: $0, from: 0, to: 0.15) }
                return MixCoverArt(portrait: portrait, duotone: tinted,
                                   duotoneTopIsLight: top.map { CoverPalette.luminance($0) > 0.5 } ?? false)
            }.value
        }
        cache.setObject(Box(art), forKey: spec.taskKey as NSString)
        return art
    }
}

/// A mix's cover in the editorial system: the most-played artist's photo, framed on the face,
/// under the mix's type treatment. Draws a complete typographic cover until — or unless —
/// a photo arrives.
struct EditorialMixCover: View {
    let mix: DailyMix
    var size: CGFloat = 160
    var cornerRadius: CGFloat = 12
    /// Builds Subsonic artwork URLs for album-cover fallbacks.
    var artworkURL: ((String) -> URL?)? = nil

    /// Tagged with the spec it was loaded for, so a regenerated mix never shows the old one.
    @State private var loaded: (key: String, art: MixCoverArt)?
    /// The spec whose first try at a photo is over: past it, last launch's cover gives way.
    @State private var tried: String?

    var body: some View { editorial }

    private var editorial: some View {
        let spec = MixCoverSpec(mix, artworkURL: artworkURL)
        let art = loaded?.key == spec.taskKey ? loaded?.art : MixCoverArt.cached(spec)
        let nonstop = mix.id == "mfy.nonstop"
        // Only flash last launch's JPEG when it still matches this pack's songs.
        let last = !nonstop && art == nil && tried != spec.taskKey
            ? MixCoverSnapshots.image(mix.id, contentKey: spec.taskKey)
            : nil
        let waiting = last != nil
        return ZStack {
            if nonstop {
                NonstopCover(s: size, photo: art?.portrait.image, radius: cornerRadius)
            } else if let last {
                Image(uiImage: last).resizable()
            } else {
                cover(spec, art)
            }
        }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .animation(.easeOut(duration: 0.35), value: waiting)
            .animation(.easeOut(duration: 0.3), value: art?.portrait.artistId)
            .task(id: spec.taskKey) {
                guard loaded?.key != spec.taskKey else { return }
                // A photo that didn't come is asked again a little later: Deezer turns calls
                // away for a few seconds once its quota is reached.
                for pause in [0, 8, 30] {
                    if pause > 0 { try? await Task.sleep(for: .seconds(pause)) }
                    guard !Task.isCancelled else { return }
                    if let result = await MixCoverArt.load(spec), !Task.isCancelled {
                        loaded = (spec.taskKey, result)
                        if !nonstop {
                            MixCoverSnapshots.save(
                                Self.template(spec, result, size: size),
                                size: size,
                                id: mix.id,
                                contentKey: spec.taskKey)
                        }
                        return
                    }
                    if !Task.isCancelled { tried = spec.taskKey }
                }
            }
            .accessibilityHidden(true)
    }

    private func cover(_ spec: MixCoverSpec, _ art: MixCoverArt?) -> some View {
        Self.template(spec, art, size: size)
    }

    @ViewBuilder
    static func template(_ spec: MixCoverSpec, _ art: MixCoverArt?, size: CGFloat) -> some View {
        switch spec.template {
        case .mix(let kicker, let title):
            MixCoverTemplate(portrait: art?.portrait, kicker: kicker, title: title,
                             artists: spec.artists.map(\.name).filter { !$0.isEmpty },
                             band: art?.portrait.band ?? CoverPalette.hashed(spec.seed), s: size,
                             symbol: spec.symbol)
        case .genre(let words):
            let pair = CoverPalette.duotone(for: spec.seed)
            GenreCoverTemplate(portrait: art?.portrait, duotone: art?.duotone, words: words,
                               kicker: String(localized: "Mix"), dark: pair.dark, light: pair.light,
                               topIsLight: art?.duotoneTopIsLight ?? false, s: size)
        case .year(let period):
            YearCoverTemplate(portrait: art?.portrait, period: period,
                              kicker: String(localized: "Wrapped"), s: size)
        }
    }

    /// The mix's cover as a JPEG, photo in, for a playlist saved from it.
    @MainActor
    static func jpeg(of mix: DailyMix, artworkURL: ((String) -> URL?)? = nil) async -> Data? {
        let spec = MixCoverSpec(mix, artworkURL: artworkURL)
        let art = await MixCoverArt.load(spec)
        return CoverRendering.jpeg(template(spec, art, size: CoverRendering.side))
    }
}

/// Nonstop's cover: frosted glass in the app's accent colour over its lead artist's photo,
/// a large infinity sign and the name beneath it.
struct NonstopCover: View {
    let s: CGFloat
    var photo: UIImage?
    var radius: CGFloat = 12

    var body: some View {
        ZStack {
            Color(white: 0.1)
            if let photo {
                Image(uiImage: photo).resizable().scaledToFill()
                    .frame(width: s, height: s).blur(radius: s * 0.06).opacity(0.85)
            }
            DromeTheme.accent.opacity(photo == nil ? 0.55 : 0.45)
            LinearGradient(colors: [.white.opacity(0.22), .clear], startPoint: .top, endPoint: .center)
            Image(systemName: "infinity")
                .font(.system(size: s * 0.48, weight: .black))
                .foregroundStyle(.white)
                .offset(y: -s * 0.05)
            CapText(text: "NONSTOP", font: CoverFont.wide, size: s * 0.058, color: .white)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, s * 0.09)
        }
        .frame(width: s, height: s)
        .clipped()
        .overlay {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(LinearGradient(colors: [.white.opacity(0.45), .white.opacity(0.1)],
                                             startPoint: .top, endPoint: .bottom), lineWidth: max(1, s * 0.006))
        }
    }
}

/// Each mix's cover as last drawn, kept on disk: shown at launch while the photos load again.
@MainActor
enum MixCoverSnapshots {
    private static let folder = URL.cachesDirectory.appendingPathComponent("MixCovers", isDirectory: true)
    private static let memory = NSCache<NSString, UIImage>()
    /// mix id → taskKey last written this launch (or loaded from sidecar).
    private static var contentKeys: [String: String] = [:]

    private static func fileBase(_ id: String) -> String {
        id.replacingOccurrences(of: "/", with: "_")
    }

    private static func url(_ id: String) -> URL {
        folder.appendingPathComponent(fileBase(id) + ".jpg")
    }

    private static func keyURL(_ id: String) -> URL {
        folder.appendingPathComponent(fileBase(id) + ".key")
    }

    private static func storedKey(_ id: String) -> String? {
        if let hit = contentKeys[id] { return hit }
        guard let data = try? Data(contentsOf: keyURL(id)),
              let key = String(data: data, encoding: .utf8),
              !key.isEmpty else { return nil }
        contentKeys[id] = key
        return key
    }

    /// Returns the snapshot only when it still matches this pack's `contentKey`.
    static func image(_ id: String, contentKey: String) -> UIImage? {
        guard storedKey(id) == contentKey else { return nil }
        if let hit = memory.object(forKey: id as NSString) { return hit }
        guard let image = UIImage(contentsOfFile: url(id).path) else { return nil }
        memory.setObject(image, forKey: id as NSString)
        return image
    }

    /// Write (or replace) when the pack contents / cover key changed.
    static func save(_ cover: some View, size: CGFloat, id: String, contentKey: String) {
        if contentKeys[id] == contentKey { return }
        let renderer = ImageRenderer(content: cover.frame(width: size, height: size))
        renderer.scale = 2
        renderer.isOpaque = true
        guard let image = renderer.uiImage, let data = image.jpegData(compressionQuality: 0.85) else { return }
        memory.setObject(image, forKey: id as NSString)
        contentKeys[id] = contentKey
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: url(id), options: .atomic)
        try? Data(contentKey.utf8).write(to: keyURL(id), options: .atomic)
    }
}

// MARK: - Radio

/// What a radio's cover shows, worked out from its songs alone.
struct RadioCoverSpec {
    let seed: ArtistRef?
    /// Artists the radio found around the seed, most frequent first.
    let others: [ArtistRef]
    let name: String
    let seedCoverArt: String?
    let seedCoverURL: URL?

    private static let sideCandidates = 6

    init(songs: [Song], fallbackName: String, artworkURL: ((String) -> URL?)? = nil) {
        seed = songs.first.flatMap(CoverArtists.lead(of:))
        let seedId = seed?.id
        others = Array(CoverArtists.ranked(Array(songs.dropFirst()))
            .filter { $0.id != seedId }
            .prefix(Self.sideCandidates))
        name = seed?.name.isEmpty == false ? seed?.name ?? fallbackName : fallbackName
        seedCoverArt = songs.first?.displayCoverArt
        seedCoverURL = seedCoverArt.flatMap { artworkURL?($0) }
    }

    var seedKey: String { seed?.id ?? "" }
    var sidesKey: String { others.map(\.id).joined(separator: ",") }

    /// The seed's photo, else the seed song's album cover.
    func lead() async -> CoverPortrait? {
        guard let seed else { return nil }
        if let portrait = await CoverPortraits.load(seed, subject: false) { return portrait }
        guard !Task.isCancelled, let seedCoverArt else { return nil }
        return await CoverPortraits.album(seedCoverArt, subject: false, url: seedCoverURL)
    }

    /// The first two artists around the seed with a photo, and the names for the strip.
    func sides() async -> (portraits: [CoverPortrait], names: [String]) {
        var found: [CoverPortrait] = []
        var names: [String] = []
        for artist in others where found.count < 2 {
            if Task.isCancelled { break }
            if let portrait = await CoverPortraits.load(artist, subject: false) {
                found.append(portrait)
                names.append(artist.name)
            }
        }
        return (found, names.isEmpty ? others.prefix(2).map(\.name) : names)
    }

    func template(lead: CoverPortrait?, sides: [CoverPortrait], names: [String], isLoading: Bool,
                  size: CGFloat) -> RadioCoverTemplate {
        RadioCoverTemplate(lead: lead, left: sides.first, right: sides.dropFirst().first, name: name,
                           artists: names, field: lead?.band ?? CoverPalette.hashed(name),
                           isLoading: isLoading, s: size)
    }

    /// The cover as a JPEG, photos in, for a playlist saved from the radio.
    @MainActor
    func jpeg() async -> Data? {
        async let lead = lead()
        async let sides = sides()
        let (portrait, around) = await (lead, sides)
        return CoverRendering.jpeg(template(lead: portrait, sides: around.portraits, names: around.names,
                                            isLoading: false, size: CoverRendering.side))
    }
}

/// A radio's cover: its seed artist in the big disc, two artists the radio found around it,
/// on the seed photo's colour. The side discs arrive once the radio has songs.
struct EditorialRadioCover: View {
    /// The radio's songs, seed first.
    let songs: [Song]
    var fallbackName: String = ""
    var size: CGFloat = 200
    var cornerRadius: CGFloat = 12
    /// The radio is still being put together: its rings travel.
    var isLoading = false
    var artworkURL: ((String) -> URL?)? = nil

    /// Tagged with the seed / side artists they were loaded for.
    @State private var lead: (key: String, portrait: CoverPortrait)?
    @State private var sides: (key: String, portraits: [CoverPortrait], names: [String]) = ("", [], [])

    var body: some View {
        let spec = RadioCoverSpec(songs: songs, fallbackName: fallbackName, artworkURL: artworkURL)
        let seedKey = spec.seedKey
        let sidesKey = spec.sidesKey
        let current = lead?.key == seedKey ? lead?.portrait
            : spec.seed.flatMap { CoverPortraits.cached($0.id, subject: false) }
        let shownSides = sides.key == sidesKey ? sides.portraits : []
        spec.template(lead: current, sides: shownSides, names: sides.key == sidesKey ? sides.names : [],
                      isLoading: isLoading, size: size)
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .animation(.easeOut(duration: 0.3), value: shownSides.map(\.artistId))
            .animation(.easeOut(duration: 0.3), value: current?.band)
            .animation(.easeOut(duration: 0.3), value: current?.artistId)
            .task(id: seedKey) {
                guard spec.seed != nil, lead?.key != seedKey else { return }
                if let result = await spec.lead(), !Task.isCancelled { lead = (seedKey, result) }
            }
            .task(id: sidesKey) {
                guard sides.key != sidesKey || sides.portraits.count < 2 else { return }
                let found = await spec.sides()
                if !Task.isCancelled { sides = (sidesKey, found.portraits, found.names) }
            }
            .accessibilityHidden(true)
    }
}
