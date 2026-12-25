import Foundation

/// Cooperative, cancellation-aware async semaphore with LIFO/priority scheduling so visible cells
/// always preempt scrolled-past or background-prefetched items.
public actor AsyncSemaphore {
    private struct Waiter {
        let id: UUID
        let highPriority: Bool
        let continuation: CheckedContinuation<Void, Error>
    }

    private var permits: Int
    private var waiters: [Waiter] = []

    public init(value: Int) {
        self.permits = max(1, value)
    }

    public func acquire(highPriority: Bool = true) async throws {
        try Task.checkCancellation()
        if permits > 0 {
            permits -= 1
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let waiter = Waiter(id: waiterID, highPriority: highPriority, continuation: continuation)
                if highPriority {
                    // LIFO for visible cells: newest scrolled-to cells jump ahead of stale ones
                    waiters.insert(waiter, at: 0)
                } else {
                    waiters.append(waiter)
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let removed = waiters.remove(at: idx)
            removed.continuation.resume(throwing: CancellationError())
        }
    }

    public func release() {
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
            return
        }
        permits += 1
    }
}

/// Cancellation-aware pause gate used to yield background/grid work instantly when full-screen preview is active.
public actor AsyncPauseGate {
    private var isPaused = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    public init() {}

    public func setPaused(_ paused: Bool) {
        isPaused = paused
        if !paused {
            let pending = waiters
            waiters.removeAll()
            for entry in pending {
                entry.continuation.resume()
            }
        }
    }

    public func waitIfPaused() async throws {
        try Task.checkCancellation()
        guard isPaused else { return }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if !isPaused {
                    continuation.resume()
                    return
                }
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters.append((waiterID, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let removed = waiters.remove(at: idx)
            removed.continuation.resume(throwing: CancellationError())
        }
    }
}

/// High-throughput HTTP downloader dedicated to port `:50001` media endpoints on Panasonic Lumix cameras.
/// CRITICAL HARDWARE FACT:
/// Panasonic's embedded M-DMS-1.50 HTTP server on port `:50001` WEDGES on HTTP/1.1 pipelining and
/// reused Keep-Alive sockets, causing 30s timeouts across thumbnails and previews!
/// We therefore strictly disable pipelining (`httpShouldUsePipelining = false`) and send `Connection: close`
/// on every request, plus isolate full-screen previews on their own dedicated lane AND pause/cancel
/// grid thumbnails whenever full-screen preview is active so the camera gives 100% bandwidth to preview.
public final class LumixMediaDownloader: NSObject, @unchecked Sendable {
    public let demandController: PriorityDemandController
    private let thumbPool: PriorityPermitPool
    private let previewPool: PriorityPermitPool
    private let originalPool: PriorityPermitPool
    private var thumbSession: URLSession!
    private var previewSession: URLSession!
    private var downloadSession: URLSession!

    private struct TrackedSmallTask {
        let task: URLSessionDataTask
        let key: String?
        var priority: CameraWorkPriority
    }

    private let taskLock = NSLock()
    private var activeDownloads: [Int: ActiveDownload] = [:]
    private var activeThumbDataTasks: [UUID: TrackedSmallTask] = [:]
    private var activePreviewDataTasks: [UUID: TrackedSmallTask] = [:]
    private var lastMediaBytesAt: Date = .distantPast
    private var loggedThumbCount = 0
    private var legacyPreviewDemandToken: UUID?
    private var demandObserverID: UUID?
    private let tempRootDir: URL

    private final class ActiveDownload: @unchecked Sendable {
        let destinationURL: URL
        let onTotalBytesWritten: (@Sendable (Int64) -> Void)?
        var continuation: CheckedContinuation<URL, Error>?
        var movedSuccessfully = false

        init(destinationURL: URL, onTotalBytesWritten: (@Sendable (Int64) -> Void)?) {
            self.destinationURL = destinationURL
            self.onTotalBytesWritten = onTotalBytesWritten
        }
    }

    private final class AttemptByteWatermark: @unchecked Sendable {
        private let lock = NSLock()
        private var maxReportedBytes: Int64 = 0
        private let onBytesDelta: (@Sendable (Int64) -> Void)?

        init(_ onBytesDelta: (@Sendable (Int64) -> Void)?) {
            self.onBytesDelta = onBytesDelta
        }

        func reportAbsolute(_ totalWritten: Int64) {
            guard let onBytesDelta else { return }
            let delta = lock.withLock { () -> Int64 in
                guard totalWritten > maxReportedBytes else { return 0 }
                let d = totalWritten - maxReportedBytes
                maxReportedBytes = totalWritten
                return d
            }
            if delta > 0 {
                onBytesDelta(delta)
            }
        }
    }

    private final class DownloadTaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionDownloadTask?
        private var cancelled = false

        func startIfNotCancelled(_ dt: URLSessionDownloadTask) -> Bool {
            lock.withLock {
                task = dt
                if cancelled {
                    return false
                }
                dt.resume()
                return true
            }
        }

        func cancel() {
            let dt = lock.withLock { () -> URLSessionDownloadTask? in
                cancelled = true
                return task
            }
            dt?.cancel()
        }
    }

    public convenience override init() {
        self.init(demandController: PriorityDemandController())
    }

    public init(demandController: PriorityDemandController) {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("LumixFastDownloads", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        self.tempRootDir = dir
        self.demandController = demandController
        self.thumbPool = PriorityPermitPool(value: 3, demandController: demandController)
        self.previewPool = PriorityPermitPool(value: 1, demandController: demandController)
        self.originalPool = PriorityPermitPool(value: 2, demandController: demandController)
        super.init()

        let thumbConfig = URLSessionConfiguration.ephemeral
        thumbConfig.httpMaximumConnectionsPerHost = 4
        thumbConfig.httpShouldUsePipelining = false
        thumbConfig.timeoutIntervalForRequest = 6
        thumbConfig.timeoutIntervalForResource = 10
        thumbConfig.waitsForConnectivity = false
        thumbConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        thumbConfig.urlCache = nil
        thumbConfig.httpAdditionalHeaders = ["Connection": "close"]
        self.thumbSession = URLSession(configuration: thumbConfig)

        // Completely isolated URLSession for full-screen previews so they NEVER share a connection
        // pool with cancelled or in-flight grid thumbnails.
        let previewConfig = URLSessionConfiguration.ephemeral
        previewConfig.httpMaximumConnectionsPerHost = 2
        previewConfig.httpShouldUsePipelining = false
        previewConfig.timeoutIntervalForRequest = 10
        previewConfig.timeoutIntervalForResource = 15
        previewConfig.waitsForConnectivity = false
        previewConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        previewConfig.urlCache = nil
        previewConfig.httpAdditionalHeaders = ["Connection": "close"]
        self.previewSession = URLSession(configuration: previewConfig)

        let dlConfig = URLSessionConfiguration.ephemeral
        dlConfig.httpMaximumConnectionsPerHost = 4
        dlConfig.httpShouldUsePipelining = false
        dlConfig.timeoutIntervalForRequest = 20
        dlConfig.timeoutIntervalForResource = 300
        dlConfig.waitsForConnectivity = false
        dlConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        dlConfig.urlCache = nil
        dlConfig.httpAdditionalHeaders = ["Connection": "close"]

        let queue = OperationQueue()
        queue.name = "com.lumixfast.media.downloader"
        queue.maxConcurrentOperationCount = 4

        self.downloadSession = URLSession(configuration: dlConfig, delegate: self, delegateQueue: queue)

        // Synchronously cancel lower-priority sockets the exact instant preview or transfer demand begins!
        self.demandObserverID = demandController.addObserver { [weak self] activeDemands in
            guard let self else { return }
            if activeDemands.contains(.transfer) {
                self.cancelActiveThumbTasks()
                self.cancelActivePreviewTasks(below: .activeTransfer, excludingKey: nil)
            } else if activeDemands.contains(.preview) {
                self.cancelActiveThumbTasks()
            } else if activeDemands.contains(.scrolling) {
                self.cancelActiveThumbTasks(below: .visibleThumbnail)
            }
        }
    }

    deinit {
        if let demandObserverID {
            demandController.removeObserver(demandObserverID)
        }
        thumbSession?.invalidateAndCancel()
        previewSession?.invalidateAndCancel()
        downloadSession?.invalidateAndCancel()
    }

    /// Timestamp of the latest media bytes received over `:50001` (used to avoid unnecessary `/cam.cgi` heartbeat stalls).
    public var lastMediaActivityDate: Date {
        taskLock.withLock { lastMediaBytesAt }
    }

    /// Backward-compatible preview priority hook wired to the synchronous reference-counted demand controller.
    public func setPreviewPriorityActive(_ active: Bool) {
        let tokenToEnd: UUID? = taskLock.withLock {
            if active {
                if legacyPreviewDemandToken == nil {
                    legacyPreviewDemandToken = demandController.beginDemand(.preview)
                }
                return nil
            } else {
                let t = legacyPreviewDemandToken
                legacyPreviewDemandToken = nil
                return t
            }
        }
        if let tokenToEnd {
            demandController.endDemand(tokenToEnd)
        }
    }

    /// Promotes any queued or active socket matching `key` to `priority` immediately.
    public func promote(key: String, to priority: CameraWorkPriority, isPreview: Bool) {
        if isPreview {
            previewPool.promote(key: key, to: priority)
        } else {
            thumbPool.promote(key: key, to: priority)
        }
        let targetSessionPriority: Float = (priority >= .activePreview)
            ? URLSessionTask.highPriority
            : URLSessionTask.defaultPriority
        taskLock.withLock {
            if isPreview {
                for id in Array(activePreviewDataTasks.keys) {
                    if var entry = activePreviewDataTasks[id], entry.key == key {
                        entry.priority = max(entry.priority, priority)
                        entry.task.priority = targetSessionPriority
                        activePreviewDataTasks[id] = entry
                    }
                }
            } else {
                for id in Array(activeThumbDataTasks.keys) {
                    if var entry = activeThumbDataTasks[id], entry.key == key {
                        entry.priority = max(entry.priority, priority)
                        entry.task.priority = targetSessionPriority
                        activeThumbDataTasks[id] = entry
                    }
                }
            }
        }
    }

    /// Immediately cancels any in-flight `.previewPrewarm` HTTP sockets for OTHER items so the currently
    /// visible full-screen photo claims 100% of `:50001` with zero wait!
    public func cancelStalePreviewPrewarms(excludingKey: String?) {
        cancelActivePreviewTasks(below: .activePreview, excludingKey: excludingKey)
    }

    private func cancelActiveThumbTasks(below threshold: CameraWorkPriority? = nil) {
        let tasksToCancel = taskLock.withLock { () -> [URLSessionDataTask] in
            var list: [URLSessionDataTask] = []
            for (token, entry) in activeThumbDataTasks {
                if let threshold, entry.priority >= threshold { continue }
                list.append(entry.task)
                activeThumbDataTasks.removeValue(forKey: token)
            }
            return list
        }
        for t in tasksToCancel {
            t.cancel()
        }
    }

    private func cancelActivePreviewTasks(below threshold: CameraWorkPriority, excludingKey: String?) {
        let tasksToCancel = taskLock.withLock { () -> [URLSessionDataTask] in
            var list: [URLSessionDataTask] = []
            for (token, entry) in activePreviewDataTasks {
                if entry.priority >= threshold { continue }
                if let excludingKey, entry.key == excludingKey { continue }
                list.append(entry.task)
                activePreviewDataTasks.removeValue(forKey: token)
            }
            return list
        }
        for t in tasksToCancel {
            t.cancel()
        }
    }

    /// Waits until background catalog paging is permitted and foreground thumbnail/preview traffic is quiet.
    public func waitUntilSmallMediaIdle(quietMillis: UInt64 = 180) async {
        try? await demandController.waitUntilCatalogBackgroundReady(quietMillis: quietMillis)
    }

    public struct SmallMediaPayload: Sendable {
        public let data: Data
        public let httpOrientation: Int?
        public let extraXHeaders: String
    }

    /// Structured, cancellation-propagating fetch returning both image bytes and any camera HTTP rotation header.
    public func fetchSmallMediaPayload(
        url: URL,
        convertHeader: String? = nil,
        highPriority: Bool = true,
        isPreview: Bool = false,
        workPriority: CameraWorkPriority? = nil,
        coalesceKey: String? = nil
    ) async throws -> SmallMediaPayload {
        let initialPriority: CameraWorkPriority = workPriority ?? {
            if isPreview {
                return highPriority ? .activePreview : .previewPrewarm
            }
            return highPriority ? .visibleThumbnail : .thumbnailPrefetch
        }()

        try Task.checkCancellation()
        if initialPriority == .activePreview {
            cancelStalePreviewPrewarms(excludingKey: coalesceKey)
        }

        let pool = isPreview ? previewPool : thumbPool
        let targetSession = isPreview ? previewSession! : thumbSession!
        let timeoutSec: TimeInterval = isPreview ? 10 : 6

        let effectivePriority = try await pool.acquire(priority: initialPriority, key: coalesceKey)
        defer {
            pool.release()
        }

        if effectivePriority == .activePreview {
            cancelStalePreviewPrewarms(excludingKey: coalesceKey)
        }
        demandController.beginActivity(priority: effectivePriority)
        defer {
            demandController.endActivity(priority: effectivePriority)
        }

        let maxAttempts = (effectivePriority >= .activePreview) ? 3 : 2
        let startTime = Date()
        var lastError: Error = CameraSourceError.downloadFailed(url.lastPathComponent)
        for attempt in 1...maxAttempts {
            try Task.checkCancellation()
            if !demandController.isAllowed(effectivePriority) {
                throw CancellationError()
            }

            var request = URLRequest(url: url)
            request.timeoutInterval = timeoutSec
            request.setValue("LUMIX Sync", forHTTPHeaderField: "User-Agent")
            request.setValue("close", forHTTPHeaderField: "Connection")
            if let convertHeader {
                request.setValue(convertHeader, forHTTPHeaderField: "X-CONVERT")
            }

            let sessionPriority: Float = (effectivePriority >= .activePreview)
                ? URLSessionTask.highPriority
                : (effectivePriority >= .visibleThumbnail ? URLSessionTask.defaultPriority : URLSessionTask.lowPriority)

            do {
                let payload = try await executeCancelableDataRequest(
                    request,
                    on: targetSession,
                    isPreview: isPreview,
                    coalesceKey: coalesceKey,
                    workPriority: effectivePriority,
                    sessionPriority: sessionPriority
                )
                taskLock.withLock {
                    lastMediaBytesAt = Date()
                }
                if isPreview {
                    let ms = Int(Date().timeIntervalSince(startTime) * 1000)
                    let kb = payload.data.count / 1024
                    let orientHint = payload.httpOrientation.map { ", hdrOrient=\($0)" } ?? ""
                    let laneTag = (effectivePriority == .activePreview) ? "预览" : "预热"
                    DebugLogger.shared.info("Perf", "Wi-Fi \(laneTag) \(url.lastPathComponent): \(kb) KB, \(ms) ms\(orientHint)")
                } else {
                    let n = taskLock.withLock { () -> Int in
                        loggedThumbCount += 1
                        return loggedThumbCount
                    }
                    if n <= 5 || n % 25 == 0 {
                        let ms = Int(Date().timeIntervalSince(startTime) * 1000)
                        let binOrient = ImageThumbnailCache.parseEXIFOrientationFromJPEGOrTIFF(payload.data) ?? 1
                        let hdrPart = payload.extraXHeaders.isEmpty ? "" : ", hdr={\(payload.extraXHeaders)}"
                        DebugLogger.shared.info("Perf", "Wi-Fi 缩略图 #\(n) \(url.lastPathComponent): \(payload.data.count / 1024) KB, \(ms) ms (exif=\(binOrient)\(hdrPart))")
                    }
                }
                return payload
            } catch {
                lastError = error
                if Task.isCancelled { throw CancellationError() }
                if !demandController.isAllowed(effectivePriority) {
                    throw CancellationError()
                }
                if attempt < maxAttempts {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
        }
        throw lastError
    }

    public func fetchSmallMediaData(
        url: URL,
        convertHeader: String? = nil,
        highPriority: Bool = true,
        isPreview: Bool = false
    ) async throws -> Data {
        try await fetchSmallMediaPayload(
            url: url,
            convertHeader: convertHeader,
            highPriority: highPriority,
            isPreview: isPreview
        ).data
    }

    private func executeCancelableDataRequest(
        _ request: URLRequest,
        on targetSession: URLSession,
        isPreview: Bool,
        coalesceKey: String?,
        workPriority: CameraWorkPriority,
        sessionPriority: Float
    ) async throws -> SmallMediaPayload {
        let token = UUID()
        final class TaskBox: @unchecked Sendable {
            private let boxLock = NSLock()
            private var dataTask: URLSessionDataTask?
            private var cancelled = false

            func setAndStart(_ dt: URLSessionDataTask) -> Bool {
                let shouldCancel = boxLock.withLock { () -> Bool in
                    dataTask = dt
                    return cancelled
                }
                if shouldCancel {
                    dt.cancel()
                    return false
                }
                dt.resume()
                return true
            }

            func cancel() {
                let dt = boxLock.withLock { () -> URLSessionDataTask? in
                    cancelled = true
                    return dataTask
                }
                dt?.cancel()
            }
        }
        let box = TaskBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let dt = targetSession.dataTask(with: request) { [weak self] data, response, error in
                    _ = self?.taskLock.withLock {
                        if isPreview {
                            self?.activePreviewDataTasks.removeValue(forKey: token)
                        } else {
                            self?.activeThumbDataTasks.removeValue(forKey: token)
                        }
                    }
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let http = response as? HTTPURLResponse,
                          (200..<300).contains(http.statusCode),
                          let data, !data.isEmpty else {
                        let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                        continuation.resume(
                            throwing: CameraSourceError.downloadFailed(L10n.tr("error.download.thumb_http", code, request.url?.lastPathComponent ?? ""))
                        )
                        return
                    }
                    var httpOrient: Int?
                    var xHeaders: [String] = []
                    for (rawKey, rawVal) in http.allHeaderFields {
                        let key = "\(rawKey)"
                        let val = "\(rawVal)"
                        let lower = key.lowercased()
                        if lower.contains("rotat") || lower.contains("orient") {
                            httpOrient = ImageThumbnailCache.exifOrientation(fromHeaderValue: val)
                        }
                        if lower.hasPrefix("x-") {
                            xHeaders.append("\(key)=\(val)")
                        }
                    }
                    continuation.resume(returning: SmallMediaPayload(
                        data: data,
                        httpOrientation: httpOrient,
                        extraXHeaders: xHeaders.joined(separator: ";")
                    ))
                }
                dt.priority = sessionPriority
                let tracked = TrackedSmallTask(task: dt, key: coalesceKey, priority: workPriority)
                taskLock.withLock {
                    if isPreview {
                        activePreviewDataTasks[token] = tracked
                    } else {
                        activeThumbDataTasks[token] = tracked
                    }
                }
                _ = box.setAndStart(dt)
            }
        } onCancel: { [weak self] in
            _ = self?.taskLock.withLock {
                if isPreview {
                    self?.activePreviewDataTasks.removeValue(forKey: token)
                } else {
                    self?.activeThumbDataTasks.removeValue(forKey: token)
                }
            }
            box.cancel()
        }
    }

    /// Streams an original file from `:50001` directly to disk with retry (up to 3 attempts).
    public func downloadOriginalFile(
        url: URL,
        suggestedFilename: String,
        maxAttempts: Int = 3,
        onBytesDelta: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> URL {
        try await originalPool.acquire(priority: .activeTransfer)
        defer {
            originalPool.release()
        }

        let watermark = AttemptByteWatermark(onBytesDelta)
        var lastError: Error = CameraSourceError.downloadFailed(suggestedFilename)
        for attempt in 1...max(1, maxAttempts) {
            try Task.checkCancellation()
            do {
                return try await performStreamingDownload(
                    url: url,
                    suggestedFilename: suggestedFilename,
                    onTotalBytesWritten: { watermark.reportAbsolute($0) }
                )
            } catch {
                lastError = error
                if Task.isCancelled { throw CameraSourceError.cancelled }
                DebugLogger.shared.warn(
                    "Downloader",
                    "下载 \(suggestedFilename) 第 \(attempt)/\(maxAttempts) 次失败: \(error.localizedDescription)"
                )
                if attempt < maxAttempts {
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 350_000_000)
                }
            }
        }
        throw lastError
    }

    private func performStreamingDownload(
        url: URL,
        suggestedFilename: String,
        onTotalBytesWritten: (@Sendable (Int64) -> Void)?
    ) async throws -> URL {
        let ext = (suggestedFilename as NSString).pathExtension
        let safeExt = ext.isEmpty ? "bin" : ext
        let destURL = tempRootDir.appendingPathComponent("\(UUID().uuidString).\(safeExt)")

        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("LUMIX Sync", forHTTPHeaderField: "User-Agent")
        request.setValue("close", forHTTPHeaderField: "Connection")

        let task = downloadSession.downloadTask(with: request)
        task.priority = URLSessionTask.highPriority
        let active = ActiveDownload(destinationURL: destURL, onTotalBytesWritten: onTotalBytesWritten)
        let box = DownloadTaskBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                active.continuation = continuation
                taskLock.withLock {
                    activeDownloads[task.taskIdentifier] = active
                }
                if !box.startIfNotCancelled(task) {
                    let removed = taskLock.withLock {
                        activeDownloads.removeValue(forKey: task.taskIdentifier)
                    }
                    if let cont = removed?.continuation {
                        removed?.continuation = nil
                        cont.resume(throwing: CameraSourceError.cancelled)
                    }
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    public func cleanupTempFiles() {
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: tempRootDir, includingPropertiesForKeys: nil) {
            for f in files {
                try? fm.removeItem(at: f)
            }
        }
    }
}

extension LumixMediaDownloader: URLSessionDownloadDelegate {
    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let active = taskLock.withLock { () -> ActiveDownload? in
            lastMediaBytesAt = Date()
            return activeDownloads[downloadTask.taskIdentifier]
        }
        guard let active else { return }
        active.onTotalBytesWritten?(totalBytesWritten)
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let active = taskLock.withLock({ activeDownloads[downloadTask.taskIdentifier] }) else { return }

        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            finishTask(id: downloadTask.taskIdentifier, result: .failure(
                CameraSourceError.downloadFailed("HTTP \(http.statusCode)")
            ))
            return
        }

        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: active.destinationURL.path) {
                try fm.removeItem(at: active.destinationURL)
            }
            try fm.moveItem(at: location, to: active.destinationURL)
            active.movedSuccessfully = true
            finishTask(id: downloadTask.taskIdentifier, result: .success(active.destinationURL))
        } catch {
            finishTask(id: downloadTask.taskIdentifier, result: .failure(error))
        }
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let active = taskLock.withLock({ activeDownloads[task.taskIdentifier] }) else { return }

        if active.movedSuccessfully {
            return
        }
        if let error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                finishTask(id: task.taskIdentifier, result: .failure(CameraSourceError.cancelled))
            } else {
                finishTask(id: task.taskIdentifier, result: .failure(error))
            }
        } else {
            finishTask(
                id: task.taskIdentifier,
                result: .failure(CameraSourceError.downloadFailed(L10n.tr("error.download.no_temp_file")))
            )
        }
    }

    private func finishTask(id: Int, result: Result<URL, Error>) {
        let active = taskLock.withLock {
            activeDownloads.removeValue(forKey: id)
        }

        guard let continuation = active?.continuation else { return }
        active?.continuation = nil
        switch result {
        case .success(let url):
            continuation.resume(returning: url)
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }
}
