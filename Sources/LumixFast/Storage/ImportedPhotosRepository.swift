import Foundation
import ImageIO
import Photos
import UIKit
import UniformTypeIdentifiers

/// Source scope for the LUMIX Lab-style Imported Library tab.
public enum ImportedPhotoScope: Int, CaseIterable, Sendable {
    /// Aggregates `LumixFast` album + `LUMIX Lab` album + every PHAsset recorded by LumixFast imports.
    case allImported = 0
    case lumixFastAlbum = 1
    case lumixLabAlbum = 2
    case systemAllPhotos = 3

    public var title: String {
        switch self {
        case .allImported: return L10n.tr("scope.all_imported.title")
        case .lumixFastAlbum: return "LumixFast"
        case .lumixLabAlbum: return "LUMIX Lab"
        case .systemAllPhotos: return L10n.tr("scope.system_all.title")
        }
    }

    public var subtitle: String {
        switch self {
        case .allImported: return L10n.tr("scope.all_imported.subtitle")
        case .lumixFastAlbum: return L10n.tr("scope.lumix_fast.subtitle")
        case .lumixLabAlbum: return L10n.tr("scope.lumix_lab.subtitle")
        case .systemAllPhotos: return L10n.tr("scope.system_all.subtitle")
        }
    }

    public var systemImage: String {
        switch self {
        case .allImported: return "tray.and.arrow.down.fill"
        case .lumixFastAlbum: return "bolt.circle"
        case .lumixLabAlbum: return "camera.filters"
        case .systemAllPhotos: return "photo.on.rectangle.angled"
        }
    }
}

/// Format classification detected from a `PHAsset`'s original `PHAssetResource`s.
public enum ImportedPhotoFormat: String, Sendable, Hashable {
    case raw
    case rawPlusJpg
    case jpg
    case video

    /// Badge text shown in the top-right corner of preview thumbnails (nil for plain JPEG).
    public var badgeText: String? {
        switch self {
        case .raw: return "RAW"
        case .rawPlusJpg: return "RAW+JPG"
        case .jpg, .video: return nil
        }
    }

    public var displayLabel: String {
        switch self {
        case .raw: return "RAW"
        case .rawPlusJpg: return "RAW+JPG"
        case .jpg: return "JPG"
        case .video: return "VIDEO"
        }
    }
}

/// Filter options for the Imported Library toolbar.
public enum ImportedPhotoFilter: Int, CaseIterable, Sendable {
    case all = 0
    case raw = 1
    case rawPlusJpg = 2
    case jpg = 3

    public var title: String {
        switch self {
        case .all: return L10n.tr("filter.all")
        case .raw: return "RAW"
        case .rawPlusJpg: return "RAW+JPG"
        case .jpg: return "JPG"
        }
    }
}

/// Sendable wrapper around an immutable `PHAsset` reference for Swift 6 strict concurrency.
public struct SendablePHAsset: @unchecked Sendable {
    public let asset: PHAsset
    public init(_ asset: PHAsset) {
        self.asset = asset
    }
}

/// Lightweight metadata record for a photo already imported to the iPhone Photos library.
public struct ImportedPhotoItem: Sendable, Hashable {
    public let id: String
    public let format: ImportedPhotoFormat
    public let creationDate: Date
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let duration: TimeInterval
    public let isFavorite: Bool
    public let primaryFilename: String
    public let rawFilename: String?
    public let jpgFilename: String?
    public let totalBytes: Int64
    private let assetBox: SendablePHAsset

    public var asset: PHAsset { assetBox.asset }

    public init(
        asset: PHAsset,
        format: ImportedPhotoFormat,
        primaryFilename: String,
        rawFilename: String?,
        jpgFilename: String?,
        totalBytes: Int64
    ) {
        self.id = asset.localIdentifier
        self.format = format
        self.creationDate = asset.creationDate ?? asset.modificationDate ?? .distantPast
        self.pixelWidth = asset.pixelWidth
        self.pixelHeight = asset.pixelHeight
        self.duration = asset.duration
        self.isFavorite = asset.isFavorite
        self.primaryFilename = primaryFilename
        self.rawFilename = rawFilename
        self.jpgFilename = jpgFilename
        self.totalBytes = totalBytes
        self.assetBox = SendablePHAsset(asset)
    }

    public static func == (lhs: ImportedPhotoItem, rhs: ImportedPhotoItem) -> Bool {
        lhs.id == rhs.id &&
            lhs.format == rhs.format &&
            lhs.isFavorite == rhs.isFavorite &&
            lhs.totalBytes == rhs.totalBytes
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

/// Parsed camera EXIF telemetry displayed in the LUMIX Lab-style preview HUD.
public struct ImportedPhotoEXIF: Sendable {
    public let cameraModel: String?
    public let lensModel: String?
    public let focalLengthText: String?
    public let apertureText: String?
    public let shutterText: String?
    public let isoText: String?

    public var compactLine: String? {
        let parts = [cameraModel, focalLengthText, apertureText, shutterText, isoText].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// PhotoKit query, RAW/RAW+JPG detector, and EXIF reader for the Imported Library page.
public enum ImportedPhotosRepository {
    private static let rawExtensions: Set<String> = [
        "rw2", "raw", "dng", "arw", "cr2", "cr3", "nef", "nrw",
        "orf", "raf", "pef", "srw", "iiq", "3fr", "erf", "mrw", "x3f"
    ]

    /// Loads imported photos for the requested scope on a background thread and classifies
    /// every asset's exact `RAW` / `RAW+JPG` / `JPG` / `VIDEO` format via `PHAssetResource`.
    public static func loadItems(scope: ImportedPhotoScope) async -> [ImportedPhotoItem] {
        let recordedIDs = await ImportHistoryStore.shared.allAssetIdentifiers()

        return await Task.detached(priority: .userInitiated) {
            var assetsByID: [String: PHAsset] = [:]

            func collect(from result: PHFetchResult<PHAsset>, limit: Int? = nil) {
                let maxCount = limit.map { min($0, result.count) } ?? result.count
                for idx in 0..<maxCount {
                    let asset = result.object(at: idx)
                    assetsByID[asset.localIdentifier] = asset
                }
            }

            let sortOptions = PHFetchOptions()
            sortOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]

            switch scope {
            case .allImported:
                if let fastAlbum = PhotoLibraryImporter.findAlbum(named: "LumixFast") {
                    collect(from: PHAsset.fetchAssets(in: fastAlbum, options: sortOptions))
                }
                if let labAlbum = PhotoLibraryImporter.findAlbum(named: "LUMIX Lab") {
                    collect(from: PHAsset.fetchAssets(in: labAlbum, options: sortOptions))
                }
                if !recordedIDs.isEmpty {
                    let fetched = PHAsset.fetchAssets(withLocalIdentifiers: recordedIDs, options: nil)
                    collect(from: fetched)
                }

            case .lumixFastAlbum:
                if let fastAlbum = PhotoLibraryImporter.findAlbum(named: "LumixFast") {
                    collect(from: PHAsset.fetchAssets(in: fastAlbum, options: sortOptions))
                }

            case .lumixLabAlbum:
                if let labAlbum = PhotoLibraryImporter.findAlbum(named: "LUMIX Lab") {
                    collect(from: PHAsset.fetchAssets(in: labAlbum, options: sortOptions))
                }

            case .systemAllPhotos:
                // Cap initial system-wide scan at the newest 1200 items for instant response
                let opts = PHFetchOptions()
                opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                opts.fetchLimit = 1200
                collect(from: PHAsset.fetchAssets(with: opts), limit: 1200)
            }

            let items = assetsByID.values.map { classify(asset: $0) }
            return items.sorted { lhs, rhs in
                if lhs.creationDate != rhs.creationDate {
                    return lhs.creationDate > rhs.creationDate
                }
                return lhs.id > rhs.id
            }
        }.value
    }

    /// Classifies a single `PHAsset` by inspecting its original photo resources (`.photo` and `.alternatePhoto`).
    /// Edited renders (`.fullSizePhoto`) are excluded so an edited RAW-only image stays `.raw` rather than `.rawPlusJpg`.
    public static func classify(asset: PHAsset) -> ImportedPhotoItem {
        let resources = PHAssetResource.assetResources(for: asset)

        var rawResource: PHAssetResource?
        var jpgResource: PHAssetResource?
        var videoResource: PHAssetResource?
        var totalBytes: Int64 = 0

        for res in resources {
            let size = (res.value(forKey: "fileSize") as? Int64) ?? 0
            switch res.type {
            case .photo, .alternatePhoto:
                totalBytes += size
                if isRawResource(res) {
                    if rawResource == nil { rawResource = res }
                } else {
                    if jpgResource == nil { jpgResource = res }
                }
            case .video:
                totalBytes += size
                if videoResource == nil { videoResource = res }
            default:
                break
            }
        }

        let format: ImportedPhotoFormat
        if asset.mediaType == .video && rawResource == nil && jpgResource == nil {
            format = .video
        } else if rawResource != nil && jpgResource != nil {
            format = .rawPlusJpg
        } else if rawResource != nil {
            format = .raw
        } else if asset.mediaType == .video {
            format = .video
        } else {
            format = .jpg
        }

        let primaryFilename =
            rawResource?.originalFilename ??
            jpgResource?.originalFilename ??
            videoResource?.originalFilename ??
            resources.first?.originalFilename ??
            "Photo"

        return ImportedPhotoItem(
            asset: asset,
            format: format,
            primaryFilename: primaryFilename,
            rawFilename: rawResource?.originalFilename,
            jpgFilename: jpgResource?.originalFilename,
            totalBytes: totalBytes
        )
    }

    private static func isRawResource(_ resource: PHAssetResource) -> Bool {
        let ext = (resource.originalFilename as NSString).pathExtension.lowercased()
        if rawExtensions.contains(ext) {
            return true
        }
        let uti = resource.uniformTypeIdentifier
        if let type = UTType(uti), type.conforms(to: .rawImage) {
            return true
        }
        let lowerUTI = uti.lowercased()
        return lowerUTI.contains("raw-image") || lowerUTI.contains(".rw2") || lowerUTI.contains("adobe.raw")
    }

    /// Reads camera EXIF telemetry from the asset's image data asynchronously.
    public static func loadEXIF(for assetBox: SendablePHAsset) async -> ImportedPhotoEXIF? {
        let box = assetBox
        return await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.version = .original
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .fastFormat

            final class ResumeGuard: @unchecked Sendable {
                private let lock = NSLock()
                private var resumed = false
                func resumeOnce(_ block: () -> Void) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    block()
                }
            }
            let guardObj = ResumeGuard()

            PHImageManager.default().requestImageDataAndOrientation(for: box.asset, options: options) { data, _, _, _ in
                guardObj.resumeOnce {
                    guard let data,
                          let source = CGImageSourceCreateWithData(data as CFData, nil),
                          let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
                        continuation.resume(returning: nil)
                        return
                    }

                    let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
                    let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]

                    let model = (tiff?[kCGImagePropertyTIFFModel] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let lens = (exif?[kCGImagePropertyExifLensModel] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)

                    var focalText: String?
                    if let fl = exif?[kCGImagePropertyExifFocalLength] as? Double, fl > 0 {
                        focalText = fl.rounded() == fl
                            ? String(format: "%.0fmm", fl)
                            : String(format: "%.1fmm", fl)
                    }

                    var apertureText: String?
                    if let fn = exif?[kCGImagePropertyExifFNumber] as? Double, fn > 0 {
                        apertureText = String(format: "f/%.1f", fn)
                    }

                    var shutterText: String?
                    if let exp = exif?[kCGImagePropertyExifExposureTime] as? Double, exp > 0 {
                        if exp >= 0.5 {
                            shutterText = String(format: "%.1fs", exp)
                        } else {
                            let denom = max(1, Int((1.0 / exp).rounded()))
                            shutterText = "1/\(denom)s"
                        }
                    }

                    var isoText: String?
                    if let isos = exif?[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber],
                       let first = isos.first?.intValue, first > 0 {
                        isoText = "ISO \(first)"
                    }

                    continuation.resume(returning: ImportedPhotoEXIF(
                        cameraModel: model?.isEmpty == true ? nil : model,
                        lensModel: lens?.isEmpty == true ? nil : lens,
                        focalLengthText: focalText,
                        apertureText: apertureText,
                        shutterText: shutterText,
                        isoText: isoText
                    ))
                }
            }
        }
    }
}
