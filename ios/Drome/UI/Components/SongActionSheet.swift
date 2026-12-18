import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Spotify-style bottom sheet for a song row (long-press or "…"), shown by
/// `SongActionsPresenter`. Anything that presents or navigates runs after the
/// sheet has finished dismissing.
struct SongActionSheet: View {
    enum Deferred {
        case addToPlaylist
        case share
        case album
        case artist(SongNavigation.ArtistRoute)
        case removeFromPlaylist
    }

    let song: Song
    var canRemoveFromPlaylist: Bool
    var removeFromPlaylistTitle: String
    var omitRotationToggle: Bool
    /// Close the sheet; run `then` (if any) once it's gone.
    var close: (Deferred?) -> Void

    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var ratings: RatingsStore
    @EnvironmentObject private var rotation: RotationManager
    @EnvironmentObject private var downloads: DownloadManager
    @Environment(\.session) private var session

    var body: some View {
        List {
            Section {
                header
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 8, trailing: 4))
                    .listRowSeparator(.hidden)
                HStack {
                    Text("Rating")
                        .foregroundStyle(DromeTheme.muted)
                    Spacer()
                    StarRatingControl(rating: ratings.rating(for: song), size: 18) { value in
                        ratings.setRating(value, for: song)
                    }
                }
                .listRowBackground(DromeTheme.elevated)
            }

            Section {
                row("Play Next", "text.line.first.and.arrowtriangle.forward") {
                    player.playNext(song)
                    close(nil)
                }
                row("Add to Queue", "text.append") {
                    player.addToQueue(song)
                    close(nil)
                }
                row("Add to Playlist", "text.badge.plus") { close(.addToPlaylist) }
            }

            Section {
                if SongNavigation.albumRoute(for: song) != nil {
                    row("Go to Album", "square.stack") { close(.album) }
                }
                let artists = SongNavigation.artistRoutes(for: song)
                if artists.count > 1 {
                    ForEach(artists) { route in
                        row("Go to \(route.name)", "person.wave.2") { close(.artist(route)) }
                    }
                } else if let route = artists.first ?? SongNavigation.artistRoute(for: song) {
                    row("Go to Artist", "person.wave.2") { close(.artist(route)) }
                }
            }

            Section {
                downloadRow
                row("Share", "square.and.arrow.up") { close(.share) }
                if !omitRotationToggle {
                    if rotation.contains(song.id) {
                        row("Remove from Out of Rotation", "lock.open") {
                            Task { await rotation.remove(song, manual: true) }
                            close(nil)
                        }
                    } else {
                        row("Add to Out of Rotation", "lock") {
                            Task { await rotation.add(song, manual: true) }
                            close(nil)
                        }
                    }
                }
                if canRemoveFromPlaylist {
                    // An x, not a trash can: "Remove Download" already uses
                    // trash in this sheet, and nothing is deleted here.
                    row(removeFromPlaylistTitle, "xmark.circle", role: .destructive) {
                        close(.removeFromPlaylist)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(12)
        // The sheet is sized to fit every row, so a swipe shouldn't move it;
        // it only scrolls if the rows really overflow (very large text).
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .scrollContentBackground(.hidden)
        .background(DromeTheme.background)
        .preferredColorScheme(.dark)
    }

    /// Sheet height (points) that fits every row without scrolling. Counted
    /// from the rows the sheet will show, so it holds on any phone size.
    /// Measured on device: ~50pt per row, ~12pt between sections, ~155pt
    /// for the grabber, header and Rating row.
    static func idealHeight(
        for song: Song,
        session: AppSession?,
        canRemove: Bool,
        omitRotationToggle: Bool
    ) -> CGFloat {
        var rows = 3 // Play Next, Add to Queue, Add to Playlist
        var sections = 2 // header + Rating, queue
        var nav = SongNavigation.albumRoute(for: song) != nil ? 1 : 0
        let artists = SongNavigation.artistRoutes(for: song)
        if artists.count > 1 {
            nav += artists.count
        } else if !artists.isEmpty || SongNavigation.artistRoute(for: song) != nil {
            nav += 1
        }
        if nav > 0 { sections += 1 }
        rows += nav
        rows += 2 // Download, Share
        if !omitRotationToggle { rows += 1 }
        if canRemove { rows += 1 }
        sections += 1
        let metrics = UIFontMetrics(forTextStyle: .body)
        return metrics.scaledValue(for: 155)
            + CGFloat(rows) * metrics.scaledValue(for: 50)
            + CGFloat(sections - 1) * 12
            + 20
    }

    private var header: some View {
        HStack(spacing: 12) {
            RemoteImage(url: session?.artworkURL(for: song, size: 120))
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: DromeTheme.Radius.md, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(song.title)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Text([song.displayArtist, song.album ?? ""]
                        .filter { !$0.isEmpty }
                        .joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(DromeTheme.muted)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var downloadRow: some View {
        if downloads.isDownloaded(song.id) {
            row("Remove Download", "trash", role: .destructive) {
                downloads.remove(songId: song.id)
                close(nil)
            }
        } else if downloads.isBusy(song.id) {
            row("Cancel Download", "stop.circle", role: .destructive) {
                downloads.cancel(songId: song.id)
                close(nil)
            }
        } else {
            row("Download", "arrow.down.circle") {
                downloads.download([song])
                close(nil)
            }
        }
    }

    private func row(
        _ title: String,
        _ systemImage: String,
        role: ButtonRole? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(role: role, action: action) {
            Label(title, systemImage: systemImage)
        }
        .listRowBackground(DromeTheme.elevated)
    }
}

/// Shows `SongActionSheet` from the top view controller instead of a `.sheet`
/// on the song row. Rows live inside Lists that reload (playlist and album
/// pages refresh from the network, and the Library list that pushed them
/// refreshes too); a sheet owned by a row closes as soon as that row is
/// rebuilt, which looked like the sheet opening and then going away. This
/// presentation stays up until the listener closes it.
#if os(macOS)
@MainActor
enum SongActionsPresenter {
    struct Context {
        var canRemoveFromPlaylist: Bool
        var removeFromPlaylistTitle: String
        var omitRotationToggle: Bool
        var accent: Color
        /// Accessibility text sizes get a full-height sheet that scrolls.
        var usesLargeDetent: Bool
        var navigator: SongNavigator?
        var onRemoveFromPlaylist: (() -> Void)?
        var onAddToPlaylist: () -> Void
    }

    private static weak var current: NSWindow?

    /// A window sheet on the Mac, owned by the window rather than the row
    /// (rows rebuild when their list reloads), like the iPhone's page sheet.
    static func present(song: Song, session: AppSession, context: Context) {
        if current != nil { return }
        guard let parent = NSApp.keyWindow ?? NSApp.mainWindow else { return }

        let coordinator = Coordinator(song: song, context: context)
        let height = SongActionSheet.idealHeight(
            for: song, session: session,
            canRemove: context.canRemoveFromPlaylist,
            omitRotationToggle: context.omitRotationToggle)
        let root = SongActionSheet(
            song: song,
            canRemoveFromPlaylist: context.canRemoveFromPlaylist,
            removeFromPlaylistTitle: context.removeFromPlaylistTitle,
            omitRotationToggle: context.omitRotationToggle
        ) { then in
            coordinator.close(then: then)
        }
        .dromeSession(session)
        .environment(\.dromeAccent, context.accent)
        .tint(context.accent)
        .preferredColorScheme(.dark)
        .frame(width: 420, height: min(max(height, 320), 720))
        .background {
            // Esc closes it, as it would any Mac sheet.
            Button("Close") { coordinator.close(then: nil) }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        }

        let sheet = NSWindow(contentViewController: NSHostingController(rootView: root))
        sheet.isReleasedWhenClosed = false
        sheet.appearance = NSAppearance(named: .darkAqua)
        sheet.backgroundColor = NSColor(DromeTheme.background)
        coordinator.sheet = sheet
        current = sheet
        parent.beginSheet(sheet)
    }

    /// Owned by the sheet's close callback, so it lives exactly as long as
    /// the sheet does.
    @MainActor
    private final class Coordinator {
        let song: Song
        let context: Context
        weak var sheet: NSWindow?
        private var closing = false

        init(song: Song, context: Context) {
            self.song = song
            self.context = context
        }

        func close(then action: SongActionSheet.Deferred?) {
            guard !closing, let sheet else { return }
            closing = true
            sheet.sheetParent?.endSheet(sheet)
            sheet.close()
            SongActionsPresenter.current = nil
            if let action { run(action) }
        }

        private func run(_ action: SongActionSheet.Deferred) {
            switch action {
            case .addToPlaylist:
                context.onAddToPlaylist()
            case .share:
                SongShare.present(song: song)
            case .album:
                context.navigator?.viewAlbum(for: song)
            case .artist(let route):
                context.navigator?.viewArtist(id: route.artistId, name: route.name)
            case .removeFromPlaylist:
                context.onRemoveFromPlaylist?()
            }
        }
    }
}
#else
@MainActor
enum SongActionsPresenter {
    struct Context {
        var canRemoveFromPlaylist: Bool
        var removeFromPlaylistTitle: String
        var omitRotationToggle: Bool
        var accent: Color
        /// Accessibility text sizes get a full-height sheet that scrolls.
        var usesLargeDetent: Bool
        var navigator: SongNavigator?
        var onRemoveFromPlaylist: (() -> Void)?
        var onAddToPlaylist: () -> Void
    }

    private static weak var current: UIViewController?

    static func present(song: Song, session: AppSession, context: Context) {
        // A second tap while the sheet is opening shouldn't stack another.
        if let current, current.presentingViewController != nil, !current.isBeingDismissed {
            return
        }
        guard let presenter = presentingController() else { return }

        let coordinator = Coordinator(song: song, context: context)
        let root = SongActionSheet(
            song: song,
            canRemoveFromPlaylist: context.canRemoveFromPlaylist,
            removeFromPlaylistTitle: context.removeFromPlaylistTitle,
            omitRotationToggle: context.omitRotationToggle
        ) { then in
            coordinator.close(then: then)
        }
        .dromeSession(session)
        .environment(\.dromeAccent, context.accent)
        .tint(context.accent)

        let host = UIHostingController(rootView: root)
        host.modalPresentationStyle = .pageSheet
        host.overrideUserInterfaceStyle = .dark
        host.view.backgroundColor = UIColor(DromeTheme.background)
        if let sheet = host.sheetPresentationController {
            if context.usesLargeDetent {
                sheet.detents = [.large()]
            } else {
                let height = SongActionSheet.idealHeight(
                    for: song, session: session,
                    canRemove: context.canRemoveFromPlaylist,
                    omitRotationToggle: context.omitRotationToggle)
                // One fixed height that fits every row; it can't be dragged
                // up to full screen (swipe down still closes it).
                sheet.detents = [.custom(identifier: .init("drome.songActions")) { resolution in
                    min(height, resolution.maximumDetentValue)
                }]
            }
            sheet.prefersGrabberVisible = false
        }
        coordinator.host = host
        current = host
        presenter.present(host, animated: true)
    }

    private static func presentingController() -> UIViewController? {
        var top = SongShare.topViewController()
        while let candidate = top, candidate.isBeingDismissed,
              let below = candidate.presentingViewController {
            top = below
        }
        return top
    }

    /// Owned by the sheet's close callback, so it lives exactly as long as
    /// the sheet does.
    @MainActor
    private final class Coordinator {
        let song: Song
        let context: Context
        weak var host: UIViewController?
        private var closing = false

        init(song: Song, context: Context) {
            self.song = song
            self.context = context
        }

        func close(then action: SongActionSheet.Deferred?) {
            guard !closing, let host else { return }
            closing = true
            host.dismiss(animated: true) { [self] in
                if let action { run(action) }
            }
        }

        private func run(_ action: SongActionSheet.Deferred) {
            switch action {
            case .addToPlaylist:
                context.onAddToPlaylist()
            case .share:
                SongShare.present(song: song)
            case .album:
                context.navigator?.viewAlbum(for: song)
            case .artist(let route):
                context.navigator?.viewArtist(id: route.artistId, name: route.name)
            case .removeFromPlaylist:
                context.onRemoveFromPlaylist?()
            }
        }
    }
}
#endif
