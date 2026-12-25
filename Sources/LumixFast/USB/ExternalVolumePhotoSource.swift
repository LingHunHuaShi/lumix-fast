@preconcurrency import AVFoundation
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
    // Bound concurrent USB Mass Storage header reads to 4 (64KB/80KB reads + multi-core decode),
    // and preempt lower-priority work synchronously whenever preview or transfer is active!
    private let demandController = PriorityDemandController()
    private let thumbPool: PriorityPermitPool
    private let previewPool: PriorityPermitPool
    private let thumbCoalescer = InFlightImageCoalescer()
    private let previewCoalescer = InFlightImageCoalescer()
    private var legacyPreviewDemandToken: UUID?
    private var loggedThumbCount = 0
    private var _state: CameraConnectionState = .disconnected(reason: L10n.tr("source.usb_storage.initial_disconnected"))
    private var _rootURL: URL?
    private var _hasSecurityScope = false
    private var _items: [CameraPhotoItem] = []

    public var cachedCatalogItems: [CameraPhotoItem] {
        lock.withLock { _items }
    }

    public var currentState: CameraConnectionState {
        get async {
            lock.withLock { _state }
        }
    }

    public init() {
        self.thumbPool = PriorityPermitPool(value: 4, demandController: demandController)
        self.previewPool = PriorityPermitPool(value: 2, demandController: demandController)
    }

    deinit {
        releaseCurrentScope()
    }

    /// Mounts a user-selected folder URL immediately without blocking on directory traversal,
    /// allowing the gallery to appear right away and stream shimmer placeholders into real items.
    public func mountFolder(url: URL) {
        thumbCoalescer.cancelAll(below: .activeTransfer)
        previewCoalescer.cancelAll(below: .activeTransfer)
        releaseCurrentScope()

        let started = url.startAccessingSecurityScopedResource()
        lock.withLock {
            _rootURL = url
            _hasSecurityScope = started
            _items = []
        }

        DebugLogger.shared.info("USBStorage", "已挂载外置目录: \(url.lastPathComponent) (securityScope=\(started))")
        let status = CameraDeviceStatus(
            linkType: .usbStorage,
            modelName: L10n.tr("source.usb_storage.model_name"),
            friendlyName: url.lastPathComponent,
            firmwareVersion: nil,
            batteryText: nil,
            currentSlot: nil,
            sd1Inserted: true,
            sd2Inserted: false,
            totalContentCount: nil,
            endpointDescription: url.path
        )
        updateState(.connected(status))
    }

    /// Attaches a user-selected folder URL (from `UIDocumentPickerViewController` with `.folder` UTType)
    /// and immediately scans photos.
    public func attachFolder(url: URL) async throws -> [CameraPhotoItem] {
        mountFolder(url: url)
        return try await refreshPhotoList()
    }

    public func connect() async throws {
        guard currentRootURL() != nil else {
            updateState(.disconnected(reason: L10n.tr("source.usb_storage.pick_folder_prompt")))
            throw CameraSourceError.notConnected
        }
        _ = try await refreshPhotoList()
    }

    public func disconnect() async {
        thumbCoalescer.cancelAll(below: .activeTransfer)
        previewCoalescer.cancelAll(below: .activeTransfer)
        releaseCurrentScope()
        lock.withLock {
            _items = []
        }
        updateState(.disconnected(reason: L10n.tr("source.usb_storage.unmounted")))
    }

    public func switchSDSlot(_ slot: SDSlot) async throws {
        throw CameraSourceError.unsupportedOperation(L10n.tr("error.usb_storage.switch_slot"))
    }

    public func refreshPhotoList() async throws -> [CameraPhotoItem] {
        guard let rootURL = currentRootURL() else {
            throw CameraSourceError.notConnected
        }

        onLoadingProgress?(
            CatalogLoadingProgress(isLoading: true, loadedCount: 0, totalCount: nil, message: L10n.tr("source.usb_storage.scanning_latest"))
        )
        defer { onLoadingProgress?(.idle) }

        final class TotalCountBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _value: Int?
            func set(_ v: Int?) { lock.withLock { _value = v } }
            func get() -> Int? { lock.withLock { _value } }
        }

        let knownTotal = TotalCountBox()
        let progressCb = onLoadingProgress
        let itemsCb = onItemsUpdated

        let items = try await Task.detached(priority: .userInitiated) {
            try Self.scanFolderNewestFirst(
                rootURL: rootURL,
                onTotalCountKnown: { total in
                    knownTotal.set(total > 0 ? total : nil)
                    progressCb?(
                        CatalogLoadingProgress(
                            isLoading: true,
                            loadedCount: 0,
                            totalCount: total > 0 ? total : nil,
                            message: L10n.tr("source.usb_storage.scanning_latest")
                        )
                    )
                },
                onPartialReady: { partial in
                    itemsCb?(partial)
                    progressCb?(
                        CatalogLoadingProgress(
                            isLoading: true,
                            loadedCount: partial.count,
                            totalCount: knownTotal.get(),
                            message: nil
                        )
                    )
                }
            )
        }.value

        let existingStatus: CameraDeviceStatus? = lock.withLock {
            _items = items
            if case .connected(let status) = _state {
                return status
            }
            return nil
        }

        let status = CameraDeviceStatus(
            linkType: .usbStorage,
            modelName: existingStatus?.modelName ?? L10n.tr("source.usb_storage.model_name"),
            friendlyName: existingStatus?.friendlyName ?? rootURL.lastPathComponent,
            firmwareVersion: existingStatus?.firmwareVersion,
            batteryText: existingStatus?.batteryText,
            currentSlot: existingStatus?.currentSlot,
            sd1Inserted: existingStatus?.sd1Inserted ?? true,
            sd2Inserted: existingStatus?.sd2Inserted ?? false,
            totalContentCount: items.count,
            endpointDescription: existingStatus?.endpointDescription ?? rootURL.path
        )
        updateState(.connected(status))

        DebugLogger.shared.info("USBStorage", "外置目录扫描完成(新->旧): 共 \(items.count) 项")
        onItemsUpdated?(items)
        return items
    }

    public func setPreviewPriorityActive(_ active: Bool) {
        let tokenToEnd: UUID? = lock.withLock {
            if active {
                if legacyPreviewDemandToken == nil {
                    legacyPreviewDemandToken = beginDemand(.preview)
                }
                return nil
            } else {
                let t = legacyPreviewDemandToken
                legacyPreviewDemandToken = nil
                return t
            }
        }
        if let tokenToEnd {
            endDemand(tokenToEnd)
        }
    }

    @discardableResult
    public func beginDemand(_ kind: CameraDemandKind) -> UUID {
        let token = demandController.beginDemand(kind)
        if kind == .transfer {
            thumbCoalescer.cancelAll(below: .activeTransfer)
            previewCoalescer.cancelAll(below: .activeTransfer)
        } else if kind == .preview {
            thumbCoalescer.cancelAll(below: .activePreview)
        } else if kind == .scrolling {
            thumbCoalescer.cancelAll(below: .visibleThumbnail)
        }
        return token
    }

    public func endDemand(_ token: UUID) {
        demandController.endDemand(token)
    }

    public func loadThumbnailImage(for item: CameraPhotoItem, highPriority: Bool) async throws -> UIImage {
        let priority: CameraWorkPriority = highPriority ? .visibleThumbnail : .thumbnailPrefetch
        let key = item.dedupKey

        return try await thumbCoalescer.load(
            key: key,
            priority: priority,
            onPromote: { [weak self] newPrio in
                self?.thumbPool.promote(key: key, to: newPrio)
            }
        ) { [weak self] in
            guard let self else { throw CameraSourceError.cancelled }
            let effectivePriority = try await self.thumbPool.acquire(priority: priority, key: key)
            defer { self.thumbPool.release() }

            self.demandController.beginActivity(priority: effectivePriority)
            defer { self.demandController.endActivity(priority: effectivePriority) }

            let targetURL = item.rawResource?.url ?? item.jpgResource?.url
            if targetURL == nil, let videoURL = item.videoResource?.url {
                if let videoThumb = await Self.extractVideoThumbnail(
                    from: videoURL,
                    maxPixelSize: ThumbnailTier.listMaxPixelSize
                ) {
                    return videoThumb
                }
                throw CameraSourceError.resourceUnavailable(item.primaryFilename)
            }
            guard let targetURL else {
                throw CameraSourceError.resourceUnavailable(item.primaryFilename)
            }
            let t0 = Date()
            let prio: TaskPriority = effectivePriority >= .visibleThumbnail ? .userInitiated : .utility
            let result: (image: UIImage, methodTag: String, exifOrientation: Int) = try await Task.detached(priority: prio) {
                try Task.checkCancellation()
                // Tier 1 (List Grid): read ONLY first 64 KB (JPG) or ~80 KB (RW2 Tag 0x002E)!
                if let extracted = ImageThumbnailCache.extractFastListThumbnail(
                    fromFileURL: targetURL,
                    maxPixelSize: ThumbnailTier.listMaxPixelSize
                ) {
                    return extracted
                }
                throw CameraSourceError.resourceUnavailable(item.primaryFilename)
            }.value

            let n = self.lock.withLock { () -> Int in
                self.loggedThumbCount += 1
                return self.loggedThumbCount
            }
            if n <= 5 || n % 25 == 0 {
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                let w = result.image.cgImage?.width ?? Int(result.image.size.width)
                let h = result.image.cgImage?.height ?? Int(result.image.size.height)
                DebugLogger.shared.info("Perf", "USB目录 缩略图 #\(n) \(targetURL.lastPathComponent): \(w)x\(h), \(ms) ms (\(result.methodTag),orient=\(result.exifOrientation))")
            }
            return result.image
        }
    }

    public func loadPreviewImage(for item: CameraPhotoItem) async throws -> UIImage {
        try await loadPreviewImage(for: item, priority: .activePreview)
    }

    public func loadPreviewImage(for item: CameraPhotoItem, priority: CameraWorkPriority) async throws -> UIImage {
        let key = item.dedupKey
        if priority == .activePreview {
            previewCoalescer.cancelAll(below: .activePreview, excludingKey: key)
        }

        return try await previewCoalescer.load(
            key: key,
            priority: priority,
            onPromote: { [weak self] newPrio in
                self?.previewPool.promote(key: key, to: newPrio)
            }
        ) { [weak self] in
            guard let self else { throw CameraSourceError.cancelled }
            let effectivePriority = try await self.previewPool.acquire(priority: priority, key: key)
            defer { self.previewPool.release() }

            self.demandController.beginActivity(priority: effectivePriority)
            defer { self.demandController.endActivity(priority: effectivePriority) }

            let rawURL = item.rawResource?.url
            let jpgURL = item.jpgResource?.url
            if rawURL == nil && jpgURL == nil, let videoURL = item.videoResource?.url {
                if let videoPreview = await Self.extractVideoThumbnail(
                    from: videoURL,
                    maxPixelSize: ThumbnailTier.previewMaxPixelSize
                ) {
                    return videoPreview
                }
                throw CameraSourceError.resourceUnavailable(item.primaryFilename)
            }
            guard rawURL != nil || jpgURL != nil else {
                throw CameraSourceError.resourceUnavailable(item.primaryFilename)
            }
            let t0 = Date()
            let taskPrio: TaskPriority = effectivePriority >= .activePreview ? .userInitiated : .utility
            let result: (image: UIImage, methodTag: String) = try await Task.detached(priority: taskPrio) {
                try Task.checkCancellation()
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
            let w = Int(result.image.size.width * result.image.scale)
            let h = Int(result.image.size.height * result.image.scale)
            let laneTag = (effectivePriority == .activePreview) ? "预览" : "预热"
            DebugLogger.shared.info("Perf", "USB目录 \(laneTag) \(item.primaryFilename): \(w)x\(h), \(ms) ms (\(result.methodTag))")
            return result.image
        }
    }

    public func loadThumbnailData(for item: CameraPhotoItem, highPriority: Bool) async throws -> Data {
        if item.jpgResource?.url == nil && item.rawResource?.url == nil, let videoURL = item.videoResource?.url {
            if let img = await Self.extractVideoThumbnail(from: videoURL, maxPixelSize: ThumbnailTier.listMaxPixelSize),
               let data = img.jpegData(compressionQuality: 0.82) {
                return data
            }
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }
        let targetURL = item.jpgResource?.url ?? item.rawResource?.url
        guard let targetURL else {
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }
        let prio: TaskPriority = highPriority ? .userInitiated : .utility
        return try await Task.detached(priority: prio) {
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
        if item.jpgResource?.url == nil && item.rawResource?.url == nil, let videoURL = item.videoResource?.url {
            if let img = await Self.extractVideoThumbnail(from: videoURL, maxPixelSize: ThumbnailTier.previewMaxPixelSize),
               let data = img.jpegData(compressionQuality: 0.85) {
                return data
            }
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }
        let targetURL = item.jpgResource?.url ?? item.rawResource?.url
        guard let targetURL else {
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }
        return try await Task.detached(priority: .userInitiated) {
            if let previewData = ImageThumbnailCache.extractThumbnailData(
                fromFileURL: targetURL,
                maxPixelSize: ThumbnailTier.previewMaxPixelSize
            ) {
                return previewData
            }
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }.value
    }

    private static func extractVideoThumbnail(from url: URL, maxPixelSize: Int) async -> UIImage? {
        await withCheckedContinuation { continuation in
            final class Holder: @unchecked Sendable {
                let lock = NSLock()
                var resumed = false
                var generator: AVAssetImageGenerator?
            }
            let holder = Holder()
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
            holder.generator = generator

            generator.generateCGImageAsynchronously(for: .zero) { cgImage, _, _ in
                let shouldResume = holder.lock.withLock { () -> Bool in
                    guard !holder.resumed else { return false }
                    holder.resumed = true
                    holder.generator = nil
                    return true
                }
                guard shouldResume else { return }
                continuation.resume(returning: cgImage.map { UIImage(cgImage: $0) })
            }
        }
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

        // Stream-copy into local temp files using a zero-alloc 4 MB POSIX buffer so PHPhotoLibrary can
        // zero-copy APFS-move them cleanly even if the user unplugs USB, while giving true MB/s telemetry.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LumixFastUSBStage", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        var jpgURL: URL?
        var jpgName: String?
        var rawURL: URL?
        var rawName: String?
        var videoURL: URL?
        var videoName: String?

        do {
            if wantJPG, let res = item.jpgResource, let src = res.url {
                jpgURL = try await FastFileStreamer.streamCopy(
                    from: src,
                    into: tempDir,
                    fileExtension: "JPG",
                    onBytesDelta: onBytesProgress
                )
                jpgName = res.filename
            }
            if wantRAW, let res = item.rawResource, let src = res.url {
                let ext = (res.filename as NSString).pathExtension
                rawURL = try await FastFileStreamer.streamCopy(
                    from: src,
                    into: tempDir,
                    fileExtension: ext.isEmpty ? "RW2" : ext,
                    onBytesDelta: onBytesProgress
                )
                rawName = res.filename
            }
            if jpgURL == nil && rawURL == nil, let res = item.videoResource, let src = res.url {
                let ext = (res.filename as NSString).pathExtension
                videoURL = try await FastFileStreamer.streamCopy(
                    from: src,
                    into: tempDir,
                    fileExtension: ext.isEmpty ? "MP4" : ext,
                    onBytesDelta: onBytesProgress
                )
                videoName = res.filename
            }
        } catch {
            for orphan in [jpgURL, rawURL, videoURL].compactMap({ $0 }) {
                try? FileManager.default.removeItem(at: orphan)
            }
            throw error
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
        onTotalCountKnown: (@Sendable (Int) -> Void)?,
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

        let supportedExts: Set<String> = ["JPG", "JPEG", "RW2", "DNG", "MP4", "MOV"]

        func isSupportedMedia(_ url: URL) -> Bool {
            let name = url.lastPathComponent
            if name.hasPrefix("._") { return false }
            return supportedExts.contains(url.pathExtension.uppercased())
        }

        func sortFoldersDescending(_ dirs: [URL]) -> [URL] {
            dirs.sorted { lhs, rhs in
                let lName = lhs.lastPathComponent.uppercased()
                let rName = rhs.lastPathComponent.uppercased()
                if lName != rName { return lName > rName }
                let ld = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rd = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return ld > rd
            }
        }

        func sortFilesDescending(_ urls: [URL]) -> [URL] {
            urls.sorted { lhs, rhs in
                let lName = lhs.lastPathComponent.uppercased()
                let rName = rhs.lastPathComponent.uppercased()
                let lStem = (lName as NSString).deletingPathExtension
                let rStem = (rName as NSString).deletingPathExtension
                if lStem != rStem { return lStem > rStem }
                return lName > rName
            }
        }

        // Collect all media URLs grouped by folder in descending folder + descending (stem, filename) order
        var orderedFolders: [(folderKey: String, urls: [URL])] = []
        let dirKeys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey]

        func collectFolder(_ dir: URL, depth: Int) throws {
            try Task.checkCancellation()
            let entries = (try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: dirKeys,
                options: [.skipsHiddenFiles]
            )) ?? []

            var subdirs: [URL] = []
            var files: [URL] = []
            for entry in entries {
                let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                if isDir {
                    if depth < 4 {
                        subdirs.append(entry)
                    }
                } else if isSupportedMedia(entry) {
                    files.append(entry)
                }
            }

            if !subdirs.isEmpty {
                for sub in sortFoldersDescending(subdirs) {
                    try collectFolder(sub, depth: depth + 1)
                }
            }
            if !files.isEmpty {
                orderedFolders.append((
                    folderKey: dir.lastPathComponent.uppercased(),
                    urls: sortFilesDescending(files)
                ))
            }
        }

        try collectFolder(scanRoot, depth: 0)

        // Quickly count distinct (folderKey, stem) pairs before per-file stat syscalls so the UI lays out exact placeholders immediately.
        var stemSet = Set<String>()
        for folder in orderedFolders {
            for url in folder.urls {
                let stem = (url.lastPathComponent as NSString).deletingPathExtension.uppercased()
                stemSet.insert("\(folder.folderKey)/\(stem)")
            }
        }
        let totalStems = stemSet.count
        onTotalCountKnown?(totalStems)

        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .fileSizeKey,
            .creationDateKey,
            .contentModificationDateKey
        ]

        var groups: [String: PendingGroup] = [:]
        groups.reserveCapacity(totalStems)

        func ingest(fileURL: URL, folderKey: String, stem: String, groupKey: String) {
            guard let values = try? fileURL.resourceValues(forKeys: keys),
                  values.isRegularFile == true else {
                return
            }
            let filename = fileURL.lastPathComponent
            let ext = fileURL.pathExtension.uppercased()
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

        var currentGroupKey: String?
        var completedStems = 0
        var lastEmittedCount = 0
        var lastEmitTime = Date()
        var visited = 0

        for folder in orderedFolders {
            for fileURL in folder.urls {
                visited += 1
                if visited % 128 == 0 {
                    try Task.checkCancellation()
                }
                let stem = (fileURL.lastPathComponent as NSString).deletingPathExtension.uppercased()
                let groupKey = "\(folder.folderKey)/\(stem)"

                if let prev = currentGroupKey, prev != groupKey {
                    completedStems += 1
                    let shouldEmitFirst = (lastEmittedCount == 0 && completedStems >= 20)
                    let shouldEmitNext = (lastEmittedCount > 0
                        && (completedStems - lastEmittedCount) >= 100
                        && Date().timeIntervalSince(lastEmitTime) >= 0.12)
                    if shouldEmitFirst || shouldEmitNext {
                        onPartialReady?(buildSortedItems(from: groups))
                        lastEmittedCount = completedStems
                        lastEmitTime = Date()
                    }
                }
                currentGroupKey = groupKey
                ingest(fileURL: fileURL, folderKey: folder.folderKey, stem: stem, groupKey: groupKey)
            }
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
                    thumbnailResource: group.jpg ?? group.raw ?? group.video,
                    previewResource: group.jpg ?? group.raw ?? group.video,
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
