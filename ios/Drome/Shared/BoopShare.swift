#if os(iOS) || os(macOS)
import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import LinkPresentation
import UniformTypeIdentifiers

/// Something Boop can open (album, artist, playlist, station, podcast,
/// challenge…), shared as a link that works in Messages, Discord, Mail and
/// the rest.
///
/// With a companion server the link is an https page (`/s/{token}`) with a
/// rich preview that hands people with Boop straight to `deepLink`. Without
/// one, the drome:// link itself is shared.
struct BoopShareTarget {
    enum Kind: String {
        case album, artist, playlist, radio, podcast, episode, book, game
    }

    var kind: Kind
    /// What it is (an id, a feed URL, a station id). The same person sharing
    /// the same ref again keeps the same page.
    var ref: String
    var title: String
    var subtitle = ""
    var detail = ""
    var deepLink: URL
    /// Subsonic cover ids, tried in order (cached art first).
    var coverIDs: [String] = []
    /// Remote art (station logos, podcast artwork).
    var coverURL: URL?
    /// Art that's ready to go (Arcade cards).
    var coverImage: UIImage?
    /// Art that has to be fetched some other way (station logos).
    var loadCover: (@MainActor () async -> UIImage?)?
    /// The art is already a finished card: don't frame it again.
    var coverIsCard = false
    /// Sent along with the link where the app takes text.
    var message: String?
}

@MainActor
enum BoopShare {
    static func present(_ target: BoopShareTarget) {
        guard !SharePrepHUD.isVisible else { return }
        SharePrepHUD.show()
        Task {
            await presentAsync(target)
            SharePrepHUD.hide()
        }
    }

    private static func presentAsync(_ target: BoopShareTarget) async {
        let cover = await coverImage(for: target)
        var webURL: URL?
        if let client = AppEnvironment.shared?.session?.wishlist {
            let jpeg = cover.flatMap(SongShare.shareJPEG(from:))
            let accent = cover.map(SongShare.accentHex(from:)) ?? ""
            let work: () async -> URL? = {
                try? await client.createLinkShare(
                    kind: target.kind.rawValue, ref: target.ref, title: target.title,
                    subtitle: target.subtitle, detail: target.detail, accent: accent,
                    deep: target.deepLink, coverJPEG: jpeg)
            }
            // Not a task group: that waits on the upload even after the deadline.
            webURL = await PlaybackResilience.withDeadline(seconds: 4, work) ?? nil
        }
        let link = webURL ?? target.deepLink
        let headline = target.subtitle.isEmpty ? target.title : "\(target.title) — \(target.subtitle)"
        #if os(macOS)
        // The share card is drawn by the iMessage code, which the Mac doesn't have.
        let card = cover
        #else
        let card = target.coverIsCard
            ? cover
            : MessageCardImage.render(cover: cover, title: target.title, artist: target.subtitle)
        #endif

        let metadata = LPLinkMetadata()
        metadata.title = headline
        metadata.originalURL = link
        metadata.url = link
        if let card, let jpeg = SongShare.shareJPEG(from: card) {
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: UTType.jpeg.identifier, visibility: .all) { completion in
                completion(jpeg, nil)
                return Progress(totalUnitCount: 0)
            }
            metadata.imageProvider = provider
            metadata.iconProvider = provider
        }

        let message = target.message.flatMap { $0.isEmpty ? nil : $0 }
        #if os(macOS)
        _ = metadata
        SharePrepHUD.hide()
        MacSharePicker.show(items: [(message ?? headline) as NSString, link as NSURL])
        #else
        var items: [Any] = []
        if let message {
            items.append(MessageItem(message: message))
        }
        items.append(LinkItem(headline: headline, link: link, message: message, metadata: metadata))
        let activity = UIActivityViewController(activityItems: items, applicationActivities: nil)
        activity.excludedActivityTypes = [.assignToContact, .addToReadingList, .openInIBooks]

        guard let presenter = SongShare.topViewController() else { return }
        if let popover = activity.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        SharePrepHUD.hide()
        presenter.present(activity, animated: true)
        #endif
    }

    private static func coverImage(for target: BoopShareTarget) async -> UIImage? {
        if let image = target.coverImage { return image }
        let ids = target.coverIDs.filter { !$0.isEmpty }
        if let cached = ImageLoader.shared.previewCover(ids: ids) { return cached }
        if let session = AppEnvironment.shared?.session {
            for id in ids {
                guard let url = session.artworkURL(id: id, size: 300) else { continue }
                if let image = ImageLoader.shared.previewImage(for: url) { return image }
            }
            if let first = ids.first, let url = session.artworkURL(id: first, size: 300),
               let image = await ImageLoader.shared.image(for: url) {
                return image
            }
        }
        if let url = target.coverURL, let image = await ImageLoader.shared.image(for: url) {
            return image
        }
        if let loadCover = target.loadCover {
            return await loadCover()
        }
        return nil
    }

    #if os(iOS)
    /// Mail, Copy, Discord, Slack: one block of text works better there than
    /// separate items (a single text field may keep only the first).
    nonisolated private static func wantsText(_ activityType: UIActivity.ActivityType?) -> Bool {
        let raw = activityType?.rawValue ?? ""
        return activityType == .mail
            || activityType == .copyToPasteboard
            || raw.localizedCaseInsensitiveContains("discord")
            || raw.localizedCaseInsensitiveContains("slack")
    }

    /// The note beside the link ("Beat my 4,200"). Folded into the link's
    /// text for text-only targets, so it never pushes the link out.
    private final class MessageItem: NSObject, UIActivityItemSource {
        let message: String

        init(message: String) {
            self.message = message
        }

        func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any {
            message
        }

        func activityViewController(
            _ activityViewController: UIActivityViewController,
            itemForActivityType activityType: UIActivity.ActivityType?
        ) -> Any? {
            BoopShare.wantsText(activityType) ? nil : message
        }
    }

    private final class LinkItem: NSObject, UIActivityItemSource {
        let headline: String
        let link: URL
        let message: String?
        let metadata: LPLinkMetadata

        init(headline: String, link: URL, message: String?, metadata: LPLinkMetadata) {
            self.headline = headline
            self.link = link
            self.message = message
            self.metadata = metadata
        }

        func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any {
            link
        }

        func activityViewController(
            _ activityViewController: UIActivityViewController,
            itemForActivityType activityType: UIActivity.ActivityType?
        ) -> Any? {
            if BoopShare.wantsText(activityType) {
                return "\(message ?? headline)\n\(link.absoluteString)"
            }
            return link
        }

        func activityViewController(
            _ activityViewController: UIActivityViewController,
            subjectForActivityType activityType: UIActivity.ActivityType?
        ) -> String {
            headline
        }

        func activityViewControllerLinkMetadata(_ activityViewController: UIActivityViewController) -> LPLinkMetadata? {
            metadata
        }
    }
    #endif
}

// MARK: - Library shortcuts

extension BoopShareTarget {
    static func album(id: String, name: String, artist: String?, year: Int?, songCount: Int?, coverArt: String?) -> BoopShareTarget {
        let detail = [year.map(String.init), songCount.map { "\($0) song\($0 == 1 ? "" : "s")" }]
            .compactMap { $0 }
            .joined(separator: " · ")
        return BoopShareTarget(
            kind: .album, ref: id, title: name, subtitle: artist ?? "", detail: detail,
            deepLink: DeepLink.albumURL(id: id), coverIDs: [coverArt, id].compactMap { $0 })
    }

    /// `photo` is the picture the artist page shows; without one the card
    /// uses the server's artist art.
    static func artist(id: String, name: String, coverArt: String?, photo: URL? = nil) -> BoopShareTarget {
        BoopShareTarget(
            kind: .artist, ref: id, title: name, subtitle: "Artist",
            deepLink: DeepLink.artistURL(id: id),
            coverIDs: photo == nil ? [coverArt, id].compactMap { $0 } : [],
            coverURL: photo)
    }

    static func playlist(_ playlist: Playlist, songs: [Song]) -> BoopShareTarget {
        let count = playlist.songCount ?? songs.count
        let owner = playlist.owner.map { "By \($0)" } ?? ""
        return BoopShareTarget(
            kind: .playlist, ref: playlist.id, title: playlist.name, subtitle: owner,
            detail: count > 0 ? "\(count) song\(count == 1 ? "" : "s")" : "",
            deepLink: PlaylistShare.url(playlistId: playlist.id),
            coverIDs: ([playlist.coverArt] + songs.prefix(4).map { $0.coverArt ?? $0.albumId }).compactMap { $0 })
    }
}

// MARK: - Listen shortcuts

extension BoopShareTarget {
    static func podcast(_ show: PodcastShow) -> BoopShareTarget? {
        guard let deep = DeepLink.podcastURL(feed: show.feedURL) else { return nil }
        return BoopShareTarget(
            kind: .podcast, ref: show.feedURL, title: show.title,
            subtitle: show.author ?? "", detail: show.category ?? "",
            deepLink: deep, coverURL: show.imageURL)
    }

    static func episode(_ episode: PodcastEpisode, show: PodcastShow) -> BoopShareTarget? {
        guard let deep = DeepLink.episodeURL(feed: show.feedURL, episodeID: episode.id) else { return nil }
        let date = episode.pubDate?.formatted(.dateTime.month(.abbreviated).day().year())
        let length = episode.duration.flatMap { $0 > 0 ? Self.length(seconds: Int($0)) : nil }
        // Episode ids (feed guids) are only unique within their feed.
        return BoopShareTarget(
            kind: .episode, ref: show.feedURL + "\n" + episode.id, title: episode.title, subtitle: show.title,
            detail: [date, length].compactMap { $0 }.joined(separator: " · "),
            deepLink: deep, coverURL: episode.imageURL ?? show.imageURL)
    }

    static func book(_ book: Audiobook) -> BoopShareTarget {
        let length = book.duration.flatMap { $0 > 0 ? Self.length(seconds: $0) : nil }
        return BoopShareTarget(
            kind: .book, ref: book.id, title: book.title, subtitle: book.author ?? "",
            detail: [book.year.map(String.init), length].compactMap { $0 }.joined(separator: " · "),
            deepLink: DeepLink.bookURL(id: book.id), coverIDs: [book.coverArt, book.id].compactMap { $0 })
    }

    /// `subtitle` is a friendly line ("Public radio · Boston"), never a hostname.
    @MainActor
    static func radio(_ station: InternetRadioStation, subtitle: String? = nil) -> BoopShareTarget? {
        guard let deep = DeepLink.radioURL(
            name: station.name, stream: station.streamUrl, homePage: station.homePageUrl, id: station.id)
        else { return nil }
        return BoopShareTarget(
            kind: .radio, ref: station.streamUrl, title: station.name,
            subtitle: subtitle ?? "Radio station", deepLink: deep,
            coverImage: RadioLogos.shared.cachedLogo(for: station),
            loadCover: { await RadioLogos.shared.logo(for: station) })
    }

    private static func length(seconds: Int) -> String {
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        if hours > 0 { return minutes > 0 ? "\(hours) hr \(minutes) min" : "\(hours) hr" }
        return "\(max(1, minutes)) min"
    }
}

// MARK: - Arcade cards

/// The picture a challenge travels with: the score to beat (Snippet,
/// Karaoke) or five empty slots (Blind Rank), in the game's colours.
struct ArcadeChallengeCard: View {
    var challenge: GameChallenge
    var accent: Color

    var body: some View {
        ZStack {
            Color(red: 0.05, green: 0.05, blue: 0.055)
            LinearGradient(colors: [accent.opacity(0.95), accent.opacity(0.35), .clear],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    BoopBars(active: false, color: .white, height: 40)
                        .frame(width: 70, alignment: .leading)
                    Spacer()
                    Text("BOOP ARCADE")
                        .font(.custom(CoverFont.label, size: 18))
                        .opacity(0.85)
                }
                Spacer(minLength: 0)
                Text(Self.gameName(challenge.kind).uppercased())
                    .font(.custom(CoverFont.label, size: 22))
                    .opacity(0.85)
                Text(headline.uppercased())
                    .font(.custom(CoverFont.wide, size: 44))
                    .lineLimit(2)
                    .minimumScaleFactor(0.5)
                    .padding(.top, 4)
                if challenge.kind == .karaoke {
                    Text(Self.karaokeScore(challenge))
                        .font(.custom(CoverFont.title, size: 150))
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                    Text([challenge.karaoke?.artist, challenge.label].compactMap { $0 }.filter { !$0.isEmpty }
                        .joined(separator: " · "))
                        .font(.custom(CoverFont.label, size: 22))
                        .lineLimit(1)
                        .opacity(0.85)
                } else if challenge.kind == .snippet {
                    Text(challenge.total.formatted())
                        .font(.custom(CoverFont.title, size: 150))
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                    HStack(spacing: 8) {
                        ForEach(Array(challenge.steps.enumerated()), id: \.offset) { _, step in
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(StepGlyph.color(step))
                                .frame(width: 34, height: 34)
                        }
                    }
                } else {
                    HStack(spacing: 12) {
                        ForEach(1...5, id: \.self) { rank in
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(.white.opacity(0.7), style: StrokeStyle(lineWidth: 3, dash: [9, 7]))
                                .frame(width: 84, height: 84)
                                .overlay(Text("\(rank)").font(.custom(CoverFont.title, size: 44)))
                        }
                    }
                    .padding(.top, 24)
                }
                Spacer(minLength: 0)
                Text(footer)
                    .font(.system(size: 26, weight: .semibold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
            }
            .padding(44)
            .foregroundStyle(.white)
        }
        .frame(width: 640, height: 640)
    }

    private var headline: String {
        if challenge.kind == .karaoke { return challenge.karaoke?.title ?? "Karaoke" }
        return challenge.label ?? "Challenge"
    }

    private var footer: String {
        switch challenge.kind {
        case .snippet: return "\(challenge.from) set the score. Same clips, your turn."
        case .blindRank: return "\(challenge.from) ranked five songs. Rank them blind."
        case .karaoke: return "\(challenge.from) sang this one. Your turn at the mic."
        }
    }

    static func gameName(_ kind: GameChallenge.Kind) -> String {
        switch kind {
        case .snippet: return "Snippet"
        case .blindRank: return "Blind Rank"
        case .karaoke: return "Karaoke"
        }
    }

    /// Karaoke points travel as the score × 100.
    static func karaokeScore(_ challenge: GameChallenge) -> String {
        (Double(challenge.total) / 100).formatted(.number.precision(.fractionLength(2)))
    }

    @MainActor
    static func render(_ challenge: GameChallenge, accent: Color) -> UIImage? {
        let renderer = ImageRenderer(content: ArcadeChallengeCard(challenge: challenge, accent: accent))
        renderer.scale = 1
        return renderer.uiImage
    }
}

extension BoopShareTarget {
    /// A challenge link. The challenge rides inside the drome:// link, so the
    /// friend's phone needs nothing but that.
    @MainActor
    static func challenge(_ challenge: GameChallenge, accent: Color, message: String) -> BoopShareTarget? {
        guard let deep = challenge.url else { return nil }
        let subtitle: String
        let detail: String
        switch challenge.kind {
        case .karaoke:
            subtitle = ["Karaoke", challenge.karaoke?.title].compactMap { $0 }.joined(separator: " · ")
            detail = "Score to beat: \(ArcadeChallengeCard.karaokeScore(challenge))"
        case .snippet:
            subtitle = ["Snippet", challenge.label].compactMap { $0 }.joined(separator: " · ")
            detail = "Score to beat: \(challenge.total.formatted())"
        case .blindRank:
            subtitle = ["Blind Rank", challenge.label].compactMap { $0 }.joined(separator: " · ")
            detail = "Rank five songs blind, then compare"
        }
        return BoopShareTarget(
            kind: .game, ref: ArcadeStore.challengeID(challenge),
            title: "\(challenge.from) challenged you", subtitle: subtitle, detail: detail,
            deepLink: deep, coverImage: ArcadeChallengeCard.render(challenge, accent: accent),
            coverIsCard: true, message: message)
    }
}
#endif
