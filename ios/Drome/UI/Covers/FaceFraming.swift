import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import Vision
import CoreML

/// Frames an artist's photograph on the face instead of on the middle of the picture.
///
/// Press shots are composed for a square, with the face high — often in the top fifth, and
/// sometimes cropped through the forehead. Centred in a header that runs up under the clock
/// and the floating buttons, that face ends up behind them, or cut by the top of the screen.
/// Knowing where the face is lets the header zoom in on it until it sits in the open part of
/// the header — the photo always fills the frame with its own pixels, nothing stretched or
/// blurred in above it.
enum FaceFraming {
    /// What Vision found in one photo.
    final class Analysis: Sendable {
        /// All the faces together — a band is framed as a group — normalised, with a top-left
        /// origin. Nil when there is no face to frame on (a logo, a drawing, an album cover).
        let face: CGRect?
        /// Whether the top of the photo — what the clock sits on — is bright enough to lose it.
        let topIsBright: Bool

        init(face: CGRect?, topIsBright: Bool = false) {
            self.face = face
            self.topIsBright = topIsBright
        }
    }

    /// Where the face should land, in points from the top of the frame.
    struct Target: Equatable {
        let faceCenterY: CGFloat
    }

    /// Faces smaller than this share of the biggest one are people in the background.
    private static let minFaceShare: CGFloat = 0.35
    /// How far a photo may be enlarged to bring a high face down: past this a press shot,
    /// often a thousand pixels wide, turns soft on a phone.
    private static let maxZoom: CGFloat = 1.7
    /// A face enlarged past this share of the frame's height is no longer a portrait.
    private static let maxFaceShare: CGFloat = 0.5
    /// The band under the status bar, as a share of the photo, and the average luminance
    /// above which white text on it stops reading — a sky, a white studio wall.
    private static let clockShare: CGFloat = 0.12
    private static let brightLuminance: CGFloat = 0.62

    private static let cache: NSCache<NSString, Analysis> = {
        let cache = NSCache<NSString, Analysis>()
        cache.countLimit = 64
        return cache
    }()

    static func cached(_ key: String) -> Analysis? {
        cache.object(forKey: key as NSString)
    }

    /// For a picture that took the place of the one first analysed under `key`.
    static func remember(_ analysis: Analysis, for key: String) {
        cache.setObject(analysis, forKey: key as NSString)
    }

    /// Whether the photo crops the head: less than half a face of room above the face, so
    /// the hair runs off the top. No zoom brings such a face down — there is nothing above it.
    static func cutsTheHead(_ face: CGRect?) -> Bool {
        guard let face else { return false }
        return face.minY < face.height / 2
    }

    /// Analyses once per image key; Vision runs off the main thread.
    static func analyse(_ image: UIImage, key: String) async -> Analysis {
        if let hit = cached(key) { return hit }
        let analysis = await VisionQueue.run(onScreen: true) { detect(in: image) }
        cache.setObject(analysis, forKey: key as NSString)
        return analysis
    }

    private static func detect(in image: UIImage) -> Analysis {
        guard let cg = upright(image) else { return Analysis(face: nil) }
        let band = cg.cropping(to: CGRect(x: 0, y: 0, width: cg.width,
                                          height: max(1, Int(CGFloat(cg.height) * clockShare))))
        return Analysis(face: faces(in: cg),
                        topIsBright: band.map(luminance).map { $0 > brightLuminance } ?? false)
    }

    /// Average luminance of a picture, 0 to 1: drawn into a single pixel, which averages it.
    static func luminance(of cg: CGImage) -> CGFloat {
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
        context.interpolationQuality = .medium
        context.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (0.2126 * CGFloat(pixel[0]) + 0.7152 * CGFloat(pixel[1]) + 0.0722 * CGFloat(pixel[2])) / 255
    }

    /// In the simulator, face detection on Vision's default device quietly finds no
    /// faces at all; on the CPU it finds them. (Devices are unaffected.)
    static func onSimulatorCPU(_ request: VNRequest) {
        #if targetEnvironment(simulator)
        let cpu = MLComputeDevice.allComputeDevices.first {
            if case .cpu = $0 { return true }
            return false
        }
        if let cpu { request.setComputeDevice(cpu, for: .main) }
        #endif
    }

    /// All the faces in an upright picture together, normalised with a top-left origin;
    /// people far smaller than the biggest face are left out as background.
    static func faces(in cg: CGImage) -> CGRect? {
        let request = VNDetectFaceRectanglesRequest()
        onSimulatorCPU(request)
        do {
            try VNImageRequestHandler(cgImage: cg, orientation: .up).perform([request])
        } catch {
            return nil
        }
        let boxes = (request.results ?? []).map(\.boundingBox)
        let biggest = boxes.map(\.height).max() ?? 0
        let faces = boxes.filter { $0.height >= biggest * minFaceShare }
        guard let first = faces.first else { return nil }
        let union = faces.dropFirst().reduce(first) { $0.union($1) }
        // Vision measures from the bottom-left.
        return CGRect(x: union.minX, y: 1 - union.maxY, width: union.width, height: union.height)
    }

    /// The pixels as the photo is displayed. A JPEG carrying an EXIF rotation stores them
    /// sideways; read raw, the face and the "top" strip would come from the wrong axis.
    static func upright(_ image: UIImage) -> CGImage? {
        #if os(macOS)
        // AppKit applies the EXIF rotation when it decodes the file.
        return image.cgImage
        #else
        guard image.imageOrientation != .up else { return image.cgImage }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        return UIGraphicsImageRenderer(size: image.size, format: format)
            .image { _ in image.draw(at: .zero) }
            .cgImage
        #endif
    }

    /// Size and top-left position of a photo of `imageSize` filling `box`: centred when there
    /// is no face; otherwise enlarged until the face centre comes down to `target` — within
    /// `maxZoom`, and short of the face filling the frame — and moved to put it there, as far
    /// as the photo still covers every edge.
    static func placement(imageSize: CGSize, in box: CGSize, face: CGRect?,
                          target: Target) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return CGRect(origin: .zero, size: box) }
        let cover = max(box.width / imageSize.width, box.height / imageSize.height)
        let covered = CGSize(width: imageSize.width * cover, height: imageSize.height * cover)
        guard let face, face.midY > 0, face.height > 0 else {
            return CGRect(origin: CGPoint(x: (box.width - covered.width) / 2,
                                          y: (box.height - covered.height) / 2), size: covered)
        }
        // With the photo's top at the frame's top, the face centre sits at midY × height:
        // the zoom that makes that the target, unless the face would grow too big first.
        let wanted = target.faceCenterY / (face.midY * covered.height)
        let faceRoom = maxFaceShare * box.height / (face.height * covered.height)
        let zoom = max(1, min(wanted, maxZoom, faceRoom))
        let size = CGSize(width: covered.width * zoom, height: covered.height * zoom)
        let x = min(0, max(box.width - size.width, box.width / 2 - face.midX * size.width))
        let y = min(0, max(box.height - size.height, target.faceCenterY - face.midY * size.height))
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }
}

/// Where Vision runs. Its `perform` holds the thread until the answer comes
/// back from the Neural Engine, which on a busy or throttled phone takes
/// seconds. Swift's shared threads number only as many as the phone has cores,
/// so a shelf of covers read at once could hold all of them and stall every
/// other `await` in the app (a TestFlight build 26 crash report caught all six
/// stuck in Vision). These queues take one picture at a time each instead.
enum VisionQueue {
    /// Covers and the Vibe Tuner's photos.
    private static let covers = DispatchQueue(label: "drome.vision.covers", qos: .utility)
    /// A photo already on screen, such as an artist page's header.
    private static let onScreen = DispatchQueue(label: "drome.vision.on-screen", qos: .userInitiated)

    static func run<T: Sendable>(onScreen: Bool = false, _ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            (onScreen ? Self.onScreen : covers).async {
                continuation.resume(returning: work())
            }
        }
    }
}

/// A photo filling its frame, framed — and if need be enlarged — on the face.
struct FaceFramedPhoto: View {
    let image: UIImage
    let analysis: FaceFraming.Analysis
    let target: FaceFraming.Target

    var body: some View {
        GeometryReader { geo in
            let place = FaceFraming.placement(imageSize: image.size, in: geo.size,
                                              face: analysis.face, target: target)
            Image(uiImage: image)
                .resizable()
                .frame(width: place.width, height: place.height)
                .offset(x: place.minX, y: place.minY)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
    }
}

/// Full-bleed artist header art: Vision frames on the face so heads sit in the
/// open band below the Dynamic Island / nav, instead of being cropped by them.
struct ArtistHeroArt: View {
    let url: URL?
    /// Points already under the status bar / island that the hero bleeds into.
    let topInset: CGFloat
    /// The page doesn't know its art yet: plain grey, not the "no photo" mark.
    var waiting: Bool = false

    @State private var image: UIImage?
    @State private var analysis: FaceFraming.Analysis?
    @State private var loadedKey: String?

    var body: some View {
        GeometryReader { geo in
            let box = geo.size
            // Keep the face in the upper open third of the visible hero (below chrome).
            let openHeight = max(1, box.height - topInset)
            let targetY = topInset + openHeight * 0.36
            ZStack {
                Rectangle()
                    .fill(Color(white: 0.16))
                if let image, let analysis, analysis.face != nil {
                    FaceFramedPhoto(
                        image: image,
                        analysis: analysis,
                        target: .init(faceCenterY: targetY))
                } else if let image {
                    // No face yet / logo art: mild top bias so foreheads stay in frame.
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: box.width, height: box.height * 1.22)
                        .offset(y: box.height * 0.1)
                        .frame(width: box.width, height: box.height, alignment: .center)
                } else if url == nil, !waiting {
                    Image(systemName: "person.crop.rectangle")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: box.width, height: box.height)
            .clipped()
        }
        .task(id: url?.absoluteString) {
            await load()
        }
    }

    private func load() async {
        guard let url else {
            image = nil
            analysis = nil
            loadedKey = nil
            return
        }
        let key = url.absoluteString
        if loadedKey == key, image != nil { return }

        if let preview = ImageLoader.shared.previewImage(for: url) {
            image = preview
            if analysis == nil, let cached = FaceFraming.cached(key) {
                analysis = cached
            }
        }

        guard let loaded = await ImageLoader.shared.image(for: url) else { return }
        guard !Task.isCancelled else { return }
        image = loaded
        loadedKey = key
        analysis = await FaceFraming.analyse(loaded, key: key)
    }
}
