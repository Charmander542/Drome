#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Shared image cache for cover art and artwork to avoid repeated downloads during rapid scrolls.
/// Uses NSCache for automatic memory management and LRU eviction.
actor ImageCache {
    private static let shared = ImageCache()

    /// URL-keyed image cache with automatic memory pressure relief.
    /// Maintains ~24-32 images at typical sizes (44x44 to 300x300pt).
    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 64
        cache.totalCostLimit = 128 * 1024 * 1024  // 128 MB
        return cache
    }()

    /// Retrieve cached image for URL.
    static func image(for url: URL) async -> UIImage? {
        await shared.cachedImage(for: url)
    }

    /// Store image in cache.
    static func cache(_ image: UIImage, for url: URL) async {
        await shared.cacheImage(image, for: url)
    }

    /// Clear all cached images (called on memory pressure).
    static func clear() async {
        await shared.clearCache()
    }

    // MARK: - Private

    private func cachedImage(for url: URL) -> UIImage? {
        cache.object(forKey: url.absoluteString as NSString)
    }

    private func cacheImage(_ image: UIImage, for url: URL) {
        // Estimate size for cost tracking: image data + overhead
        let estimatedCost = Int(image.cgImage?.bytesPerRow ?? 0) * Int(image.size.height)
        cache.setObject(image, forKey: url.absoluteString as NSString, cost: max(1, estimatedCost))
    }

    private func clearCache() {
        cache.removeAllObjects()
    }
}
