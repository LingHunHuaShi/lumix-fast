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
        case .lumixFast: return L10n.tr("album_target.lumix_fast")
        case .lumixLab: return L10n.tr("album_target.lumix_lab")
        case .systemOnly: return L10n.tr("album_target.system_only")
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

        let createdLocalID = try await Self.createAlbum(named: albumName)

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

    private static func createAlbum(named albumName: String) async throws -> String? {
        final class CreatedIDBox: @unchecked Sendable {
            var localID: String?
        }
        let box = CreatedIDBox()
        try await PHPhotoLibrary.shared().performChanges { @Sendable in
            let createReq = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: albumName)
            box.localID = createReq.placeholderForCreatedAssetCollection.localIdentifier
        }
        return box.localID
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
        let targetAlbum = await resolveTargetAlbumIfAvailable()
        try await commitBatchTransaction([files], targetAlbum: targetAlbum)
    }

    /// Commits a micro-batch of `DownloadedPhotoFiles` in a SINGLE `PHPhotoLibrary.performChanges`
    /// transaction to slash `assetsd` SQLite/IPC overhead by 4-6x during bulk imports.
    /// If the batched transaction fails and contains multiple items, falls back cleanly to per-item
    /// commits so one corrupt file never fails sibling photos.
    public func importBatchToPhotos(
        _ batch: [DownloadedPhotoFiles],
        preAuthorized: Bool = false
    ) async -> [(item: CameraPhotoItem, result: Result<Void, Error>)] {
        guard !batch.isEmpty else { return [] }
        if !preAuthorized {
            guard await requestWriteAuthorization() else {
                return batch.map { ($0.item, .failure(CameraSourceError.photoLibraryDenied)) }
            }
        }

        let targetAlbum = await resolveTargetAlbumIfAvailable()

        do {
            try await commitBatchTransaction(batch, targetAlbum: targetAlbum)
            return batch.map { ($0.item, .success(())) }
        } catch {
            if batch.count == 1 {
                cleanupTempFiles(for: batch[0])
                return [(batch[0].item, .failure(error))]
            }
            DebugLogger.shared.warn(
                "Photos",
                "批量事务写入(\(batch.count)项)失败，自动降级逐张写入以隔离错误: \(error.localizedDescription)"
            )
            var outcomes: [(item: CameraPhotoItem, result: Result<Void, Error>)] = []
            outcomes.reserveCapacity(batch.count)
            for files in batch {
                do {
                    try await commitBatchTransaction([files], targetAlbum: targetAlbum)
                    outcomes.append((files.item, .success(())))
                } catch let itemErr {
                    cleanupTempFiles(for: files)
                    outcomes.append((files.item, .failure(itemErr)))
                }
            }
            return outcomes
        }
    }

    private func resolveTargetAlbumIfAvailable() async -> PHAssetCollection? {
        guard let albumName = albumTarget.albumName,
              PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
            return nil
        }
        do {
            return try await albumResolver.resolveOrCreateAlbum(named: albumName)
        } catch {
            DebugLogger.shared.warn("Photos", "查找/创建相册「\(albumName)」失败，将直接存入所有照片: \(error.localizedDescription)")
            return nil
        }
    }

    private func commitBatchTransaction(
        _ batch: [DownloadedPhotoFiles],
        targetAlbum: PHAssetCollection?
    ) async throws {
        final class CreatedIDsBox: @unchecked Sendable {
            var localIdentifiers: [String] = []
        }
        let createdBox = CreatedIDsBox()

        try await PHPhotoLibrary.shared().performChanges {
            var placeholders: [PHObjectPlaceholder] = []
            placeholders.reserveCapacity(batch.count)

            for files in batch {
                let request = PHAssetCreationRequest.forAsset()
                if let creationDate = files.item.captureDate {
                    request.creationDate = creationDate
                }
                Self.attachResources(from: files, to: request)

                if let placeholder = request.placeholderForCreatedAsset {
                    placeholders.append(placeholder)
                    createdBox.localIdentifiers.append(placeholder.localIdentifier)
                }
            }

            if let targetAlbum, !placeholders.isEmpty {
                PHAssetCollectionChangeRequest(for: targetAlbum)?.addAssets(placeholders as NSFastEnumeration)
            }
        }

        if !createdBox.localIdentifiers.isEmpty {
            await ImportHistoryStore.shared.recordAssetIdentifiers(createdBox.localIdentifiers)
            let lastID = createdBox.localIdentifiers.last
            await MainActor.run {
                NotificationCenter.default.post(name: Self.didImportAssetNotification, object: lastID)
            }
        }

        for files in batch {
            cleanupTempFiles(for: files)
        }
    }

    private static func attachResources(from files: DownloadedPhotoFiles, to request: PHAssetCreationRequest) {
        if let jpgURL = files.jpgFileURL, let rawURL = files.rawFileURL {
            // RAW + JPG paired single PHAsset (JPG MUST be .photo, RW2 MUST be .alternatePhoto)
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
    }

    private func cleanupTempFiles(for files: DownloadedPhotoFiles) {
        guard files.areTemporaryFiles else { return }
        let fm = FileManager.default
        for url in [files.jpgFileURL, files.rawFileURL, files.videoFileURL].compactMap({ $0 }) {
            if fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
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
