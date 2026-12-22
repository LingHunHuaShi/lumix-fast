import Foundation
@preconcurrency import ImageCaptureCore
import UIKit

/// Automatic USB-C `CameraPhotoSource` powered by Apple's `ImageCaptureCore`.
/// Automatically discovers both:
/// - Panasonic Lumix cameras connected in `PC(Storage)` mode (with `USB Power Supply = OFF`), and
/// - USB-C UHS-II SD card readers plugged into USB-C iPhones.
///
/// Strictly follows iOS 17/18+ `ImageCaptureCore` & Swift 6 concurrency rules:
/// - Sets combined `ICDeviceTypeMask.camera | ICDeviceLocationTypeMask.local`.
/// - Implements all 13 `@required` `ICDeviceDelegate` + `ICCameraDeviceDelegate` methods as `nonisolated`.
/// - Expands `file.pairedRawImage` AND merges top-level `JPG` + `RW2` by `folder/stem`.
/// - Limits thumbnail fetches to 3 concurrent requests via `AsyncSemaphore`.
/// - Streams full-resolution files directly to temp storage via `ICCameraFile.requestDownload(options:completion:)`.
public final class USBPTPCameraSource: NSObject, CameraPhotoSource, @unchecked Sendable {
    public let linkType: CameraLinkType = .usbPTP

    public var onStateChange: (@Sendable (CameraConnectionState) -> Void)?
    public var onItemsUpdated: (@Sendable ([CameraPhotoItem]) -> Void)?
    public var onLoadingProgress: (@Sendable (CatalogLoadingProgress) -> Void)?

    private let lock = NSLock()
    // Bound concurrent USB thumbnail reads so neither ImageCaptureCore XPC nor USB MSC thrashes,
    // and pause list thumbnails immediately when full-screen preview or batch import is active!
    private let thumbSemaphore = AsyncSemaphore(value: 3)
    private let previewSemaphore = AsyncSemaphore(value: 2)
    private let thumbPauseGate = AsyncPauseGate()
    private var loggedThumbCount = 0

    private var _state: CameraConnectionState = .disconnected(reason: "插上 USB-C 读卡器或 PC(Storage) 模式的 Lumix 相机后点击扫描")
    private var browser: ICDeviceBrowser?
    private var discoveredDevices: [ICCameraDevice] = []
    private var activeDevice: ICCameraDevice?
    private var filesByID: [String: ICCameraFile] = [:]
    private var currentItems: [CameraPhotoItem] = []

    private var connectContinuation: CheckedContinuation<Void, Error>?
    private var catalogReadyContinuation: CheckedContinuation<[CameraPhotoItem], Error>?
    private var activeProgresses: [UUID: Progress] = [:]
    private var isCatalogReady = false
    private var lastIncrementalEmit = Date.distantPast

    public var currentState: CameraConnectionState {
        get async {
            lock.withLock { _state }
        }
    }

    public override init() {
        super.init()
    }

    deinit {
        browser?.stop()
    }

    // MARK: - CameraPhotoSource

    public func connect() async throws {
        await disconnect()
        updateState(.discovering)
        DebugLogger.shared.info("USBAuto", "启动 ImageCaptureCore 自动设备扫描...")

        let devBrowser = ICDeviceBrowser()
        devBrowser.delegate = self
        let combinedMask = ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue
        devBrowser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: combinedMask) ?? .camera

        let existingAuth = devBrowser.contentsAuthorizationStatus
        DebugLogger.shared.info("USBAuto", "初始 contentsAuthorizationStatus = \(existingAuth.rawValue)")

        lock.withLock {
            browser = devBrowser
            isCatalogReady = false
        }

        let finalAuth: ICAuthorizationStatus
        if existingAuth == .authorized {
            finalAuth = existingAuth
        } else {
            finalAuth = await requestContentsAuth()
            DebugLogger.shared.info("USBAuto", "请求后 contentsAuthorizationStatus = \(finalAuth.rawValue)")
        }

        if finalAuth == .denied || finalAuth == .restricted {
            let msg = "未获得外接相机/存储访问权限，请在 iOS 设置中允许权限，或切到“USB 选目录”直接读取 SD 卡"
            updateState(.error(msg))
            throw CameraSourceError.protocolError(msg)
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.withLock {
                connectContinuation = continuation
            }

            DispatchQueue.main.async { [weak self] in
                self?.startBrowserOnMain()
            }

            // Timeout guard (10s) — guides user to External Volume picker if iOS 18 IC discovery lags
            DispatchQueue.global().asyncAfter(deadline: .now() + 10.0) { [weak self] in
                guard let self else { return }
                let pending = self.lock.withLock { () -> CheckedContinuation<Void, Error>? in
                    let p = self.connectContinuation
                    self.connectContinuation = nil
                    return p
                }
                if let pending {
                    let msg = "未自动发现 USB 相机/读卡器。请确认相机已设 PC(Storage)+关闭 USB 供电，或切到右侧“USB 选目录”直读"
                    self.updateState(.disconnected(reason: msg))
                    pending.resume(throwing: CameraSourceError.protocolError(msg))
                }
            }
        }
    }

    public func disconnect() async {
        let (devs, br, progresses, pendingConn, pendingCat) = lock.withLock {
            let ds = discoveredDevices.isEmpty ? (activeDevice.map { [$0] } ?? []) : discoveredDevices
            let b = browser
            let ps = Array(activeProgresses.values)
            discoveredDevices.removeAll()
            activeDevice = nil
            browser = nil
            activeProgresses.removeAll()
            filesByID.removeAll()
            currentItems.removeAll()
            isCatalogReady = false
            let pc = connectContinuation
            connectContinuation = nil
            let pcat = catalogReadyContinuation
            catalogReadyContinuation = nil
            return (ds, b, ps, pc, pcat)
        }

        for p in progresses { p.cancel() }
        pendingConn?.resume(throwing: CameraSourceError.cancelled)
        pendingCat?.resume(throwing: CameraSourceError.cancelled)

        for dev in devs {
            try? await dev.requestCloseSession()
        }
        br?.stop()
        onLoadingProgress?(.idle)
        updateState(.disconnected(reason: "已断开 USB 自动连接"))
    }

    public func switchSDSlot(_ slot: SDSlot) async throws {
        let target: ICCameraDevice? = lock.withLock {
            let idx = (slot == .sd1) ? 0 : 1
            guard idx < discoveredDevices.count else { return nil }
            let chosen = discoveredDevices[idx]
            activeDevice = chosen
            filesByID.removeAll()
            currentItems.removeAll()
            if let media = chosen.mediaFiles {
                for item in media {
                    if let file = item as? ICCameraFile {
                        indexFileLocked(file)
                    }
                }
            }
            isCatalogReady = true
            return chosen
        }

        guard let target else {
            throw CameraSourceError.unsupportedOperation("当前 USB 连接仅发现 1 个卷，如需切换另一张 SD 卡请在机身切换或使用读卡器")
        }
        DebugLogger.shared.info("USBAuto", "USB 自动切换卡槽 -> \(slot.rawValue) (\(target.name ?? "LUMIX"))")
        let rebuilt = rebuildPhotoItems()
        onItemsUpdated?(rebuilt)
    }

    public func refreshPhotoList() async throws -> [CameraPhotoItem] {
        let (ready, existing, hasDevice) = lock.withLock {
            (isCatalogReady, currentItems, activeDevice != nil)
        }

        guard hasDevice else {
            throw CameraSourceError.notConnected
        }

        if ready {
            let rebuilt = rebuildPhotoItems()
            onItemsUpdated?(rebuilt)
            return rebuilt
        }

        return try await withCheckedThrowingContinuation { continuation in
            let alreadyReadyItems: [CameraPhotoItem]? = lock.withLock {
                if isCatalogReady {
                    return currentItems
                }
                catalogReadyContinuation = continuation
                return nil
            }
            if let items = alreadyReadyItems {
                continuation.resume(returning: items)
                return
            }

            DispatchQueue.global().asyncAfter(deadline: .now() + 8.0) { [weak self] in
                guard let self else { return }
                let (pending, fallback) = self.lock.withLock { () -> (CheckedContinuation<[CameraPhotoItem], Error>?, [CameraPhotoItem]) in
                    let p = self.catalogReadyContinuation
                    self.catalogReadyContinuation = nil
                    return (p, self.currentItems)
                }
                pending?.resume(returning: fallback.isEmpty ? existing : fallback)
            }
        }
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

        guard let file = preferredICFile(for: item, preferJPG: true) else {
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }

        let t0 = Date()
        let filename = file.name ?? item.primaryFilename

        // Fast path (iOS 17+ Mass Storage — Lumix PC(Storage) & SD readers):
        // Request a direct kernel filesystem URL for the file (zero XPC image serialization!),
        // then read ONLY the first 64 KB for the embedded 160x120 EXIF thumbnail (~2-5ms!)
        // with deterministic IFD0 orientation applied so portrait shots are ALWAYS upright!
        if let fileURL = await requestDirectFileURL(for: file) {
            let prio: TaskPriority = highPriority ? .userInitiated : .utility
            let extracted: (image: UIImage, methodTag: String, exifOrientation: Int)? = await Task.detached(priority: prio) {
                let scoped = fileURL.startAccessingSecurityScopedResource()
                defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
                return ImageThumbnailCache.extractFastListThumbnail(
                    fromFileURL: fileURL,
                    maxPixelSize: ThumbnailTier.listMaxPixelSize
                )
            }.value

            if let extracted {
                logThumbPerf(
                    filename: filename,
                    image: extracted.image,
                    bytes: nil,
                    tag: "msc-\(extracted.methodTag),orient=\(extracted.exifOrientation)",
                    since: t0
                )
                return extracted.image
            }
        }

        // Fallback (pure PTP cameras): pass `options: nil` so ImageCaptureCore returns native fast GetThumb (~10 KB)
        // WITHOUT reading or downsampling the full 10-30 MB file, and apply `file.orientation` from IC!
        let data = try await fetchICThumbnailData(for: file, options: nil, fallbackName: item.primaryFilename)
        let icOrientation = Int(file.orientation.rawValue)
        let img = await Task.detached(priority: highPriority ? .userInitiated : .utility) {
            ImageThumbnailCache.decodeImage(
                from: data,
                maxPixelSize: ThumbnailTier.listMaxPixelSize,
                fallbackEXIFOrientation: icOrientation
            )
        }.value
        guard let img else { throw CameraSourceError.resourceUnavailable(item.primaryFilename) }
        logThumbPerf(filename: filename, image: img, bytes: data.count, tag: "ic-getthumb,orient=\(icOrientation)", since: t0)
        return img
    }

    public func loadPreviewImage(for item: CameraPhotoItem) async throws -> UIImage {
        try await previewSemaphore.acquire(highPriority: true)
        defer {
            Task { await previewSemaphore.release() }
        }

        let jpgFile = icFile(for: item.jpgResource?.itemIdentifier)
        let rawFile = icFile(for: item.rawResource?.itemIdentifier)
        let fallbackFile = preferredICFile(for: item, preferJPG: true)
        guard fallbackFile != nil else {
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }

        let t0 = Date()

        // Fast path (iOS 17+ Mass Storage — Lumix PC(Storage) & SD readers):
        // 1) For RAW+JPG / RAW, grab `.RW2` direct URL and extract Lumix's embedded 1920x1280 JPEG preview (~20-40ms!)
        // 2) For pure JPG (or if RW2 lacks large preview), hardware-downsample `.JPG` directly to 1440px in-process!
        let rawURL = await (rawFile != nil ? requestDirectFileURL(for: rawFile!) : nil)
        let jpgURL = await (jpgFile != nil ? requestDirectFileURL(for: jpgFile!) : nil)

        if rawURL != nil || jpgURL != nil {
            let extracted: (image: UIImage, methodTag: String)? = await Task.detached(priority: .userInitiated) {
                let rawScoped = rawURL?.startAccessingSecurityScopedResource() ?? false
                let jpgScoped = jpgURL?.startAccessingSecurityScopedResource() ?? false
                defer {
                    if rawScoped, let rawURL { rawURL.stopAccessingSecurityScopedResource() }
                    if jpgScoped, let jpgURL { jpgURL.stopAccessingSecurityScopedResource() }
                }
                return ImageThumbnailCache.extractCrispPreview(
                    rawURL: rawURL,
                    jpgURL: jpgURL,
                    maxPixelSize: ThumbnailTier.previewMaxPixelSize
                )
            }.value

            if let extracted {
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                let w = extracted.image.cgImage?.width ?? Int(extracted.image.size.width)
                let h = extracted.image.cgImage?.height ?? Int(extracted.image.size.height)
                DebugLogger.shared.info("Perf", "USB自动 预览 \(item.primaryFilename): \(w)x\(h), \(ms) ms (msc-\(extracted.methodTag))")
                return extracted.image
            }
        }

        // Fallback (pure PTP): per Apple ICCameraItem.h, NEVER pass `.imageSourceShouldCache` alongside
        // `.imageSourceThumbnailMaxPixelSize` because ShouldCache forces IC to IGNORE MaxPixelSize!
        let targetFile = rawFile ?? fallbackFile!
        let options: [ICCameraItemThumbnailOption: Any] = [
            .imageSourceThumbnailMaxPixelSize: ThumbnailTier.previewMaxPixelSize
        ]
        let data = try await fetchICThumbnailData(for: targetFile, options: options, fallbackName: item.primaryFilename)
        let icOrientation = Int(targetFile.orientation.rawValue)
        let img = await Task.detached(priority: .userInitiated) {
            ImageThumbnailCache.decodeImage(
                from: data,
                maxPixelSize: ThumbnailTier.previewMaxPixelSize,
                fallbackEXIFOrientation: icOrientation
            )
        }.value
        guard let img else { throw CameraSourceError.resourceUnavailable(item.primaryFilename) }
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        let w = img.cgImage?.width ?? Int(img.size.width)
        let h = img.cgImage?.height ?? Int(img.size.height)
        DebugLogger.shared.info("Perf", "USB自动 预览 \(targetFile.name ?? item.primaryFilename): \(w)x\(h), \(data.count / 1024) KB, \(ms) ms (ic-1440)")
        return img
    }

    public func loadThumbnailData(for item: CameraPhotoItem, highPriority: Bool) async throws -> Data {
        try await thumbPauseGate.waitIfPaused()
        try await thumbSemaphore.acquire(highPriority: highPriority)
        defer {
            Task { await thumbSemaphore.release() }
        }
        guard let file = preferredICFile(for: item, preferJPG: true) else {
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }
        return try await fetchICThumbnailData(for: file, options: nil, fallbackName: item.primaryFilename)
    }

    public func loadPreviewData(for item: CameraPhotoItem) async throws -> Data {
        try await previewSemaphore.acquire(highPriority: true)
        defer {
            Task { await previewSemaphore.release() }
        }
        guard let file = preferredICFile(for: item, preferJPG: true) else {
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }
        let options: [ICCameraItemThumbnailOption: Any] = [
            .imageSourceThumbnailMaxPixelSize: ThumbnailTier.previewMaxPixelSize
        ]
        return try await fetchICThumbnailData(for: file, options: options, fallbackName: item.primaryFilename)
    }

    private func requestDirectFileURL(for file: ICCameraFile) async -> URL? {
        await withCheckedContinuation { continuation in
            file.requestSecurityScopedURL { url, _ in
                continuation.resume(returning: url)
            }
        }
    }

    private func fetchICThumbnailData(
        for file: ICCameraFile,
        options: [ICCameraItemThumbnailOption: Any]?,
        fallbackName: String
    ) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            file.requestThumbnailData(options: options) { data, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(
                        throwing: error ?? CameraSourceError.resourceUnavailable(fallbackName)
                    )
                }
            }
        }
    }

    private func logThumbPerf(filename: String, image: UIImage, bytes: Int?, tag: String, since t0: Date) {
        let n = lock.withLock { () -> Int in
            loggedThumbCount += 1
            return loggedThumbCount
        }
        if n <= 5 || n % 25 == 0 {
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            let w = image.cgImage?.width ?? Int(image.size.width)
            let h = image.cgImage?.height ?? Int(image.size.height)
            let sizePart = bytes.map { ", \($0 / 1024) KB" } ?? ""
            DebugLogger.shared.info("Perf", "USB自动 缩略图 #\(n) \(filename): \(w)x\(h)\(sizePart), \(ms) ms (\(tag))")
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

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LumixFastUSBDownloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        var jpgURL: URL?
        var jpgName: String?
        var rawURL: URL?
        var rawName: String?
        var videoURL: URL?
        var videoName: String?

        if wantJPG, let res = item.jpgResource, let file = icFile(for: res.itemIdentifier) {
            jpgURL = try await downloadICFile(file, into: tempDir, onBytesDelta: onBytesProgress)
            jpgName = res.filename
        }
        if wantRAW, let res = item.rawResource, let file = icFile(for: res.itemIdentifier) {
            rawURL = try await downloadICFile(file, into: tempDir, onBytesDelta: onBytesProgress)
            rawName = res.filename
        }
        if jpgURL == nil && rawURL == nil, let res = item.videoResource, let file = icFile(for: res.itemIdentifier) {
            videoURL = try await downloadICFile(file, into: tempDir, onBytesDelta: onBytesProgress)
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

    // MARK: - Modern Streaming Download (`ICCameraFile.requestDownload`)

    private func downloadICFile(
        _ file: ICCameraFile,
        into directory: URL,
        onBytesDelta: (@Sendable (Int64) -> Void)?
    ) async throws -> URL {
        let token = UUID()
        let safeBaseName = file.name ?? "file.bin"
        let uniqueFilename = "\(token.uuidString)_\(safeBaseName)"
        let expectedSize = Int64(file.fileSize)

        let options: [ICDownloadOption: Any] = [
            .downloadsDirectoryURL: directory,
            .saveAsFilename: uniqueFilename,
            .overwrite: true,
            .sidecarFiles: false
        ]

        let progressTracker = ProgressDeltaReporter(onBytesDelta: onBytesDelta)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let progress = file.requestDownload(options: options) { [weak self] savedNameOrPath, error in
                    self?.unregisterProgress(token)
                    progressTracker.invalidate()

                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let saved = savedNameOrPath, !saved.isEmpty else {
                        continuation.resume(throwing: CameraSourceError.downloadFailed("USB 下载未返回文件名"))
                        return
                    }
                    // Defensive path resolution across iOS versions (filename vs full path)
                    let resolvedURL: URL = saved.hasPrefix("/")
                        ? URL(fileURLWithPath: saved)
                        : directory.appendingPathComponent(saved)

                    if FileManager.default.fileExists(atPath: resolvedURL.path) {
                        progressTracker.reportFinalIfNeeded(expectedTotalBytes: expectedSize)
                        continuation.resume(returning: resolvedURL)
                    } else {
                        continuation.resume(
                            throwing: CameraSourceError.downloadFailed("USB 下载文件不存在: \(resolvedURL.lastPathComponent)")
                        )
                    }
                }

                if let progress {
                    self.registerProgress(progress, token: token)
                    progressTracker.observe(progress: progress, expectedTotalBytes: expectedSize)
                }
            }
        } onCancel: { [weak self] in
            self?.cancelProgress(token)
        }
    }

    private func registerProgress(_ progress: Progress, token: UUID) {
        lock.withLock {
            activeProgresses[token] = progress
        }
    }

    private func unregisterProgress(_ token: UUID) {
        _ = lock.withLock {
            activeProgresses.removeValue(forKey: token)
        }
    }

    private func cancelProgress(_ token: UUID) {
        let p = lock.withLock {
            activeProgresses.removeValue(forKey: token)
        }
        p?.cancel()
    }

    private func startBrowserOnMain() {
        let br = lock.withLock { browser }
        br?.start()
    }

    private func requestContentsAuth() async -> ICAuthorizationStatus {
        await withCheckedContinuation { continuation in
            let br = lock.withLock { browser }
            guard let br else {
                continuation.resume(returning: .notDetermined)
                return
            }
            br.requestContentsAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    // MARK: - Catalog Indexing & Dual-Insurance RAW+JPG Pairing

    private func indexFileLocked(_ file: ICCameraFile) {
        filesByID[fileKey(for: file)] = file
        // Also unwrap pairedRawImage so RW2 is never missed when iOS collapses RAW+JPG
        if let pairedRaw = file.pairedRawImage {
            filesByID[fileKey(for: pairedRaw)] = pairedRaw
        }
        if let sidecars = file.sidecarFiles {
            for sidecar in sidecars {
                if let sidecarFile = sidecar as? ICCameraFile {
                    filesByID[fileKey(for: sidecarFile)] = sidecarFile
                }
            }
        }
    }

    @discardableResult
    private func rebuildPhotoItems() -> [CameraPhotoItem] {
        let (allFiles, dev, devCount, slotIndex) = lock.withLock { () -> ([ICCameraFile], ICCameraDevice?, Int, Int?) in
            let idx = activeDevice.flatMap { cur in discoveredDevices.firstIndex(where: { $0 === cur }) }
            return (Array(filesByID.values), activeDevice, discoveredDevices.count, idx)
        }

        struct PendingGroup {
            var stem: String
            var date: Date?
            var jpg: PhotoResource?
            var raw: PhotoResource?
            var video: PhotoResource?
        }

        var groups: [String: PendingGroup] = [:]

        for file in allFiles {
            guard let name = file.name, !name.isEmpty, !name.hasPrefix("._") else { continue }
            let ext = (name as NSString).pathExtension.uppercased()
            guard ext == "JPG" || ext == "JPEG" || ext == "RW2" || ext == "DNG" || ext == "MP4" || ext == "MOV" else {
                continue
            }

            let fileID = fileKey(for: file)
            let stem = (name as NSString).deletingPathExtension.uppercased()
            let folder = file.parentFolder?.name?.uppercased() ?? "ROOT"
            let groupKey = "\(folder)/\(stem)"
            let date = file.creationDate ?? file.modificationDate

            let res = PhotoResource(
                url: nil,
                filename: name,
                fileSize: Int64(file.fileSize),
                mimeType: file.uti,
                panasonicProfile: nil,
                itemIdentifier: fileID
            )

            var entry = groups[groupKey] ?? PendingGroup(stem: stem, date: date)
            if entry.date == nil { entry.date = date }

            switch ext {
            case "JPG", "JPEG":
                entry.jpg = res
            case "RW2", "DNG":
                entry.raw = res
            case "MP4", "MOV":
                entry.video = res
            default:
                break
            }
            groups[groupKey] = entry
        }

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
                    id: "usbauto:\(key)",
                    title: group.stem,
                    primaryFilename: primaryName,
                    captureDate: group.date,
                    format: format,
                    linkType: .usbPTP,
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

        lock.withLock {
            currentItems = results
        }

        if let dev {
            let currentSlot: SDSlot? = (devCount > 1) ? ((slotIndex == 1) ? .sd2 : .sd1) : nil
            let status = CameraDeviceStatus(
                linkType: .usbPTP,
                modelName: dev.name ?? "USB 存储/相机",
                friendlyName: dev.name ?? "USB 存储/相机",
                firmwareVersion: nil,
                batteryText: dev.batteryLevelAvailable ? "\(dev.batteryLevel)%" : nil,
                currentSlot: currentSlot,
                sd1Inserted: true,
                sd2Inserted: devCount > 1,
                totalContentCount: results.count,
                endpointDescription: devCount > 1 ? "USB-C 双卡卷 (\(devCount))" : "USB-C ImageCapture"
            )
            updateState(.connected(status))
        }
        return results
    }

    private func fileKey(for file: ICCameraFile) -> String {
        let folder = file.parentFolder?.name ?? ""
        return "\(folder)/\(file.name ?? UUID().uuidString)|\(file.fileSize)"
    }

    private func icFile(for identifier: String?) -> ICCameraFile? {
        guard let identifier else { return nil }
        return lock.withLock { filesByID[identifier] }
    }

    private func preferredICFile(for item: CameraPhotoItem, preferJPG: Bool) -> ICCameraFile? {
        if preferJPG, let f = icFile(for: item.jpgResource?.itemIdentifier) { return f }
        if let f = icFile(for: item.rawResource?.itemIdentifier) { return f }
        if let f = icFile(for: item.jpgResource?.itemIdentifier) { return f }
        return icFile(for: item.videoResource?.itemIdentifier)
    }

    private func updateState(_ newState: CameraConnectionState) {
        let callback = lock.withLock { () -> (@Sendable (CameraConnectionState) -> Void)? in
            _state = newState
            return onStateChange
        }
        callback?(newState)
    }
}

// MARK: - ICDeviceBrowserDelegate & ICCameraDeviceDelegate (All 15 @required methods, Swift 6 nonisolated)

extension USBPTPCameraSource: ICDeviceBrowserDelegate, ICCameraDeviceDelegate {
    nonisolated public func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard let camera = device as? ICCameraDevice else { return }
        DebugLogger.shared.info("USBAuto", "自动发现 USB 设备: \(camera.name ?? "Unknown")")

        let (isNew, isPrimary) = lock.withLock { () -> (Bool, Bool) in
            if discoveredDevices.contains(where: { $0 === camera }) {
                return (false, activeDevice === camera)
            }
            discoveredDevices.append(camera)
            let primary = (activeDevice == nil)
            if primary {
                activeDevice = camera
            }
            return (true, primary)
        }

        guard isNew else { return }
        camera.delegate = self
        if isPrimary {
            updateState(.connecting(detail: "正在打开 USB 会话 (\(camera.name ?? "Camera"))..."))
        }
        // NOTE: On iOS ImageCaptureCore, calling the completion-handler variant does NOT invoke
        // delegate `device(_:didOpenSessionWithError:)`, so we MUST handle completion directly here!
        camera.requestOpenSession(options: nil) { [weak self] error in
            self?.handleOpenSessionResult(device: camera, error: error)
        }
    }

    nonisolated public func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        handleDeviceRemoval(device)
    }

    nonisolated public func didRemove(_ device: ICDevice) {
        handleDeviceRemoval(device)
    }

    private func handleDeviceRemoval(_ device: ICDevice) {
        let (isCurrent, progresses) = lock.withLock { () -> (Bool, [Progress]) in
            discoveredDevices.removeAll { $0 === device }
            let current = (activeDevice === device)
            let ps = current ? Array(activeProgresses.values) : []
            if current {
                activeDevice = nil
                activeProgresses.removeAll()
                filesByID.removeAll()
                currentItems.removeAll()
                isCatalogReady = false
            }
            return (current, ps)
        }

        if isCurrent {
            for p in progresses { p.cancel() }
            DebugLogger.shared.warn("USBAuto", "USB 设备已拔出: \(device.name ?? "")")
            updateState(.disconnected(reason: "USB 设备已断开"))
            onItemsUpdated?([])
        }
    }

    private func handleOpenSessionResult(device: ICDevice, error: (any Error)?) {
        let isPrimary = lock.withLock { activeDevice === device }
        if let error {
            DebugLogger.shared.error("USBAuto", "打开 USB 会话失败 (\(device.name ?? "")): \(error.localizedDescription)")
            guard isPrimary else { return }
            updateState(.error(error.localizedDescription))
            let pending = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                let p = connectContinuation
                connectContinuation = nil
                return p
            }
            pending?.resume(throwing: error)
            return
        }

        DebugLogger.shared.info("USBAuto", "USB 会话已打开: \(device.name ?? "")")
        let (devCount, slotIndex, activeName) = lock.withLock { () -> (Int, Int?, String?) in
            let idx = activeDevice.flatMap { cur in discoveredDevices.firstIndex(where: { $0 === cur }) }
            return (discoveredDevices.count, idx, activeDevice?.name)
        }
        let cam = device as? ICCameraDevice
        let battText: String? = cam.flatMap { $0.batteryLevelAvailable ? "\($0.batteryLevel)%" : nil }
        let currentSlot: SDSlot? = (devCount > 1) ? ((slotIndex == 1) ? .sd2 : .sd1) : nil
        let displayName = activeName ?? device.name ?? "USB 存储/相机"
        let status = CameraDeviceStatus(
            linkType: .usbPTP,
            modelName: displayName,
            friendlyName: displayName,
            firmwareVersion: nil,
            batteryText: battText,
            currentSlot: currentSlot,
            sd1Inserted: true,
            sd2Inserted: devCount > 1,
            totalContentCount: nil,
            endpointDescription: devCount > 1 ? "USB-C 双卡卷 (\(devCount))" : "USB-C ImageCapture"
        )
        updateState(.connected(status))

        let pending = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            let p = connectContinuation
            connectContinuation = nil
            return p
        }
        pending?.resume()
    }

    nonisolated public func device(_ device: ICDevice, didOpenSessionWithError error: (any Error)?) {
        handleOpenSessionResult(device: device, error: error)
    }

    nonisolated public func device(_ device: ICDevice, didCloseSessionWithError error: (any Error)?) {
        DebugLogger.shared.info("USBAuto", "USB 会话已关闭")
        updateState(.disconnected(reason: "USB 会话已关闭"))
    }

    nonisolated public func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        let now = Date()
        let (isReady, fileCount, shouldUpdateProgress) = lock.withLock { () -> (Bool, Int, Bool) in
            // If primary device currently has 0 files and a secondary volume receives real files, auto-switch to it!
            if activeDevice !== camera {
                let hasMedia = items.contains { $0 is ICCameraFile }
                if hasMedia && filesByID.isEmpty {
                    activeDevice = camera
                } else {
                    return (isCatalogReady, filesByID.count, false)
                }
            }
            var addedFiles = 0
            for item in items {
                if let file = item as? ICCameraFile {
                    indexFileLocked(file)
                    addedFiles += 1
                }
            }
            let emitProgress = addedFiles > 0 && now.timeIntervalSince(lastIncrementalEmit) >= 0.15
            if emitProgress {
                lastIncrementalEmit = now
            }
            return (isCatalogReady, filesByID.count, emitProgress)
        }

        // CRITICAL: ImageCaptureCore enumerates DCIM/ oldest-to-newest (100_PANA -> 102_PANA).
        // Do NOT render partial oldest items before enumeration finishes — show progress instead,
        // then sort & display NEWEST photos at the top immediately on `deviceDidBecomeReady`!
        if !isReady {
            if shouldUpdateProgress {
                onLoadingProgress?(
                    CatalogLoadingProgress(
                        isLoading: true,
                        loadedCount: fileCount,
                        totalCount: nil,
                        message: "正在索引 USB 照片目录 (\(fileCount) 个文件)..."
                    )
                )
            }
        } else if shouldUpdateProgress {
            // New photo shot/added after initial catalog is ready -> refresh immediately newest-first
            let built = rebuildPhotoItems()
            onItemsUpdated?(built)
        }
    }

    nonisolated public func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        lock.withLock {
            for item in items {
                if let file = item as? ICCameraFile {
                    filesByID.removeValue(forKey: fileKey(for: file))
                    if let raw = file.pairedRawImage {
                        filesByID.removeValue(forKey: fileKey(for: raw))
                    }
                }
            }
        }
        let built = rebuildPhotoItems()
        onItemsUpdated?(built)
    }

    nonisolated public func deviceDidBecomeReady(withCompleteContentCatalog camera: ICCameraDevice) {
        let mediaCount = camera.mediaFiles?.count ?? 0
        DebugLogger.shared.info("USBAuto", "USB 媒体目录扫描完成 (\(camera.name ?? ""), files=\(mediaCount))")

        let shouldRebuild = lock.withLock { () -> Bool in
            if activeDevice !== camera {
                if filesByID.isEmpty && mediaCount > 0 {
                    activeDevice = camera
                } else {
                    return false
                }
            }
            if let media = camera.mediaFiles {
                for item in media {
                    if let file = item as? ICCameraFile {
                        indexFileLocked(file)
                    }
                }
            }
            return true
        }

        let built = shouldRebuild ? rebuildPhotoItems() : lock.withLock { currentItems }

        let (pendingConn, pendingCat) = lock.withLock { () -> (CheckedContinuation<Void, Error>?, CheckedContinuation<[CameraPhotoItem], Error>?) in
            isCatalogReady = true
            let pc = connectContinuation
            connectContinuation = nil
            let pcat = catalogReadyContinuation
            catalogReadyContinuation = nil
            return (pc, pcat)
        }

        pendingConn?.resume()
        onItemsUpdated?(built)
        onLoadingProgress?(.idle)
        pendingCat?.resume(returning: built)
    }

    nonisolated public func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: (any Error)?) {}
    nonisolated public func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: (any Error)?) {}
    nonisolated public func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    nonisolated public func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    nonisolated public func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    nonisolated public func deviceDidBecomeReady(_ device: ICDevice) {}
    nonisolated public func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
    nonisolated public func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}
}

// MARK: - Live Progress Delta Helper

private final class ProgressDeltaReporter: @unchecked Sendable {
    private let lock = NSLock()
    private let onBytesDelta: (@Sendable (Int64) -> Void)?
    private var observation: NSKeyValueObservation?
    private var reportedBytes: Int64 = 0

    init(onBytesDelta: (@Sendable (Int64) -> Void)?) {
        self.onBytesDelta = onBytesDelta
    }

    func observe(progress: Progress, expectedTotalBytes: Int64) {
        let obs = progress.observe(\.fractionCompleted, options: [.new]) { [weak self] _, change in
            guard let self, let fraction = change.newValue else { return }
            let estimated = Int64(Double(expectedTotalBytes) * min(1.0, max(0.0, fraction)))
            self.reportAbsolute(estimated)
        }
        lock.withLock {
            observation = obs
        }
    }

    func reportFinalIfNeeded(expectedTotalBytes: Int64) {
        reportAbsolute(expectedTotalBytes)
    }

    func invalidate() {
        let obs = lock.withLock { () -> NSKeyValueObservation? in
            let current = observation
            observation = nil
            return current
        }
        obs?.invalidate()
    }

    private func reportAbsolute(_ totalSoFar: Int64) {
        let (delta, cb) = lock.withLock { () -> (Int64, (@Sendable (Int64) -> Void)?) in
            let d = max(0, totalSoFar - reportedBytes)
            if d > 0 {
                reportedBytes = totalSoFar
            }
            return (d, onBytesDelta)
        }
        if delta > 0 {
            cb?(delta)
        }
    }
}
