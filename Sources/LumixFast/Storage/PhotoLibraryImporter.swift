import Foundation
import Photos
import UniformTypeIdentifiers

/// Imports downloaded or locally referenced photos (JPG, RW2, RAW+JPG pair, or video)
/// into the iOS system Photos library while preserving EXIF, capture date, and original filenames.
public final class PhotoLibraryImporter: Sendable {
    public static let shared = PhotoLibraryImporter()

    private init() {}

    /// Ensures write access (addOnly or readWrite) to the system Photos library.
    public func requestWriteAuthorization() async -> Bool {
        let current = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        switch current {
        case .authorized, .limited:
            return true
        case .notDetermined:
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            return status == .authorized || status == .limited
        default:
            return false
        }
    }

    /// Commits a `DownloadedPhotoFiles` payload into `PHPhotoLibrary`.
    /// When both JPG and RAW (.RW2) are present, combines them into a single paired `PHAsset`
    /// using `.photo` (JPG) + `.alternatePhoto` (RW2), preserving EXIF and original filenames.
    public func importToPhotos(_ files: DownloadedPhotoFiles) async throws {
        guard await requestWriteAuthorization() else {
            throw CameraSourceError.photoLibraryDenied
        }

        let creationDate = files.item.captureDate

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
