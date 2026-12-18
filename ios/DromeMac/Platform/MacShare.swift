#if os(macOS)
import AppKit
import SwiftUI

/// Sharing on the Mac: the same Boop links as the iPhone (the companion's
/// HTTPS card page when it answers in time, otherwise the drome:// link),
/// offered in the standard share menu next to the pointer.
enum SongShare {
    static func url(songId: String) -> URL {
        URL(string: "drome://track/\(songId)")!
    }

    @MainActor
    static func present(song: Song) {
        guard !SharePrepHUD.isVisible else { return }
        SharePrepHUD.show()
        Task {
            await presentAsync(song: song)
            SharePrepHUD.hide()
        }
    }

    /// Back-compat for call sites that only have an id.
    @MainActor
    static func present(songId: String, title: String? = nil) {
        var song = Song(id: songId, title: title ?? "Track")
        song.artist = nil
        present(song: song)
    }

    @MainActor
    private static func presentAsync(song: Song) async {
        let title = song.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = song.displayArtist
        let album = (song.album ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let headline = artist.isEmpty ? title : "\(title) — \(artist)"

        var webURL: URL?
        if let session = AppEnvironment.shared?.session, let client = session.wishlist {
            let coverIDs = [song.coverArt, song.albumId, song.id].compactMap { $0 }.filter { !$0.isEmpty }
            var cover = ImageLoader.shared.previewCover(ids: coverIDs)
            if cover == nil, let url = session.artworkURL(for: song, size: 300) {
                cover = await ImageLoader.shared.image(for: url)
            }
            let jpeg = cover.flatMap(shareJPEG(from:))
            let accent = cover.map(accentHex(from:)) ?? "#3D7EFF"
            webURL = await PlaybackResilience.withDeadline(seconds: 4) {
                try? await client.createTrackShare(
                    songId: song.id, title: title, artist: artist, album: album,
                    accent: accent, coverJPEG: jpeg)
            } ?? nil
        }
        MacSharePicker.show(items: [headline as NSString, (webURL ?? url(songId: song.id)) as NSURL])
    }

    /// Small enough to upload quickly; sharp enough for the share card.
    static func shareJPEG(from image: NSImage) -> Data? {
        let maxEdge: CGFloat = 400
        let longest = max(image.size.width, image.size.height)
        guard longest > 0 else { return nil }
        let source: NSImage
        if longest > maxEdge {
            let scale = maxEdge / longest
            source = image.preparingThumbnail(of: CGSize(
                width: (image.size.width * scale).rounded(),
                height: (image.size.height * scale).rounded())) ?? image
        } else {
            source = image
        }
        return source.jpegData(compressionQuality: 0.72)
    }

    static func accentHex(from image: NSImage) -> String {
        guard let sample = image.preparingThumbnail(of: CGSize(width: 16, height: 16)),
              let cg = sample.cgImage else { return "#3D7EFF" }
        let w = cg.width, h = cg.height
        guard w > 0, h > 0 else { return "#3D7EFF" }
        var data = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(
            data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return "#3D7EFF" }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var r = 0, g = 0, b = 0, n = 0
        for i in stride(from: 0, to: data.count, by: 4) {
            r += Int(data[i]); g += Int(data[i + 1]); b += Int(data[i + 2]); n += 1
        }
        guard n > 0 else { return "#3D7EFF" }
        return String(format: "#%02X%02X%02X", min(r / n, 255), min(g / n, 255), min(b / n, 255))
    }
}

/// The iPhone dims the screen while a share link is prepared; the Mac's share
/// menu appears next to the pointer, so this only stops double shares.
@MainActor
enum SharePrepHUD {
    private(set) static var isVisible = false

    static func show() { isVisible = true }
    static func hide() { isVisible = false }
}

/// The Mac share menu (Messages, Mail, AirDrop, Notes, copy link…).
enum MacSharePicker {
    @MainActor
    static func show(items: [Any]) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow,
              let view = window.contentView else { return }
        let picker = NSSharingServicePicker(items: items)
        let pointer = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let anchor = view.bounds.contains(pointer)
            ? NSRect(x: pointer.x, y: pointer.y, width: 1, height: 1)
            : NSRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        picker.show(relativeTo: anchor, of: view, preferredEdge: .minY)
    }
}
#endif
