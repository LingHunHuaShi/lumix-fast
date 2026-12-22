import Foundation
import UIKit
import ImageIO

/// USB External Storage `CameraPhotoSource` for:
/// 1. Panasonic Lumix cameras connected in `PC(Storage)` USB mode over USB-C (10Gbps), or
/// 2. Any USB-C UHS-II SD card reader plugged directly into a USB-C iPhone.
///
/// Works with a security-scoped folder URL chosen via `UIDocumentPickerViewController`,
/// scans `DCIM/` rapidly, pairs `Pxxxxxxx.JPG` + `Pxxxxxxx.RW2` into single items, extracts
/// embedded EXIF thumbnails via `CGImageSourceCreateThumbnailAtIndex` without decoding full RAWs,
/// and hands local file URLs directly to `PHPhotoLibrary` (streaming, minimal RAM footprint).
public final class ExternalVolumePhotoSource: CameraPhotoSource, @unchecked Sendable {
    public let linkType: CameraLinkType = .usbStorage

    public var onStateChange: (@Sendable (CameraConnectionState) -> Void)?
    public var onItemsUpdated: (@Sendable ([CameraPhotoItem]) -> Void)?
    public var onLoadingProgress: (@Sendable (CatalogLoadingProgress) -> Void)?

    private let lock = NSLock()
    // Bound concurrent USB Mass Storage random file opens to 3 so FAT32/exFAT SD card never thrashes,
    // and pause list thumbnails immediately when full-screen preview or batch import is active!
    private let thumbSemaphore = AsyncSemaphore(value: 3)
    private let previewSemaphore = AsyncSemaphore(value: 2)
    private let thumbPauseGate = AsyncPauseGate()
    private var loggedThumbCount = 0
    private var _state: CameraConnectionState = .disconnected(reason: "请选择外置 SD 卡或相机存储目录")
    private var _rootURL: URL?
    private var _hasSecurityScope = false
    private var _items: [CameraPhotoItem] = []

    public var currentState: CameraConnectionState {
        get async {
            lock.withLock { _state }
        }
    }

    public init() {}

    deinit {
        releaseCurrentScope()
    }

    /// Attaches a user-selected folder URL (from `UIDocumentPickerViewController` with `.folder` UTType)
    /// and immediately scans photos.
    public func attachFolder(url: URL) async throws -> [CameraPhotoItem] {
        releaseCurrentScope()

        let started = url.startAccessingSecurityScopedResource()
        lock.withLock {
            _rootURL = url
            _hasSecurityScope = started
        }

        DebugLogger.shared.info("USBStorage", "已挂载外置目录: \(url.lastPathComponent) (securityScope=\(started))")
        updateState(.connecting(detail: "正在扫描 \(url.lastPathComponent)..."))

        let scanned = try await refreshPhotoList()
        let status = CameraDeviceStatus(
            linkType: .usbStorage,
            modelName: "USB 外置存储",
            friendlyName: url.lastPathComponent,
            firmwareVersion: nil,
            batteryText: nil,
            currentSlot: nil,
            sd1Inserted: true,
            sd2Inserted: false,
            totalContentCount: scanned.count,
            endpointDescription: url.path
        )
        updateState(.connected(status))
        return scanned
    }

    public func connect() async throws {
        guard currentRootURL() != nil else {
            updateState(.disconnected(reason: "点击“选择 SD 卡目录”读取外置存储或 PC(Storage) 相机"))
            throw CameraSourceError.notConnected
        }
        _ = try await refreshPhotoList()
    }

    public func disconnect() async {
        releaseCurrentScope()
        lock.withLock {
            _items = []
        }
        updateState(.disconnected(reason: "已卸载外置存储目录"))
    }

    public func switchSDSlot(_ slot: SDSlot) async throws {
        throw CameraSourceError.unsupportedOperation("外置存储模式请通过“选择目录”切换另一张 SD 卡卷")
    }

    public func refreshPhotoList() async throws -> [CameraPhotoItem] {
        guard let rootURL = currentRootURL() else {
            throw CameraSourceError.notConnected
        }

        onLoadingProgress?(
            CatalogLoadingProgress(isLoading: true, loadedCount: 0, totalCount: nil, message: "正在从最新目录开始扫描...")
        )
        defer { onLoadingProgress?(.idle) }

        let progressCb = onLoadingProgress
        let itemsCb = onItemsUpdated

        let items = try await Task.detached(priority: .userInitiated) {
            try Self.scanFolderNewestFirst(
                rootURL: rootURL,
                onPartialReady: { partial in
                    itemsCb?(partial)
                    progressCb?(
                        CatalogLoadingProgress(
                            isLoading: true,
                            loadedCount: partial.count,
                            totalCount: nil,
                            message: nil
                        )
                    )
                }
            )
        }.value

        lock.withLock {
            _items = items
        }

        DebugLogger.shared.info("USBStorage", "外置目录扫描完成(新->旧): 共 \(items.count) 项")
        onItemsUpdated?(items)
        return items
    }

    public func setPreviewPriorityActive(_ active: Bool) {
        Task { await thumbPauseGate.setPaused(active) }
    }

    public func loadThumbnailImage(for item: CameraPhotoItem, highPriority: Bool) async throws -> UIImage {
        try await thumbPauseGate.waitIfPaused()
        try await thumbSemaphore.acquire(highPriority: highPriority)
        defer {
            Task { await thumbSemaphore.release() }
        }

        let targetURL = item.jpgResource?.url ?? item.rawResource?.url
        guard let targetURL else {
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }
        let t0 = Date()
        let prio: TaskPriority = highPriority ? .userInitiated : .utility
        let result: (image: UIImage, methodTag: String, exifOrientation: Int) = try await Task.detached(priority: prio) {
            // Tier 1 (List Grid): read ONLY first 64 KB for JPG embedded EXIF thumbnail (~2-5ms over USB!)
            if let extracted = ImageThumbnailCache.extractFastListThumbnail(
                fromFileURL: targetURL,
                maxPixelSize: ThumbnailTier.listMaxPixelSize
            ) {
                return extracted
            }
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }.value

        let n = lock.withLock { () -> Int in
            loggedThumbCount += 1
            return loggedThumbCount
        }
        if n <= 5 || n % 25 == 0 {
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            let w = result.image.cgImage?.width ?? Int(result.image.size.width)
            let h = result.image.cgImage?.height ?? Int(result.image.size.height)
            DebugLogger.shared.info("Perf", "USB目录 缩略图 #\(n) \(targetURL.lastPathComponent): \(w)x\(h), \(ms) ms (\(result.methodTag),orient=\(result.exifOrientation))")
        }
        return result.image
    }

    public func loadPreviewImage(for item: CameraPhotoItem) async throws -> UIImage {
        try await previewSemaphore.acquire(highPriority: true)
        defer {
            Task { await previewSemaphore.release() }
        }

        let rawURL = item.rawResource?.url
        let jpgURL = item.jpgResource?.url
        guard rawURL != nil || jpgURL != nil else {
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }
        let t0 = Date()
        let result: (image: UIImage, methodTag: String) = try await Task.detached(priority: .userInitiated) {
            if let extracted = ImageThumbnailCache.extractCrispPreview(
                rawURL: rawURL,
                jpgURL: jpgURL,
                maxPixelSize: ThumbnailTier.previewMaxPixelSize
            ) {
                return extracted
            }
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }.value

        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        let w = result.image.cgImage?.width ?? Int(result.image.size.width)
        let h = result.image.cgImage?.height ?? Int(result.image.size.height)
        DebugLogger.shared.info("Perf", "USB目录 预览 \(item.primaryFilename): \(w)x\(h), \(ms) ms (\(result.methodTag))")
        return result.image
    }

    public func loadThumbnailData(for item: CameraPhotoItem, highPriority: Bool) async throws -> Data {
        let targetURL = item.jpgResource?.url ?? item.rawResource?.url
        guard let targetURL else {
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }
        let prio: TaskPriority = highPriority ? .userInitiated : .utility
        return try await Task.detached(priority: prio) {
            // Tier 1 (List Grid): 240px reads embedded EXIF thumbnail directly with zero full-file decode
            if let thumbData = ImageThumbnailCache.extractThumbnailData(
                fromFileURL: targetURL,
                maxPixelSize: ThumbnailTier.listMaxPixelSize
            ) {
                return thumbData
            }
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }.value
    }

    public func loadPreviewData(for item: CameraPhotoItem) async throws -> Data {
        let targetURL = item.jpgResource?.url ?? item.rawResource?.url
        guard let targetURL else {
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }
        return try await Task.detached(priority: .userInitiated) {
            // Tier 2 (Full-Screen Preview): 1440px screen-fit preview without full RAW/JPEG decoding
            if let previewData = ImageThumbnailCache.extractThumbnailData(
                fromFileURL: targetURL,
                maxPixelSize: ThumbnailTier.previewMaxPixelSize
            ) {
                return previewData
            }
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }.value
    }

    public func downloadOriginalFiles(
        for item: CameraPhotoItem,
        preference: ImportFormatPreference,
        onBytesProgress: (@Sendable (Int64) -> Void)?
    ) async throws -> DownloadedPhotoFiles {
        let wantJPG: Bool
        let wantRAW: Bool
        switch preference {
        case .originalAll:
            wantJPG = item.jpgResource != nil
            wantRAW = item.rawResource != nil
        case .jpgOnly:
            wantJPG = item.jpgResource != nil
            wantRAW = (item.jpgResource == nil && item.rawResource != nil)
        case .rawOnly:
            wantRAW = item.rawResource != nil
            wantJPG = (item.rawResource == nil && item.jpgResource != nil)
        }

        // Stream-copy into local temp files on iOS so PHPhotoLibrary can move them cleanly
        // even if the user unplugs the USB drive right after transfer finishes, while also
        // giving real-time byte throughput metrics (MB/s)!
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LumixFastUSBStage", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        var jpgURL: URL?
        var jpgName: String?
        var rawURL: URL?
        var rawName: String?
        var videoURL: URL?
        var videoName: String?

        if wantJPG, let res = item.jpgResource, let src = res.url {
            jpgURL = try await Self.streamCopyFile(from: src, into: tempDir, ext: "JPG", onBytesDelta: onBytesProgress)
            jpgName = res.filename
        }
        if wantRAW, let res = item.rawResource, let src = res.url {
            rawURL = try await Self.streamCopyFile(from: src, into: tempDir, ext: "RW2", onBytesDelta: onBytesProgress)
            rawName = res.filename
        }
        if jpgURL == nil && rawURL == nil, let res = item.videoResource, let src = res.url {
            let ext = (res.filename as NSString).pathExtension
            videoURL = try await Self.streamCopyFile(
                from: src,
                into: tempDir,
                ext: ext.isEmpty ? "MP4" : ext,
                onBytesDelta: onBytesProgress
            )
            videoName = res.filename
        }

        guard jpgURL != nil || rawURL != nil || videoURL != nil else {
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }

        return DownloadedPhotoFiles(
            item: item,
            jpgFileURL: jpgURL,
            jpgOriginalFilename: jpgName,
            rawFileURL: rawURL,
            rawOriginalFilename: rawName,
            videoFileURL: videoURL,
            videoOriginalFilename: videoName,
            areTemporaryFiles: true
        )
    }

    // MARK: - Fast Streaming Copy (1 MB chunks -> constant ~1 MB RAM)

    private static func streamCopyFile(
        from sourceURL: URL,
        into tempDir: URL,
        ext: String,
        onBytesDelta: (@Sendable (Int64) -> Void)?
    ) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let destURL = tempDir.appendingPathComponent("\(UUID().uuidString).\(ext)")
            let fm = FileManager.default
            fm.createFile(atPath: destURL.path, contents: nil)

            let input = try FileHandle(forReadingFrom: sourceURL)
            defer { try? input.close() }
            let output = try FileHandle(forWritingTo: destURL)
            defer { try? output.close() }

            let chunkSize = 1024 * 1024 // 1 MB buffer
            while true {
                try Task.checkCancellation()
                let chunk = try input.read(upToCount: chunkSize) ?? Data()
                if chunk.isEmpty { break }
                try output.write(contentsOf: chunk)
                onBytesDelta?(Int64(chunk.count))
            }
            return destURL
        }.value
    }

    // MARK: - DCIM Scanner (Newest-Folder-First) & RAW+JPG Pairing

    private struct PendingGroup {
        var stem: String
        var folderKey: String
        var date: Date?
        var jpg: PhotoResource?
        var raw: PhotoResource?
        var video: PhotoResource?
    }

    private static func scanFolderNewestFirst(
        rootURL: URL,
        onPartialReady: (@Sendable ([CameraPhotoItem]) -> Void)?
    ) throws -> [CameraPhotoItem] {
        let fm = FileManager.default
        var scanRoot = rootURL
        if let children = try? fm.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            if let dcim = children.first(where: { $0.lastPathComponent.lowercased() == "dcim" }),
               (try? dcim.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                scanRoot = dcim
            }
        }

        // Order top-level DCIM subdirectories DESCENDING (e.g. 102_PANA -> 101_PANA -> 100_PANA)
        // so the newest camera folder is scanned and displayed FIRST!
        let topEntries = (try? fm.contentsOfDirectory(
            at: scanRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        var subdirs: [URL] = []
        var rootFiles: [URL] = []
        for entry in topEntries {
            let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            if isDir {
                subdirs.append(entry)
            } else {
                rootFiles.append(entry)
            }
        }
        subdirs.sort { lhs, rhs in
            let lName = lhs.lastPathComponent.uppercased()
            let rName = rhs.lastPathComponent.uppercased()
            if lName != rName { return lName > rName }
            let ld = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rd = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return ld > rd
        }

        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .fileSizeKey,
            .creationDateKey,
            .contentModificationDateKey
        ]

        var groups: [String: PendingGroup] = [:]

        func ingest(fileURL: URL) {
            guard let values = try? fileURL.resourceValues(forKeys: keys),
                  values.isRegularFile == true else {
                return
            }
            let filename = fileURL.lastPathComponent
            if filename.hasPrefix("._") { return }

            let ext = fileURL.pathExtension.uppercased()
            guard ext == "JPG" || ext == "JPEG" || ext == "RW2" || ext == "DNG" || ext == "MP4" || ext == "MOV" else {
                return
            }

            let stem = (filename as NSString).deletingPathExtension.uppercased()
            let folderKey = fileURL.deletingLastPathComponent().lastPathComponent.uppercased()
            let groupKey = "\(folderKey)/\(stem)"
            let size = Int64(values.fileSize ?? 0)
            let fileDate = values.creationDate ?? values.contentModificationDate

            let resource = PhotoResource(
                url: fileURL,
                filename: filename,
                fileSize: size,
                mimeType: nil,
                panasonicProfile: nil
            )

            var entry = groups[groupKey] ?? PendingGroup(stem: stem, folderKey: folderKey, date: fileDate)
            if entry.date == nil { entry.date = fileDate }

            switch ext {
            case "JPG", "JPEG":
                entry.jpg = resource
            case "RW2", "DNG":
                entry.raw = resource
            case "MP4", "MOV":
                entry.video = resource
            default:
                break
            }
            groups[groupKey] = entry
        }

        // Scan newest folders first, emitting immediately after each folder if multiple folders exist
        for (idx, dir) in subdirs.enumerated() {
            if let enumerator = fm.enumerator(
                at: dir,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) {
                for case let fileURL as URL in enumerator {
                    ingest(fileURL: fileURL)
                }
            }
            if subdirs.count > 1 && idx < subdirs.count - 1 && !groups.isEmpty {
                onPartialReady?(buildSortedItems(from: groups))
            }
        }

        for fileURL in rootFiles {
            ingest(fileURL: fileURL)
        }

        return buildSortedItems(from: groups)
    }

    private static func buildSortedItems(from groups: [String: PendingGroup]) -> [CameraPhotoItem] {
        var results: [CameraPhotoItem] = []
        results.reserveCapacity(groups.count)

        for (key, group) in groups {
            let format: PhotoMediaFormat
            if group.jpg != nil && group.raw != nil {
                format = .rawPlusJpg
            } else if group.raw != nil {
                format = .raw
            } else if group.jpg != nil {
                format = .jpg
            } else if group.video != nil {
                format = .video
            } else {
                continue
            }

            let primaryName = group.jpg?.filename ?? group.raw?.filename ?? group.video?.filename ?? group.stem
            results.append(
                CameraPhotoItem(
                    id: "usbvol:\(key)",
                    title: group.stem,
                    primaryFilename: primaryName,
                    captureDate: group.date,
                    format: format,
                    linkType: .usbStorage,
                    jpgResource: group.jpg,
                    rawResource: group.raw,
                    thumbnailResource: group.jpg ?? group.raw,
                    previewResource: group.jpg ?? group.raw,
                    videoResource: group.video
                )
            )
        }

        results.sort { lhs, rhs in
            if let ld = lhs.captureDate, let rd = rhs.captureDate, ld != rd {
                return ld > rd
            }
            if (lhs.captureDate != nil) != (rhs.captureDate != nil) {
                return lhs.captureDate != nil
            }
            return lhs.id > rhs.id
        }
        return results
    }

    private func currentRootURL() -> URL? {
        lock.withLock { _rootURL }
    }

    private func releaseCurrentScope() {
        let (url, hadScope): (URL?, Bool) = lock.withLock {
            let u = _rootURL
            let s = _hasSecurityScope
            _rootURL = nil
            _hasSecurityScope = false
            return (u, s)
        }

        if hadScope, let url {
            url.stopAccessingSecurityScopedResource()
        }
    }

    private func updateState(_ newState: CameraConnectionState) {
        let callback = lock.withLock { () -> (@Sendable (CameraConnectionState) -> Void)? in
            _state = newState
            return onStateChange
        }
        callback?(newState)
    }
}
