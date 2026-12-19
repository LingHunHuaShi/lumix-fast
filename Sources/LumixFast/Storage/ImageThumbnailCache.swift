import Foundation
import ImageIO
import UIKit

/// Pure in-memory (RAM-only) thumbnail & preview cache.
/// Never persists thumbnails or previews to local iPhone storage — zero disk footprint.
public final class ImageThumbnailCache: @unchecked Sendable {
    public static let shared = ImageThumbnailCache()

    private let memoryCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 240
        cache.totalCostLimit = 64 * 1024 * 1024 // 64 MB volatile RAM cap
        return cache
    }()

    private init() {
        // One-time cleanup of any legacy disk cache folder from earlier builds
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
                let legacyDir = caches.appendingPathComponent("LumixFastThumbCache", isDirectory: true)
                if fm.fileExists(atPath: legacyDir.path) {
                    try? fm.removeItem(at: legacyDir)
                }
            }
        }
    }

    /// Instant RAM-only lookup safe to call on `@MainActor`.
    public func memoryImage(forKey key: String) -> UIImage? {
        memoryCache.object(forKey: key as NSString)
    }

    /// Stores a decoded image in volatile RAM only (never writes to disk).
    @discardableResult
    public func store(image: UIImage, forKey key: String) -> UIImage {
        let cost = estimatedMemoryCost(image)
        memoryCache.setObject(image, forKey: key as NSString, cost: cost)
        return image
    }

    public func clearAll() {
        memoryCache.removeAllObjects()
    }

    /// Extracts an EXIF-embedded or downsampled `UIImage` directly from a local file URL (RW2 or JPG)
    /// without re-encoding to JPEG Data and without decoding the full multi-megapixel bitmap into memory.
    /// IMPORTANT: Never sets `kCGImageSourceCreateThumbnailFromImageAlways = true` so RW2 files read
    /// their embedded JPEG preview instantaneously (~15-30ms) with zero full-RAW demosaic memory spike.
    public static func extractThumbnailImage(fromFileURL url: URL, maxPixelSize: Int) -> UIImage? {
        autoreleasepool {
            let sourceOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: false
            ]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
                return nil
            }
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
                return nil
            }
            return UIImage(cgImage: cgImage)
        }
    }

    public static func extractThumbnailData(fromFileURL url: URL, maxPixelSize: Int) -> Data? {
        autoreleasepool {
            guard let uiImage = extractThumbnailImage(fromFileURL: url, maxPixelSize: maxPixelSize) else {
                return nil
            }
            return uiImage.jpegData(compressionQuality: 0.85)
        }
    }

    /// Downsamples in-memory image data safely to a target pixel bound.
    public static func decodeImage(from data: Data, maxPixelSize: Int? = nil) -> UIImage? {
        guard let maxPixelSize else {
            return UIImage(data: data)
        }
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
            return UIImage(data: data)
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
            return UIImage(cgImage: cgImage)
        }
        return UIImage(data: data)
    }

    private func estimatedMemoryCost(_ image: UIImage) -> Int {
        guard let cg = image.cgImage else { return 64 * 1024 }
        return cg.bytesPerRow * cg.height
    }
}
