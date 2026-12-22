import Foundation
import Photos
import UniformTypeIdentifiers

/// Target Photos album preference for imported photos.
public enum ImportAlbumTarget: String, Sendable, CaseIterable {
    case lumixFast = "LumixFast"
    case lumixLab = "LUMIX Lab"
    case systemOnly = "__system_only__"

    public var displayTitle: String {
        switch self {
        case .lumixFast: return "LumixFast（独立相册）"
        case .lumixLab: return "LUMIX Lab（与官方共用）"
        case .systemOnly: return "仅系统相册（不单独归类）"
        }
    }

    public var albumName: String? {
        switch self {
        case .lumixFast: return "LumixFast"
        case .lumixLab: return "LUMIX Lab"
        case .systemOnly: return nil
        }
    }
}

/// Serializes lookup/creation of the destination Photos album so concurrent batch imports
/// never create duplicate albums with the same name.
private actor PhotosAlbumResolver {
    private var cachedLocalIDs: [String: String] = [:]

    func resolveOrCreateAlbum(named albumName: String) async throws -> PHAssetCollection? {
        let key = albumName.lowercased()
        if let existingID = cachedLocalIDs[key],
           let found = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [existingID], options: nil).firstObject {
            return found
        }

        if let existing = findAlbumCaseInsensitive(named: albumName) {
            cachedLocalIDs[key] = existing.localIdentifier
            return existing
        }

        var createdLocalID: String?
        try await PHPhotoLibrary.shared().performChanges {
            let createReq = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: albumName)
            createdLocalID = createReq.placeholderForCreatedAssetCollection.localIdentifier
        }

        if let createdLocalID,
           let created = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [createdLocalID], options: nil).firstObject {
            cachedLocalIDs[key] = created.localIdentifier
            DebugLogger.shared.info("Photos", "已创建目标相册: \(albumName)")
            return created
        }

        if let fallback = findAlbumCaseInsensitive(named: albumName) {
            cachedLocalIDs[key] = fallback.localIdentifier
            return fallback
        }
        return nil
    }

    private func findAlbumCaseInsensitive(named albumName: String) -> PHAssetCollection? {
        let fetchResult = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        var match: PHAssetCollection?
        fetchResult.enumerateObjects { collection, _, stop in
            if let title = collection.localizedTitle,
               title.caseInsensitiveCompare(albumName) == .orderedSame {
                match = collection
                stop.pointee = true
            }
        }
        return match
    }
}

/// Imports downloaded or locally referenced photos (JPG, RW2, RAW+JPG pair, or video)
/// into the iOS system Photos library (and optional target album such as `LumixFast` or `LUMIX Lab`)
/// while preserving EXIF, capture date, and original filenames.
public final class PhotoLibraryImporter: Sendable {
    public static let shared = PhotoLibraryImporter()
    public static let didImportAssetNotification = Notification.Name("com.lumixfast.didImportAsset")
    private static let albumTargetDefaultsKey = "com.lumixfast.importAlbumTarget"

    private let albumResolver = PhotosAlbumResolver()

    private init() {}

    /// Current persisted destination album choice (defaults to dedicated `LumixFast` album).
    public var albumTarget: ImportAlbumTarget {
        get {
            if let raw = UserDefaults.standard.string(forKey: Self.albumTargetDefaultsKey),
               let target = ImportAlbumTarget(rawValue: raw) {
                return target
            }
            return .lumixFast
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.albumTargetDefaultsKey)
            DebugLogger.shared.info("Photos", "目标相册已切换为: \(newValue.displayTitle)")
        }
    }

    /// Requests `.readWrite` access for browsing and managing imported photos in the Library tab.
    public func requestReadWriteAuthorization() async -> PHAuthorizationStatus {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if current == .notDetermined {
            return await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        return current
    }

    /// Case-insensitive lookup for an existing user album (e.g., `LumixFast` or `LUMIX Lab`).
    public static func findAlbum(named albumName: String) -> PHAssetCollection? {
        let fetchResult = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        var match: PHAssetCollection?
        fetchResult.enumerateObjects { collection, _, stop in
            if let title = collection.localizedTitle,
               title.caseInsensitiveCompare(albumName) == .orderedSame {
                match = collection
                stop.pointee = true
            }
        }
        return match
    }

    /// Requests `.readWrite` access when a custom album is enabled (required by PhotoKit to find/create albums),
    /// gracefully falling back to `.addOnly` if the user only needs All Photos.
    public func requestWriteAuthorization() async -> Bool {
        let needsAlbum = (albumTarget.albumName != nil)
        let level: PHAccessLevel = needsAlbum ? .readWrite : .addOnly
        let current = PHPhotoLibrary.authorizationStatus(for: level)
        switch current {
        case .authorized, .limited:
            return true
        case .notDetermined:
            let status = await PHPhotoLibrary.requestAuthorization(for: level)
            return status == .authorized || status == .limited
        default:
            if needsAlbum {
                // Fallback: if user denied readWrite, still check if addOnly was granted
                let addStatus = PHPhotoLibrary.authorizationStatus(for: .addOnly)
                return addStatus == .authorized || addStatus == .limited
            }
            return false
        }
    }

    /// Commits a `DownloadedPhotoFiles` payload into `PHPhotoLibrary` and files it into the selected album.
    /// When both JPG and RAW (.RW2) are present, combines them into a single paired `PHAsset`
    /// using `.photo` (JPG) + `.alternatePhoto` (RW2), preserving EXIF and original filenames.
    public func importToPhotos(_ files: DownloadedPhotoFiles) async throws {
        guard await requestWriteAuthorization() else {
            throw CameraSourceError.photoLibraryDenied
        }

        let targetAlbum: PHAssetCollection?
        if let albumName = albumTarget.albumName,
           PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized {
            do {
                targetAlbum = try await albumResolver.resolveOrCreateAlbum(named: albumName)
            } catch {
                DebugLogger.shared.warn("Photos", "查找/创建相册「\(albumName)」失败，将直接存入所有照片: \(error.localizedDescription)")
                targetAlbum = nil
            }
        } else {
            targetAlbum = nil
        }

        let creationDate = files.item.captureDate
        final class CreatedAssetBox: @unchecked Sendable {
            var localIdentifier: String?
        }
        let createdBox = CreatedAssetBox()

        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            if let creationDate {
                request.creationDate = creationDate
            }

            if let jpgURL = files.jpgFileURL, let rawURL = files.rawFileURL {
                // RAW + JPG paired single PHAsset
                let jpgOptions = PHAssetResourceCreationOptions()
                jpgOptions.originalFilename = files.jpgOriginalFilename ?? jpgURL.lastPathComponent
                jpgOptions.uniformTypeIdentifier = UTType.jpeg.identifier
                jpgOptions.shouldMoveFile = files.areTemporaryFiles
                request.addResource(with: .photo, fileURL: jpgURL, options: jpgOptions)

                let rawOptions = PHAssetResourceCreationOptions()
                rawOptions.originalFilename = files.rawOriginalFilename ?? rawURL.lastPathComponent
                rawOptions.uniformTypeIdentifier = Self.rawUTI(for: rawOptions.originalFilename)
                rawOptions.shouldMoveFile = files.areTemporaryFiles
                request.addResource(with: .alternatePhoto, fileURL: rawURL, options: rawOptions)
            } else if let jpgURL = files.jpgFileURL {
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = files.jpgOriginalFilename ?? jpgURL.lastPathComponent
                options.uniformTypeIdentifier = UTType.jpeg.identifier
                options.shouldMoveFile = files.areTemporaryFiles
                request.addResource(with: .photo, fileURL: jpgURL, options: options)
            } else if let rawURL = files.rawFileURL {
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = files.rawOriginalFilename ?? rawURL.lastPathComponent
                options.uniformTypeIdentifier = Self.rawUTI(for: options.originalFilename)
                options.shouldMoveFile = files.areTemporaryFiles
                request.addResource(with: .photo, fileURL: rawURL, options: options)
            } else if let videoURL = files.videoFileURL {
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = files.videoOriginalFilename ?? videoURL.lastPathComponent
                options.shouldMoveFile = files.areTemporaryFiles
                request.addResource(with: .video, fileURL: videoURL, options: options)
            }

            if let placeholder = request.placeholderForCreatedAsset {
                createdBox.localIdentifier = placeholder.localIdentifier
                if let targetAlbum {
                    PHAssetCollectionChangeRequest(for: targetAlbum)?.addAssets([placeholder] as NSFastEnumeration)
                }
            }
        }

        if let assetID = createdBox.localIdentifier {
            await ImportHistoryStore.shared.recordAssetIdentifier(assetID)
            await MainActor.run {
                NotificationCenter.default.post(name: Self.didImportAssetNotification, object: assetID)
            }
        }

        // Clean up any leftover temp files if PhotoKit copied instead of moving.
        if files.areTemporaryFiles {
            let fm = FileManager.default
            for url in [files.jpgFileURL, files.rawFileURL, files.videoFileURL].compactMap({ $0 }) {
                if fm.fileExists(atPath: url.path) {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    private static func rawUTI(for filename: String?) -> String {
        let ext = ((filename ?? "") as NSString).pathExtension.lowercased()
        if ext == "rw2" {
            return UTType(filenameExtension: "rw2")?.identifier ?? "com.panasonic.rw2-raw-image"
        }
        if !ext.isEmpty, let uti = UTType(filenameExtension: ext)?.identifier {
            return uti
        }
        return UTType.rawImage.identifier
    }
}
