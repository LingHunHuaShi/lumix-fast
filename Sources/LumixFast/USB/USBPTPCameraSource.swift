import Foundation
import ImageCaptureCore

/// Automatic USB-C `CameraPhotoSource` powered by Apple's `ImageCaptureCore`.
/// Automatically discovers both:
/// - Panasonic Lumix S5M2 connected in `PC(Storage)` mode (with `USB Power Supply = OFF`), and
/// - USB-C UHS-II SD card readers plugged into iPhone 17 Pro Max.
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

    private let lock = NSLock()
    private let thumbSemaphore = AsyncSemaphore(value: 3)

    private var _state: CameraConnectionState = .disconnected(reason: "插上 USB-C 读卡器或 PC(Storage) 模式的 S5M2 后点击扫描")
    private var browser: ICDeviceBrowser?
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
            lock.lock()
            defer { lock.unlock() }
            return _state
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
        devBrowser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: combinedMask)

        let existingAuth = devBrowser.contentsAuthorizationStatus
        DebugLogger.shared.info("USBAuto", "初始 contentsAuthorizationStatus = \(existingAuth.rawValue)")

        lock.lock()
        browser = devBrowser
        isCatalogReady = false
        lock.unlock()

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
            lock.lock()
            connectContinuation = continuation
            lock.unlock()

            DispatchQueue.main.async { [weak self] in
                self?.startBrowserOnMain()
            }

            // Timeout guard (10s) — guides user to External Volume picker if iOS 18 IC discovery lags
            DispatchQueue.global().asyncAfter(deadline: .now() + 10.0) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let pending = self.connectContinuation
                self.connectContinuation = nil
                self.lock.unlock()
                if let pending {
                    let msg = "未自动发现 USB 相机/读卡器。请确认 S5M2 已设 PC(Storage)+关闭 USB 供电，或切到右侧“USB 选目录”直读"
                    self.updateState(.disconnected(reason: msg))
                    pending.resume(throwing: CameraSourceError.protocolError(msg))
                }
            }
        }
    }

    public func disconnect() async {
        lock.lock()
        let dev = activeDevice
        let br = browser
        let progresses = Array(activeProgresses.values)
        activeDevice = nil
        browser = nil
        activeProgresses.removeAll()
        filesByID.removeAll()
        currentItems.removeAll()
        isCatalogReady = false
        let pendingConn = connectContinuation
        connectContinuation = nil
        let pendingCat = catalogReadyContinuation
        catalogReadyContinuation = nil
        lock.unlock()

        for p in progresses { p.cancel() }
        pendingConn?.resume(throwing: CameraSourceError.cancelled)
        pendingCat?.resume(throwing: CameraSourceError.cancelled)

        if let dev {
            dev.requestCloseSession()
        }
        br?.stop()
        updateState(.disconnected(reason: "已断开 USB 自动连接"))
    }

    public func switchSDSlot(_ slot: SDSlot) async throws {
        throw CameraSourceError.unsupportedOperation("S5M2 USB 直连仅暴露当前活动卡槽；需切卡请在机身切槽或使用 USB-C 读卡器")
    }

    public func refreshPhotoList() async throws -> [CameraPhotoItem] {
        lock.lock()
        let ready = isCatalogReady
        let existing = currentItems
        let hasDevice = (activeDevice != nil)
        lock.unlock()

        guard hasDevice else {
            throw CameraSourceError.notConnected
        }

        if ready {
            let rebuilt = rebuildPhotoItems()
            onItemsUpdated?(rebuilt)
            return rebuilt
        }

        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if isCatalogReady {
                let items = currentItems
                lock.unlock()
                continuation.resume(returning: items)
                return
            }
            catalogReadyContinuation = continuation
            lock.unlock()

            DispatchQueue.global().asyncAfter(deadline: .now() + 8.0) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let pending = self.catalogReadyContinuation
                self.catalogReadyContinuation = nil
                let fallback = self.currentItems
                self.lock.unlock()
                pending?.resume(returning: fallback.isEmpty ? existing : fallback)
            }
        }
    }

    public func loadThumbnailData(for item: CameraPhotoItem) async throws -> Data {
        try await thumbSemaphore.acquire()
        defer {
            Task { await thumbSemaphore.release() }
        }

        guard let file = preferredICFile(for: item, preferJPG: true) else {
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }

        let options: [ICCameraItemThumbnailOption: Any] = [
            .imageSourceThumbnailMaxPixelSize: 400,
            .imageSourceShouldCache: false
        ]
        return try await withCheckedThrowingContinuation { continuation in
            file.requestThumbnailData(options: options) { data, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(
                        throwing: error ?? CameraSourceError.resourceUnavailable(item.primaryFilename)
                    )
                }
            }
        }
    }

    public func loadPreviewData(for item: CameraPhotoItem) async throws -> Data {
        if let jpgFile = icFile(for: item.jpgResource?.itemIdentifier),
           jpgFile.fileSize > 0,
           jpgFile.fileSize <= 16 * 1024 * 1024 {
            do {
                let tempDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("LumixFastUSBPreview", isDirectory: true)
                try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let localURL = try await downloadICFile(jpgFile, into: tempDir, onBytesDelta: nil)
                defer { try? FileManager.default.removeItem(at: localURL) }
                if let downsampled = ImageThumbnailCache.extractThumbnailData(fromFileURL: localURL, maxPixelSize: 2048) {
                    return downsampled
                }
            } catch {
                DebugLogger.shared.warn("USBAuto", "JPG 预览回退缩略图: \(error.localizedDescription)")
            }
        }
        return try await loadThumbnailData(for: item)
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
        lock.lock()
        activeProgresses[token] = progress
        lock.unlock()
    }

    private func unregisterProgress(_ token: UUID) {
        lock.lock()
        activeProgresses.removeValue(forKey: token)
        lock.unlock()
    }

    private func cancelProgress(_ token: UUID) {
        lock.lock()
        let p = activeProgresses.removeValue(forKey: token)
        lock.unlock()
        p?.cancel()
    }

    private func startBrowserOnMain() {
        lock.lock()
        let br = browser
        lock.unlock()
        br?.start()
    }

    private func requestContentsAuth() async -> ICAuthorizationStatus {
        await withCheckedContinuation { continuation in
            lock.lock()
            let br = browser
            lock.unlock()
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
        lock.lock()
        let allFiles = Array(filesByID.values)
        let dev = activeDevice
        lock.unlock()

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
            return lhs.primaryFilename > rhs.primaryFilename
        }

        lock.lock()
        currentItems = results
        lock.unlock()

        if let dev {
            let status = CameraDeviceStatus(
                linkType: .usbPTP,
                modelName: dev.name ?? "USB 存储/相机",
                friendlyName: dev.name ?? "USB 存储/相机",
                firmwareVersion: nil,
                batteryText: dev.batteryLevelAvailable ? "\(dev.batteryLevel)%" : nil,
                currentSlot: nil,
                sd1Inserted: true,
                sd2Inserted: false,
                totalContentCount: results.count,
                endpointDescription: "USB-C ImageCapture"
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
        lock.lock()
        defer { lock.unlock() }
        return filesByID[identifier]
    }

    private func preferredICFile(for item: CameraPhotoItem, preferJPG: Bool) -> ICCameraFile? {
        if preferJPG, let f = icFile(for: item.jpgResource?.itemIdentifier) { return f }
        if let f = icFile(for: item.rawResource?.itemIdentifier) { return f }
        if let f = icFile(for: item.jpgResource?.itemIdentifier) { return f }
        return icFile(for: item.videoResource?.itemIdentifier)
    }

    private func updateState(_ newState: CameraConnectionState) {
        lock.lock()
        _state = newState
        let callback = onStateChange
        lock.unlock()
        callback?(newState)
    }
}

// MARK: - ICDeviceBrowserDelegate & ICCameraDeviceDelegate (All 15 @required methods, Swift 6 nonisolated)

extension USBPTPCameraSource: ICDeviceBrowserDelegate, ICCameraDeviceDelegate {
    nonisolated public func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard let camera = device as? ICCameraDevice else { return }
        DebugLogger.shared.info("USBAuto", "自动发现 USB 设备: \(camera.name ?? "Unknown")")

        lock.lock()
        let alreadyHave = (activeDevice != nil)
        if !alreadyHave {
            activeDevice = camera
        }
        lock.unlock()

        guard !alreadyHave else { return }
        camera.delegate = self
        updateState(.connecting(detail: "正在打开 USB 会话 (\(camera.name ?? "Camera"))..."))
        camera.requestOpenSession(options: nil) { error in
            if let error {
                DebugLogger.shared.warn("USBAuto", "requestOpenSession completion error: \(error.localizedDescription)")
            }
        }
    }

    nonisolated public func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        handleDeviceRemoval(device)
    }

    nonisolated public func didRemove(_ device: ICDevice) {
        handleDeviceRemoval(device)
    }

    private func handleDeviceRemoval(_ device: ICDevice) {
        lock.lock()
        let isCurrent = (activeDevice === device)
        let progresses = isCurrent ? Array(activeProgresses.values) : []
        if isCurrent {
            activeDevice = nil
            activeProgresses.removeAll()
            filesByID.removeAll()
            currentItems.removeAll()
            isCatalogReady = false
        }
        lock.unlock()

        if isCurrent {
            for p in progresses { p.cancel() }
            DebugLogger.shared.warn("USBAuto", "USB 设备已拔出: \(device.name ?? "")")
            updateState(.disconnected(reason: "USB 设备已断开"))
            onItemsUpdated?([])
        }
    }

    nonisolated public func device(_ device: ICDevice, didOpenSessionWithError error: (any Error)?) {
        if let error {
            DebugLogger.shared.error("USBAuto", "打开 USB 会话失败: \(error.localizedDescription)")
            updateState(.error(error.localizedDescription))
            lock.lock()
            let pending = connectContinuation
            connectContinuation = nil
            lock.unlock()
            pending?.resume(throwing: error)
            return
        }

        DebugLogger.shared.info("USBAuto", "USB 会话已打开: \(device.name ?? "")")
        let cam = device as? ICCameraDevice
        let battText: String? = cam.flatMap { $0.batteryLevelAvailable ? "\($0.batteryLevel)%" : nil }
        let status = CameraDeviceStatus(
            linkType: .usbPTP,
            modelName: device.name ?? "USB 存储/相机",
            friendlyName: device.name ?? "USB 存储/相机",
            firmwareVersion: nil,
            batteryText: battText,
            currentSlot: nil,
            sd1Inserted: true,
            sd2Inserted: false,
            totalContentCount: nil,
            endpointDescription: "USB-C ImageCapture"
        )
        updateState(.connected(status))

        lock.lock()
        let pending = connectContinuation
        connectContinuation = nil
        lock.unlock()
        pending?.resume()
    }

    nonisolated public func device(_ device: ICDevice, didCloseSessionWithError error: (any Error)?) {
        DebugLogger.shared.info("USBAuto", "USB 会话已关闭")
        updateState(.disconnected(reason: "USB 会话已关闭"))
    }

    nonisolated public func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        var addedFiles = 0
        let now = Date()
        var shouldEmit = false

        lock.lock()
        for item in items {
            if let file = item as? ICCameraFile {
                indexFileLocked(file)
                addedFiles += 1
            }
        }
        if addedFiles > 0 && now.timeIntervalSince(lastIncrementalEmit) >= 0.2 {
            lastIncrementalEmit = now
            shouldEmit = true
        }
        lock.unlock()

        if shouldEmit {
            let built = rebuildPhotoItems()
            onItemsUpdated?(built)
        }
    }

    nonisolated public func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        lock.lock()
        for item in items {
            if let file = item as? ICCameraFile {
                filesByID.removeValue(forKey: fileKey(for: file))
                if let raw = file.pairedRawImage {
                    filesByID.removeValue(forKey: fileKey(for: raw))
                }
            }
        }
        lock.unlock()
        let built = rebuildPhotoItems()
        onItemsUpdated?(built)
    }

    nonisolated public func deviceDidBecomeReady(withCompleteContentCatalog camera: ICCameraDevice) {
        DebugLogger.shared.info("USBAuto", "USB 媒体目录扫描完成 (\(camera.name ?? ""))")
        if let media = camera.mediaFiles {
            lock.lock()
            for item in media {
                if let file = item as? ICCameraFile {
                    indexFileLocked(file)
                }
            }
            lock.unlock()
        }

        let built = rebuildPhotoItems()

        lock.lock()
        isCatalogReady = true
        let pending = catalogReadyContinuation
        catalogReadyContinuation = nil
        lock.unlock()

        onItemsUpdated?(built)
        pending?.resume(returning: built)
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
        lock.lock()
        observation = obs
        lock.unlock()
    }

    func reportFinalIfNeeded(expectedTotalBytes: Int64) {
        reportAbsolute(expectedTotalBytes)
    }

    func invalidate() {
        lock.lock()
        let obs = observation
        observation = nil
        lock.unlock()
        obs?.invalidate()
    }

    private func reportAbsolute(_ totalSoFar: Int64) {
        lock.lock()
        let delta = max(0, totalSoFar - reportedBytes)
        if delta > 0 {
            reportedBytes = totalSoFar
        }
        let cb = onBytesDelta
        lock.unlock()
        if delta > 0 {
            cb?(delta)
        }
    }
}
