import CryptoKit
import Foundation
import ImageIO
import UIKit

/// Two-level (RAM + configurable Disk LRU) thumbnail cache & deterministic EXIF/HTTP orientation decoder.
/// - Tier 1 list thumbnails (`<= 360px`, crisp upright JPEG) are cached in RAM AND persisted in a
///   user-configurable Disk LRU cache (`Caches/LumixFastThumbCache`, default 100 MB, 0 = disabled)
///   for instant 0-1ms gallery rendering across sessions.
/// - Tier 2 full-screen previews (`1440px`) are cached ONLY in volatile RAM — NEVER written to disk.
public final class ImageThumbnailCache: @unchecked Sendable {
    public static let shared = ImageThumbnailCache()

    private static let diskLimitDefaultsKey = "LumixFast.ThumbDiskCacheLimitMB"
    public static let defaultDiskLimitMB: Int = 100
    public static let presetDiskLimitsMB: [Int] = [0, 50, 100, 200, 500]

    /// Isolated RAM caches so swiping through 1440px previews NEVER evicts 360px grid thumbnails!
    private let thumbMemoryCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 500
        cache.totalCostLimit = 56 * 1024 * 1024 // 56 MB strictly for Tier 1 grid thumbs
        return cache
    }()

    private let previewMemoryCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 18
        cache.totalCostLimit = 96 * 1024 * 1024 // 96 MB strictly for Tier 2 full-screen previews
        return cache
    }()

    /// Concurrent high-priority read queue so visible cell disk hits NEVER stall behind JPEG writes or LRU pruning!
    private let diskReadQueue = DispatchQueue(
        label: "com.lumixfast.thumb.diskread",
        qos: .userInitiated,
        attributes: .concurrent
    )
    /// Low-priority serial write/prune queue strictly for background disk persistence & eviction.
    private let diskWriteQueue = DispatchQueue(label: "com.lumixfast.thumb.diskwrite", qos: .background)
    private let stateLock = NSLock()
    private let diskDirectoryURL: URL
    private var _diskLimitMB: Int
    private var writesSinceLastPrune = 0
    private var memoryWarningObserver: (any NSObjectProtocol)?

    public var diskLimitMB: Int {
        stateLock.withLock { _diskLimitMB }
    }

    private init() {
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = caches.appendingPathComponent("LumixFastThumbCache", isDirectory: true)
        self.diskDirectoryURL = dir

        if UserDefaults.standard.object(forKey: Self.diskLimitDefaultsKey) != nil {
            self._diskLimitMB = max(0, UserDefaults.standard.integer(forKey: Self.diskLimitDefaultsKey))
        } else {
            self._diskLimitMB = Self.defaultDiskLimitMB
        }

        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableDir = dir
        try? mutableDir.setResourceValues(resourceValues)

        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.evictPreviewMemoryCache()
        }

        // Trim any overflow on launch if user lowered limit previously
        diskWriteQueue.async { [weak self] in
            self?.pruneDiskCacheIfNeeded()
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    // MARK: - RAM Cache

    private func ramCache(forKey key: String) -> NSCache<NSString, UIImage> {
        key.hasPrefix("lrg-") ? previewMemoryCache : thumbMemoryCache
    }

    /// Instant RAM-only lookup safe to call synchronously on `@MainActor`.
    public func memoryImage(forKey key: String) -> UIImage? {
        ramCache(forKey: key).object(forKey: key as NSString)
    }

    /// Evicts volatile Tier 2 full-screen preview bitmaps while preserving small list thumbnails.
    public func evictPreviewMemoryCache() {
        previewMemoryCache.removeAllObjects()
    }

    /// Stores a decoded image in volatile RAM only (Tier 2 previews automatically go to `previewMemoryCache`).
    @discardableResult
    public func store(image: UIImage, forKey key: String) -> UIImage {
        let cost = estimatedMemoryCost(image)
        ramCache(forKey: key).setObject(image, forKey: key as NSString, cost: cost)
        return image
    }

    // MARK: - Configurable Disk LRU Cache (Strictly Tier 1 Small List Thumbnails)

    /// Updates the disk cache cap in MB (`0` disables disk caching and wipes existing disk files).
    public func setDiskLimitMB(_ megabytes: Int) {
        let clamped = max(0, min(4096, megabytes))
        stateLock.withLock {
            _diskLimitMB = clamped
        }
        UserDefaults.standard.set(clamped, forKey: Self.diskLimitDefaultsKey)
        diskWriteQueue.async { [weak self] in
            guard let self else { return }
            if clamped == 0 {
                self.removeAllDiskFilesLocked()
            } else {
                self.pruneDiskCacheIfNeeded(force: true)
            }
        }
    }

    /// Stores a Tier 1 list thumbnail in RAM and asynchronously persists a small upright JPEG
    /// (`<= 360px`) to the Disk LRU cache keyed by cross-link `dedupKey`.
    public func storeListThumbnail(image: UIImage, memoryKey: String, dedupKey: String) {
        store(image: image, forKey: memoryKey)
        guard diskLimitMB > 0 else { return }

        let fileURL = diskFileURL(forDedupKey: dedupKey)
        diskWriteQueue.async { [weak self] in
            guard let self, self.diskLimitMB > 0 else { return }
            autoreleasepool {
                let compact = Self.ensureCompactUprightThumbnail(image, maxPixelSize: ThumbnailTier.listMaxPixelSize)
                guard let jpeg = compact.jpegData(compressionQuality: 0.82), !jpeg.isEmpty else { return }
                let fm = FileManager.default
                if !fm.fileExists(atPath: self.diskDirectoryURL.path) {
                    try? fm.createDirectory(at: self.diskDirectoryURL, withIntermediateDirectories: true)
                }
                try? jpeg.write(to: fileURL, options: [.atomic])
                self.writesSinceLastPrune += 1
                if self.writesSinceLastPrune >= 30 {
                    self.writesSinceLastPrune = 0
                    self.pruneDiskCacheIfNeeded(force: true)
                }
            }
        }
    }

    /// Fast asynchronous lookup for a cached small list thumbnail on disk (~1ms, zero camera I/O).
    /// Runs on concurrent `.userInitiated` read queue (never blocked by writes/pruning) and eagerly
    /// decodes pixels off the main thread for 120Hz scrolling fluidity.
    public func loadDiskListThumbnail(forDedupKey dedupKey: String, memoryKey: String) async -> UIImage? {
        if let ram = memoryImage(forKey: memoryKey) {
            return ram
        }
        guard diskLimitMB > 0 else { return nil }
        let fileURL = diskFileURL(forDedupKey: dedupKey)

        return await withCheckedContinuation { continuation in
            diskReadQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                let decoded: UIImage? = autoreleasepool {
                    guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else {
                        return nil
                    }
                    // Eagerly decode off the main thread so assigning UIImageView.image has zero jank
                    let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
                    if let src = CGImageSourceCreateWithData(data as CFData, srcOpts as CFDictionary) {
                        let decodeOpts: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
                        if let cg = CGImageSourceCreateImageAtIndex(src, 0, decodeOpts as CFDictionary) {
                            return UIImage(cgImage: cg)
                        }
                    }
                    return UIImage(data: data)
                }
                guard let img = decoded else {
                    continuation.resume(returning: nil)
                    return
                }
                self.store(image: img, forKey: memoryKey)

                // Lazily refresh LRU mtime in background only if older than 10 minutes to cut flash metadata writes
                let modDate = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let modDate {
                    if Date().timeIntervalSince(modDate) > 600 {
                        self.diskWriteQueue.async {
                            try? FileManager.default.setAttributes(
                                [.modificationDate: Date()],
                                ofItemAtPath: fileURL.path
                            )
                        }
                    }
                } else {
                    self.diskWriteQueue.async {
                        try? FileManager.default.setAttributes(
                            [.modificationDate: Date()],
                            ofItemAtPath: fileURL.path
                        )
                    }
                }
                continuation.resume(returning: img)
            }
        }
    }

    /// Returns total disk cache bytes currently occupied on disk.
    public func currentDiskUsageBytes() async -> Int64 {
        await withCheckedContinuation { continuation in
            diskWriteQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: 0)
                    return
                }
                continuation.resume(returning: self.calculateDiskUsageBytesLocked())
            }
        }
    }

    /// Clears BOTH volatile RAM caches and all persisted disk thumbnails.
    public func clearAll() {
        thumbMemoryCache.removeAllObjects()
        previewMemoryCache.removeAllObjects()
        diskWriteQueue.async { [weak self] in
            self?.removeAllDiskFilesLocked()
        }
    }

    private func diskFileURL(forDedupKey dedupKey: String) -> URL {
        let versionedKey = "v2-\(ThumbnailTier.listMaxPixelSize)|\(dedupKey)"
        let digest = SHA256.hash(data: Data(versionedKey.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return diskDirectoryURL.appendingPathComponent("\(hex).jpg")
    }

    private func removeAllDiskFilesLocked() {
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: diskDirectoryURL, includingPropertiesForKeys: nil) {
            for url in files {
                try? fm.removeItem(at: url)
            }
        }
    }

    private func calculateDiskUsageBytesLocked() -> Int64 {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: diskDirectoryURL,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for url in urls {
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    private func pruneDiskCacheIfNeeded(force: Bool = false) {
        let limitMB = diskLimitMB
        if limitMB <= 0 {
            removeAllDiskFilesLocked()
            return
        }
        let limitBytes = Int64(limitMB) * 1024 * 1024
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: diskDirectoryURL,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        struct Entry {
            let url: URL
            let size: Int64
            let modified: Date
        }

        var entries: [Entry] = []
        var totalBytes: Int64 = 0
        for url in urls {
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(vals?.fileSize ?? 0)
            let mod = vals?.contentModificationDate ?? .distantPast
            entries.append(Entry(url: url, size: size, modified: mod))
            totalBytes += size
        }

        guard totalBytes > limitBytes else { return }
        // Evict oldest-accessed entries down to 85% of the configured cap
        let targetBytes = Int64(Double(limitBytes) * 0.85)
        entries.sort { $0.modified < $1.modified }
        for entry in entries {
            if totalBytes <= targetBytes { break }
            try? fm.removeItem(at: entry.url)
            totalBytes -= entry.size
        }
        if force {
            DebugLogger.shared.info(
                "Cache",
                "缩略图磁盘缓存已清理至 \(String(format: "%.1f", Double(totalBytes) / (1024 * 1024))) MB / 上限 \(limitMB) MB"
            )
        }
    }

    // MARK: - Deterministic EXIF Orientation & Fast USB/Wi-Fi Decoders

    /// Fast Tier 1 list thumbnail extractor for USB external storage files (JPG / RW2).
    /// - For JPG files: when `maxPixelSize > 240`, prefers ImageIO DCT downsampling (`jpg-ds`) for true
    ///   360px crispness and falls back to the 64 KB embedded EXIF thumbnail (`exif64k`). When `<= 240`,
    ///   reads only the first 64 KB and explicitly applies IFD0's EXIF Orientation so portrait shots are upright.
    /// - For Panasonic `.RW2` files: parses IFD0 Tag `0x002E` (`JpgFromRaw`) from the first 16 KB, seeks directly
    ///   to the embedded JPEG, and downsamples to `maxPixelSize` (skipping RawCamera completely).
    public static func extractFastListThumbnail(
        fromFileURL url: URL,
        maxPixelSize: Int
    ) -> (image: UIImage, methodTag: String, exifOrientation: Int)? {
        autoreleasepool {
            let ext = url.pathExtension.uppercased()
            if ext == "JPG" || ext == "JPEG" {
                if maxPixelSize > 240,
                   let (img, orient) = extractThumbnailWithOrientation(
                       fromFileURL: url,
                       maxPixelSize: maxPixelSize,
                       allowFullDecodeForJPEG: true,
                       bakeOrientation: true
                   ) {
                    return (img, "jpg-ds", orient)
                }
                if let handle = try? FileHandle(forReadingFrom: url) {
                    defer { try? handle.close() }
                    if let headerData = try? handle.read(upToCount: 65536), !headerData.isEmpty,
                       let src = CGImageSourceCreateWithData(headerData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) {
                        // CRITICAL: On Panasonic Lumix JPGs, IFD0 carries Orientation (6/8 for portrait)
                        // while IFD1 (embedded 160x120 thumbnail) omits Orientation — causing Apple ImageIO's
                        // `WithTransform: true` to leave portrait thumbnails sideways!
                        // We disable ImageIO's transform and apply IFD0's orientation deterministically ourselves!
                        let exifOrientation = detectEXIFOrientation(from: src, rawData: headerData)
                        let exifOnlyOptions: [CFString: Any] = [
                            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
                            kCGImageSourceCreateThumbnailWithTransform: false,
                            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                            kCGImageSourceShouldCacheImmediately: true
                        ]
                        if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, exifOnlyOptions as CFDictionary) {
                            let upright = renderUprightImage(cgImage: cg, exifOrientation: exifOrientation)
                            return (upright, "exif64k", exifOrientation)
                        }
                    }
                }
            } else if ext == "RW2" {
                if let rw2Thumb = extractRW2FastListThumbnail(fromFileURL: url, maxPixelSize: maxPixelSize) {
                    return rw2Thumb
                }
            }
            if let (img, orient) = extractThumbnailWithOrientation(
                fromFileURL: url,
                maxPixelSize: maxPixelSize,
                allowFullDecodeForJPEG: false,
                bakeOrientation: true
            ) {
                return (img, "io", orient)
            }
            return nil
        }
    }

    public static func extractFastListThumbnailImage(fromFileURL url: URL, maxPixelSize: Int) -> UIImage? {
        extractFastListThumbnail(fromFileURL: url, maxPixelSize: maxPixelSize)?.image
    }

    /// Tier 2 full-screen preview extractor for local/USB file URLs (RAW+JPG, pure RAW, or pure JPG).
    /// 1) For Panasonic `.RW2`, seeks directly to IFD0 Tag `0x002E` (`JpgFromRaw`, ~500KB-1MB 1920x1280 JPEG)
    ///    and decodes via hardware JPEG decoder (~12-25ms, zero RawCamera overhead, zero CPU rotation copy!).
    /// 2) Falls back to ImageIO embedded preview (`rw2-embed`), hardware-downsampled `.JPG` (`jpg-ds`),
    ///    or full RAW downsample (`raw-ds`) if needed.
    public static func extractCrispPreview(
        rawURL: URL?,
        jpgURL: URL?,
        maxPixelSize: Int
    ) -> (image: UIImage, methodTag: String)? {
        if let rawURL {
            if rawURL.pathExtension.uppercased() == "RW2",
               let direct = extractRW2DirectPreview(fromFileURL: rawURL, maxPixelSize: maxPixelSize) {
                return (direct, "rw2-002e")
            }
            if let (img, _) = extractThumbnailWithOrientation(
                fromFileURL: rawURL,
                maxPixelSize: maxPixelSize,
                allowFullDecodeForJPEG: false,
                bakeOrientation: false
            ) {
                let maxDim = max(img.cgImage?.width ?? Int(img.size.width), img.cgImage?.height ?? Int(img.size.height))
                if maxDim >= 400 {
                    return (img, "rw2-embed")
                }
            }
        }
        if let jpgURL,
           let (img, _) = extractThumbnailWithOrientation(
               fromFileURL: jpgURL,
               maxPixelSize: maxPixelSize,
               allowFullDecodeForJPEG: true,
               bakeOrientation: false
           ) {
            return (img, "jpg-ds")
        }
        if let rawURL,
           let (img, _) = extractThumbnailWithOrientation(
               fromFileURL: rawURL,
               maxPixelSize: maxPixelSize,
               forceFromFullImage: true,
               bakeOrientation: false
           ) {
            return (img, "raw-ds")
        }
        return nil
    }

    /// Extracts an upright EXIF-embedded or downsampled `UIImage` directly from a local file URL (RW2 or JPG).
    public static func extractThumbnailImage(
        fromFileURL url: URL,
        maxPixelSize: Int,
        allowFullDecodeForJPEG: Bool = false,
        forceFromFullImage: Bool = false
    ) -> UIImage? {
        extractThumbnailWithOrientation(
            fromFileURL: url,
            maxPixelSize: maxPixelSize,
            allowFullDecodeForJPEG: allowFullDecodeForJPEG,
            forceFromFullImage: forceFromFullImage,
            bakeOrientation: true
        )?.image
    }

    private static func extractThumbnailWithOrientation(
        fromFileURL url: URL,
        maxPixelSize: Int,
        allowFullDecodeForJPEG: Bool = false,
        forceFromFullImage: Bool = false,
        bakeOrientation: Bool = true
    ) -> (image: UIImage, exifOrientation: Int)? {
        autoreleasepool {
            let sourceOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: false
            ]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
                return nil
            }
            let ext = url.pathExtension.uppercased()
            let isJPEG = (ext == "JPG" || ext == "JPEG")
            let decodeFromFull = forceFromFullImage || (allowFullDecodeForJPEG && isJPEG)
            let exifOrientation = detectEXIFOrientation(from: source, rawData: nil)

            var thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailWithTransform: decodeFromFull,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: true
            ]
            if decodeFromFull {
                thumbOptions[kCGImageSourceCreateThumbnailFromImageAlways] = true
            } else {
                thumbOptions[kCGImageSourceCreateThumbnailFromImageIfAbsent] = true
            }
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
                return nil
            }
            if decodeFromFull {
                return (UIImage(cgImage: cgImage), exifOrientation)
            }
            // When decoding embedded thumbnails (RW2 preview or JPG IFD1), apply IFD0 orientation explicitly
            let upright = applyOrientation(cgImage: cgImage, exifOrientation: exifOrientation, bakePixels: bakeOrientation)
            return (upright, exifOrientation)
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

    /// Downsamples in-memory image data safely to a target pixel bound AND guarantees upright orientation
    /// using EXIF Orientation (ImageIO + binary APP1 fallback) plus optional external fallback orientation
    /// (e.g. HTTP `X-ROTATE` header or `ICCameraFile.orientation`).
    /// Pass `bakeOrientation: false` for Tier 2 volatile RAM previews to avoid a 15-30ms CPU pixel-rotation copy
    /// (UIImageView rotates via GPU using `UIImage.Orientation` at zero cost).
    public static func decodeImage(
        from data: Data,
        maxPixelSize: Int? = nil,
        fallbackEXIFOrientation: Int? = nil,
        bakeOrientation: Bool = true
    ) -> UIImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
            return UIImage(data: data)
        }
        let detected = detectEXIFOrientation(from: source, rawData: data)
        let effectiveOrientation = (detected != 1) ? detected : (fallbackEXIFOrientation ?? 1)

        if let maxPixelSize {
            // Use `Always: true` on already-fetched small JPEG buffers (e.g. Wi-Fi `DL*.JPG` 1600x1066)
            // so ImageIO never mistakenly returns a tiny 160x120 EXIF thumbnail instead of the 1440px preview,
            // and apply orientation explicitly so we never miss or double-rotate!
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: false,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCacheImmediately: true
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
                return applyOrientation(cgImage: cgImage, exifOrientation: effectiveOrientation, bakePixels: bakeOrientation)
            }
        }

        if let cgImage = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) {
            return applyOrientation(cgImage: cgImage, exifOrientation: effectiveOrientation, bakePixels: bakeOrientation)
        }
        return UIImage(data: data)
    }

    // MARK: - Panasonic RW2 Direct Embedded JPEG (Tag 0x002E JpgFromRaw) Fast Extractor

    private struct RW2EmbeddedJPEGInfo {
        let offset: UInt64
        let length: Int
        let exifOrientation: Int
    }

    private static func parseRW2EmbeddedJPEGInfo(headerBytes bytes: [UInt8]) -> RW2EmbeddedJPEGInfo? {
        let count = bytes.count
        guard count >= 16 else { return nil }
        let littleEndian: Bool
        if bytes[0] == 0x49 && bytes[1] == 0x49 {
            littleEndian = true
        } else if bytes[0] == 0x4D && bytes[1] == 0x4D {
            littleEndian = false
        } else {
            return nil
        }

        func readU16(_ offset: Int) -> UInt16 {
            littleEndian
                ? (UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8))
                : ((UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1]))
        }
        func readU32(_ offset: Int) -> UInt32 {
            if littleEndian {
                return UInt32(bytes[offset])
                    | (UInt32(bytes[offset + 1]) << 8)
                    | (UInt32(bytes[offset + 2]) << 16)
                    | (UInt32(bytes[offset + 3]) << 24)
            } else {
                return (UInt32(bytes[offset]) << 24)
                    | (UInt32(bytes[offset + 1]) << 16)
                    | (UInt32(bytes[offset + 2]) << 8)
                    | UInt32(bytes[offset + 3])
            }
        }

        // Panasonic RW2 TIFF magic is strictly 85 (0x0055)
        guard readU16(2) == 85 else { return nil }
        let ifd0Offset = Int(readU32(4))
        guard ifd0Offset >= 8, ifd0Offset + 2 <= count else { return nil }
        let entryCount = Int(readU16(ifd0Offset))
        guard entryCount > 0, entryCount <= 512 else { return nil }

        var orientation = 1
        var jpgOffset: UInt64 = 0
        var jpgLength = 0

        for idx in 0..<entryCount {
            let entryPos = ifd0Offset + 2 + idx * 12
            guard entryPos + 12 <= count else { break }
            let tag = readU16(entryPos)
            if tag == 0x0112 {
                let val = Int(readU16(entryPos + 8))
                if (1...8).contains(val) {
                    orientation = val
                }
            } else if tag == 0x002E { // Panasonic JpgFromRaw
                let type = readU16(entryPos + 2)
                if type == 1 || type == 7 { // BYTE or UNDEFINED
                    let len = Int(readU32(entryPos + 4))
                    let off = UInt64(readU32(entryPos + 8))
                    if len >= 4096, len <= 16 * 1024 * 1024, off >= 16 {
                        jpgOffset = off
                        jpgLength = len
                    }
                }
            }
        }

        guard jpgOffset > 0, jpgLength >= 4096 else { return nil }
        return RW2EmbeddedJPEGInfo(offset: jpgOffset, length: jpgLength, exifOrientation: orientation)
    }

    private static func extractRW2FastListThumbnail(
        fromFileURL url: URL,
        maxPixelSize: Int
    ) -> (image: UIImage, methodTag: String, exifOrientation: Int)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        guard let header = try? handle.read(upToCount: 16384), header.count >= 16,
              let info = parseRW2EmbeddedJPEGInfo(headerBytes: [UInt8](header)) else {
            return nil
        }

        do {
            try handle.seek(toOffset: info.offset)
            let headLen = min(65536, info.length)
            guard let headData = try handle.read(upToCount: headLen),
                  headData.count >= 4,
                  headData[headData.startIndex] == 0xFF,
                  headData[headData.startIndex + 1] == 0xD8 else {
                return nil
            }

            // When requesting a crisp thumbnail (> 240px), read the remaining bytes of the embedded
            // Tag 0x002E JPEG (~500-900 KB) and hardware-downsample instead of returning 160x120 IFD1.
            var readFullJPEG = false
            if maxPixelSize > 240 && info.length <= 4 * 1024 * 1024 {
                readFullJPEG = true
                var fullJPEG = headData
                let remaining = info.length - headData.count
                if remaining > 0, let tail = try handle.read(upToCount: remaining) {
                    fullJPEG.append(tail)
                }
                if let img = decodeImage(
                    from: fullJPEG,
                    maxPixelSize: maxPixelSize,
                    fallbackEXIFOrientation: info.exifOrientation,
                    bakeOrientation: true
                ) {
                    return (img, "rw2-002e-tn", info.exifOrientation)
                }
            }

            if let src = CGImageSourceCreateWithData(headData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) {
                let detectedOrient = detectEXIFOrientation(from: src, rawData: headData)
                let effectiveOrient = (info.exifOrientation != 1) ? info.exifOrientation : detectedOrient
                let exifOnlyOptions: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
                    kCGImageSourceCreateThumbnailWithTransform: false,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                    kCGImageSourceShouldCacheImmediately: true
                ]
                if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, exifOnlyOptions as CFDictionary) {
                    let upright = renderUprightImage(cgImage: cg, exifOrientation: effectiveOrient)
                    return (upright, "rw2-exif64k", effectiveOrient)
                }
            }

            // Fallback within Tag 0x002E: read remaining bytes of the embedded JPEG (~500KB) and hardware-downsample
            if !readFullJPEG && info.length <= 4 * 1024 * 1024 {
                var fullJPEG = headData
                let remaining = info.length - headData.count
                if remaining > 0, let tail = try handle.read(upToCount: remaining) {
                    fullJPEG.append(tail)
                }
                if let img = decodeImage(
                    from: fullJPEG,
                    maxPixelSize: maxPixelSize,
                    fallbackEXIFOrientation: info.exifOrientation,
                    bakeOrientation: true
                ) {
                    return (img, "rw2-002e-tn", info.exifOrientation)
                }
            }
        } catch {
            return nil
        }
        return nil
    }

    private static func extractRW2DirectPreview(fromFileURL url: URL, maxPixelSize: Int) -> UIImage? {
        autoreleasepool {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }

            guard let header = try? handle.read(upToCount: 16384), header.count >= 16,
                  let info = parseRW2EmbeddedJPEGInfo(headerBytes: [UInt8](header)) else {
                return nil
            }

            do {
                try handle.seek(toOffset: info.offset)
                guard let jpgData = try handle.read(upToCount: info.length),
                      jpgData.count >= 4096,
                      jpgData[jpgData.startIndex] == 0xFF,
                      jpgData[jpgData.startIndex + 1] == 0xD8 else {
                    return nil
                }
                guard let img = decodeImage(
                    from: jpgData,
                    maxPixelSize: maxPixelSize,
                    fallbackEXIFOrientation: info.exifOrientation,
                    bakeOrientation: false
                ) else {
                    return nil
                }
                let maxDim = max(img.cgImage?.width ?? Int(img.size.width), img.cgImage?.height ?? Int(img.size.height))
                return maxDim >= 400 ? img : nil
            } catch {
                return nil
            }
        }
    }

    /// Extracts EXIF Orientation (`1...8`) from a `CGImageSource` + optional raw JPEG/TIFF header bytes.
    public static func detectEXIFOrientation(from source: CGImageSource, rawData: Data?) -> Int {
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            if let orient = props[kCGImagePropertyOrientation] as? Int, (1...8).contains(orient), orient != 1 {
                return orient
            }
            if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
               let orient = tiff[kCGImagePropertyTIFFOrientation] as? Int, (1...8).contains(orient), orient != 1 {
                return orient
            }
        }
        if let rawData, let binaryOrient = parseEXIFOrientationFromJPEGOrTIFF(rawData), (1...8).contains(binaryOrient) {
            return binaryOrient
        }
        return 1
    }

    /// Lightweight pure-Swift binary EXIF APP1 / TIFF IFD0 Tag `0x0112` (Orientation) scanner.
    /// Catches orientation on truncated 64 KB buffers and stripped Panasonic `DT*.JPG` headers where ImageIO misses it.
    public static func parseEXIFOrientationFromJPEGOrTIFF(_ data: Data) -> Int? {
        let bytes = [UInt8](data.prefix(65536))
        let count = bytes.count
        guard count >= 16 else { return nil }

        // Case 1: Raw TIFF header (e.g. RW2 / TIFF)
        if let orient = parseTIFFOrientation(bytes: bytes, tiffStart: 0) {
            return orient
        }

        // Case 2: JPEG SOI (FF D8) -> walk APPx segments looking for APP1 ("Exif\0\0")
        guard bytes[0] == 0xFF && bytes[1] == 0xD8 else { return nil }
        var i = 2
        while i + 4 < count {
            if bytes[i] != 0xFF { break }
            while i < count && bytes[i] == 0xFF { i += 1 }
            guard i < count else { break }
            let marker = bytes[i]
            i += 1
            if marker == 0xD9 || marker == 0xDA { break } // EOI or SOS (image data starts)
            if marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7) { continue }
            guard i + 2 <= count else { break }
            let segLen = Int(bytes[i]) << 8 | Int(bytes[i + 1])
            guard segLen >= 2, i + segLen <= count else { break }

            // APP1 marker (0xE1) with "Exif\0\0"
            if marker == 0xE1 && segLen >= 16 {
                let p = i + 2
                if bytes[p] == 0x45 && bytes[p + 1] == 0x78 && bytes[p + 2] == 0x69 &&
                   bytes[p + 3] == 0x66 && bytes[p + 4] == 0x00 && bytes[p + 5] == 0x00 {
                    if let orient = parseTIFFOrientation(bytes: bytes, tiffStart: p + 6) {
                        return orient
                    }
                }
            }
            i += segLen
        }
        return nil
    }

    private static func parseTIFFOrientation(bytes: [UInt8], tiffStart: Int) -> Int? {
        let count = bytes.count
        guard tiffStart + 10 <= count else { return nil }
        let littleEndian: Bool
        if bytes[tiffStart] == 0x49 && bytes[tiffStart + 1] == 0x49 { // "II"
            littleEndian = true
        } else if bytes[tiffStart] == 0x4D && bytes[tiffStart + 1] == 0x4D { // "MM"
            littleEndian = false
        } else {
            return nil
        }

        func readU16(_ offset: Int) -> UInt16 {
            if littleEndian {
                return UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
            } else {
                return (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
            }
        }
        func readU32(_ offset: Int) -> UInt32 {
            if littleEndian {
                return UInt32(bytes[offset])
                    | (UInt32(bytes[offset + 1]) << 8)
                    | (UInt32(bytes[offset + 2]) << 16)
                    | (UInt32(bytes[offset + 3]) << 24)
            } else {
                return (UInt32(bytes[offset]) << 24)
                    | (UInt32(bytes[offset + 1]) << 16)
                    | (UInt32(bytes[offset + 2]) << 8)
                    | UInt32(bytes[offset + 3])
            }
        }

        let magic = readU16(tiffStart + 2)
        // Standard TIFF magic 42 (0x002A) or Panasonic RW2 magic 85 (0x0055)
        guard magic == 42 || magic == 85 else { return nil }
        let ifd0Offset = Int(readU32(tiffStart + 4))
        let ifdPos = tiffStart + ifd0Offset
        guard ifdPos >= tiffStart && ifdPos + 2 <= count else { return nil }

        let entryCount = Int(readU16(ifdPos))
        guard entryCount > 0 && entryCount <= 256 else { return nil }

        for idx in 0..<entryCount {
            let entryPos = ifdPos + 2 + idx * 12
            guard entryPos + 12 <= count else { break }
            let tag = readU16(entryPos)
            if tag == 0x0112 { // EXIF Orientation tag
                let val = Int(readU16(entryPos + 8))
                if (1...8).contains(val) {
                    return val
                }
            }
        }
        return nil
    }

    private static func applyOrientation(cgImage: CGImage, exifOrientation: Int, bakePixels: Bool) -> UIImage {
        let uiOrient = uiOrientation(fromEXIF: exifOrientation)
        guard uiOrient != .up else {
            return UIImage(cgImage: cgImage)
        }
        if !bakePixels {
            // Zero-copy GPU orientation for volatile RAM previews (saves 15-30ms CPU + 50% peak RAM)
            return UIImage(cgImage: cgImage, scale: 1.0, orientation: uiOrient)
        }
        return renderUprightImage(cgImage: cgImage, exifOrientation: exifOrientation)
    }

    /// Renders a `CGImage` into a physically upright (`.up`) 8-bit `UIImage` matching EXIF Orientation `1...8`.
    public static func renderUprightImage(cgImage: CGImage, exifOrientation: Int) -> UIImage {
        let uiOrient = uiOrientation(fromEXIF: exifOrientation)
        guard uiOrient != .up else {
            return UIImage(cgImage: cgImage)
        }
        let oriented = UIImage(cgImage: cgImage, scale: 1.0, orientation: uiOrient)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        format.preferredRange = .standard
        let renderer = UIGraphicsImageRenderer(size: oriented.size, format: format)
        return renderer.image { _ in
            oriented.draw(in: CGRect(origin: .zero, size: oriented.size))
        }
    }

    /// Creates a compact upright `<= maxPixelSize` thumbnail from any `UIImage` (used for disk caching
    /// and auto-healing list thumbnails from full-screen previews).
    public static func ensureCompactUprightThumbnail(_ image: UIImage, maxPixelSize: Int) -> UIImage {
        let pixelW = image.size.width * image.scale
        let pixelH = image.size.height * image.scale
        let maxSide = max(pixelW, pixelH)
        let targetScale: CGFloat = (maxSide > CGFloat(maxPixelSize) && maxSide > 0)
            ? CGFloat(maxPixelSize) / maxSide
            : 1.0
        if targetScale >= 0.99 && image.imageOrientation == .up && image.scale == 1.0 {
            return image
        }
        let outSize = CGSize(
            width: max(1, (pixelW * targetScale).rounded()),
            height: max(1, (pixelH * targetScale).rounded())
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        format.preferredRange = .standard
        let renderer = UIGraphicsImageRenderer(size: outSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: outSize))
        }
    }

    public static func uiOrientation(fromEXIF exif: Int) -> UIImage.Orientation {
        switch exif {
        case 2: return .upMirrored
        case 3: return .down
        case 4: return .downMirrored
        case 5: return .leftMirrored
        case 6: return .right
        case 7: return .rightMirrored
        case 8: return .left
        default: return .up
        }
    }

    /// Parses an EXIF orientation (`1..8`) from Panasonic HTTP headers like `X-ROTATE` (`90`/`180`/`270` or `6`/`3`/`8`).
    public static func exifOrientation(fromHeaderValue raw: String?) -> Int? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              let num = Int(trimmed) else {
            return nil
        }
        switch num {
        case 0, 1: return 1
        case 90, 6: return 6
        case 180, 3: return 3
        case 270, -90, 8: return 8
        case 2, 4, 5, 7: return num
        default: return nil
        }
    }

    private func estimatedMemoryCost(_ image: UIImage) -> Int {
        guard let cg = image.cgImage else { return 64 * 1024 }
        return cg.bytesPerRow * cg.height
    }
}
