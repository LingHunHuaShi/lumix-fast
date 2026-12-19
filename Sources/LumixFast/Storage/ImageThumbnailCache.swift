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

    /// Ultra-fast Tier 1 list thumbnail extractor for USB external storage files (JPG / RW2).
    /// For JPG files, reads ONLY the first 64 KB over USB to extract the embedded EXIF thumbnail (~160x120)
    /// in ~2-5ms without touching the remaining 10-30 MB over USB; falls back to full URL if absent.
    public static func extractFastListThumbnail(
        fromFileURL url: URL,
        maxPixelSize: Int
    ) -> (image: UIImage, methodTag: String)? {
        autoreleasepool {
            let ext = url.pathExtension.uppercased()
            if ext == "JPG" || ext == "JPEG" {
                if let handle = try? FileHandle(forReadingFrom: url) {
                    defer { try? handle.close() }
                    if let headerData = try? handle.read(upToCount: 65536), !headerData.isEmpty,
                       let src = CGImageSourceCreateWithData(headerData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) {
                        // Only ask for already-embedded EXIF thumbnail (never try to decode truncated main image!)
                        let exifOnlyOptions: [CFString: Any] = [
                            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
                            kCGImageSourceCreateThumbnailWithTransform: true,
                            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                            kCGImageSourceShouldCacheImmediately: true
                        ]
                        if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, exifOnlyOptions as CFDictionary) {
                            return (UIImage(cgImage: cg), "exif64k")
                        }
                    }
                }
            }
            if let img = extractThumbnailImage(fromFileURL: url, maxPixelSize: maxPixelSize, allowFullDecodeForJPEG: false) {
                return (img, "io")
            }
            return nil
        }
    }

    public static func extractFastListThumbnailImage(fromFileURL url: URL, maxPixelSize: Int) -> UIImage? {
        extractFastListThumbnail(fromFileURL: url, maxPixelSize: maxPixelSize)?.image
    }

    /// Tier 2 full-screen preview extractor for local/USB file URLs (RAW+JPG, pure RAW, or pure JPG).
    /// 1) Prefers S5M2 `.RW2`'s embedded 1920x1280 JPEG preview (~15-40ms, zero RAW demosaic!),
    ///    verifying pixel size >= 400px so it never accidentally returns a blurry 160x120 EXIF thumb.
    /// 2) Falls back to hardware-downsampled `.JPG` at `maxPixelSize` (~1440px),
    ///    or full RAW downsample if pure RAW lacked a large embedded preview.
    public static func extractCrispPreview(
        rawURL: URL?,
        jpgURL: URL?,
        maxPixelSize: Int
    ) -> (image: UIImage, methodTag: String)? {
        if let rawURL,
           let img = extractThumbnailImage(fromFileURL: rawURL, maxPixelSize: maxPixelSize, allowFullDecodeForJPEG: false) {
            let maxDim = max(img.cgImage?.width ?? Int(img.size.width), img.cgImage?.height ?? Int(img.size.height))
            if maxDim >= 400 {
                return (img, "rw2-embed")
            }
        }
        if let jpgURL,
           let img = extractThumbnailImage(fromFileURL: jpgURL, maxPixelSize: maxPixelSize, allowFullDecodeForJPEG: true) {
            return (img, "jpg-ds")
        }
        if let rawURL,
           let img = extractThumbnailImage(fromFileURL: rawURL, maxPixelSize: maxPixelSize, forceFromFullImage: true) {
            return (img, "raw-ds")
        }
        return nil
    }

    /// Extracts an EXIF-embedded or downsampled `UIImage` directly from a local file URL (RW2 or JPG)
    /// without re-encoding to JPEG Data and without decoding the full multi-megapixel bitmap into memory.
    /// IMPORTANT: For RAW (.RW2) files, NEVER sets `kCGImageSourceCreateThumbnailFromImageAlways = true`
    /// unless explicitly forced, so RW2 reads its embedded 1920x1280 JPEG preview instantaneously (~15-30ms).
    public static func extractThumbnailImage(
        fromFileURL url: URL,
        maxPixelSize: Int,
        allowFullDecodeForJPEG: Bool = false,
        forceFromFullImage: Bool = false
    ) -> UIImage? {
        autoreleasepool {
            let sourceOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: false
            ]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
                return nil
            }
            let ext = url.pathExtension.uppercased()
            let isJPEG = (ext == "JPG" || ext == "JPEG")
            var thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: true
            ]
            if forceFromFullImage || (allowFullDecodeForJPEG && isJPEG) {
                thumbOptions[kCGImageSourceCreateThumbnailFromImageAlways] = true
            } else {
                thumbOptions[kCGImageSourceCreateThumbnailFromImageIfAbsent] = true
            }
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
        // Use `Always: true` on already-fetched small JPEG buffers (e.g. Wi-Fi `DL*.JPG` 1600x1066)
        // so ImageIO never mistakenly returns a tiny 160x120 EXIF thumbnail instead of the 1440px preview!
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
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
