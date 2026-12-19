import CryptoKit
import Foundation
import ImageIO
import UIKit

/// Two-tier (NSCache memory + bounded disk LRU) thumbnail & preview cache.
public final class ImageThumbnailCache: @unchecked Sendable {
    public static let shared = ImageThumbnailCache()

    private let memoryCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 400
        cache.totalCostLimit = 96 * 1024 * 1024 // 96 MB
        return cache
    }()

    private let diskQueue = DispatchQueue(label: "com.lumixfast.thumbnailcache.disk", qos: .utility)
    private let cacheDir: URL
    private let maxDiskBytes: Int64 = 180 * 1024 * 1024 // 180 MB

    private init() {
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let dir = caches.appendingPathComponent("LumixFastThumbCache", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        self.cacheDir = dir
        trimDiskCacheAsync()
    }

    /// Instant, zero-disk-I/O memory-only lookup safe to call on `@MainActor` during scrolling.
    public func memoryImage(forKey key: String) -> UIImage? {
        memoryCache.object(forKey: key as NSString)
    }

    /// Background-safe disk cache lookup (never blocks MainActor).
    public func cachedImageAsync(forKey key: String) async -> UIImage? {
        if let img = memoryCache.object(forKey: key as NSString) {
            return img
        }
        return await Task.detached(priority: .userInitiated) { [weak self] () -> UIImage? in
            guard let self else { return nil }
            let fileURL = self.diskURL(forKey: key)
            guard let data = try? Data(contentsOf: fileURL),
                  let image = Self.decodeImage(from: data, maxPixelSize: nil) else {
                return nil
            }
            self.diskQueue.async {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
            }
            let cost = self.estimatedMemoryCost(image)
            self.memoryCache.setObject(image, forKey: key as NSString, cost: cost)
            return image
        }.value
    }

    public func cachedImage(forKey key: String) -> UIImage? {
        if let img = memoryCache.object(forKey: key as NSString) {
            return img
        }
        let fileURL = diskURL(forKey: key)
        guard let data = try? Data(contentsOf: fileURL),
              let image = UIImage(data: data) else {
            return nil
        }
        // Touch modification date for LRU eviction
        diskQueue.async {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
        }
        let cost = estimatedMemoryCost(image)
        memoryCache.setObject(image, forKey: key as NSString, cost: cost)
        return image
    }

    public func store(data: Data, image: UIImage? = nil, forKey key: String) -> UIImage? {
        let decoded = image ?? UIImage(data: data)
        guard let decoded else { return nil }
        let cost = estimatedMemoryCost(decoded)
        memoryCache.setObject(decoded, forKey: key as NSString, cost: cost)

        let fileURL = diskURL(forKey: key)
        diskQueue.async { [weak self] in
            try? data.write(to: fileURL, options: .atomic)
            self?.trimDiskCacheIfNeeded()
        }
        return decoded
    }

    public func clearAll() {
        memoryCache.removeAllObjects()
        diskQueue.async { [cacheDir] in
            let fm = FileManager.default
            if let files = try? fm.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil) {
                for f in files {
                    try? fm.removeItem(at: f)
                }
            }
        }
    }

    /// Extracts an EXIF-embedded or downsampled thumbnail directly from a local file URL (RW2 or JPG)
    /// without decoding the full multi-megapixel bitmap into memory.
    /// IMPORTANT: Never sets `kCGImageSourceCreateThumbnailFromImageAlways = true` so RW2 files read
    /// their embedded JPEG preview instantaneously with zero full-RAW demosaic memory spike.
    public static func extractThumbnailData(fromFileURL url: URL, maxPixelSize: Int) -> Data? {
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
                kCGImageSourceShouldCacheImmediately: false
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
                return nil
            }
            let uiImage = UIImage(cgImage: cgImage)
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

    private func diskURL(forKey key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return cacheDir.appendingPathComponent(hex + ".jpg")
    }

    private func estimatedMemoryCost(_ image: UIImage) -> Int {
        guard let cg = image.cgImage else { return 64 * 1024 }
        return cg.bytesPerRow * cg.height
    }

    private func trimDiskCacheAsync() {
        diskQueue.async { [weak self] in
            self?.trimDiskCacheIfNeeded()
        }
    }

    private func trimDiskCacheIfNeeded() {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let urls = try? fm.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: keys) else {
            return
        }
        var totalSize: Int64 = 0
        var records: [(url: URL, date: Date, size: Int64)] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            let size = Int64(values.fileSize ?? 0)
            let date = values.contentModificationDate ?? .distantPast
            totalSize += size
            records.append((url, date, size))
        }
        guard totalSize > maxDiskBytes else { return }
        records.sort { $0.date < $1.date }
        let targetBytes = Int64(Double(maxDiskBytes) * 0.75)
        for rec in records {
            if totalSize <= targetBytes { break }
            try? fm.removeItem(at: rec.url)
            totalSize -= rec.size
        }
    }
}
