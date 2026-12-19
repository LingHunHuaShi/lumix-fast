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

/// High-throughput HTTP downloader dedicated to port `:50001` media endpoints on Lumix S5M2.
/// CRITICAL HARDWARE FACT (verified on DC-S5M2 fw 3.74 & lumix-remote):
/// Panasonic's embedded M-DMS-1.50 HTTP server on port `:50001` WEDGES on HTTP/1.1 pipelining and
/// reused Keep-Alive sockets, causing 30s timeouts across thumbnails and previews!
/// We therefore strictly disable pipelining (`httpShouldUsePipelining = false`) and send `Connection: close`
/// on every request, plus isolate full-screen previews on their own dedicated lane AND pause/cancel
/// grid thumbnails whenever full-screen preview is active so the camera gives 100% bandwidth to preview.
public final class LumixMediaDownloader: NSObject, @unchecked Sendable {
    private let thumbSemaphore = AsyncSemaphore(value: 3)
    private let previewSemaphore = AsyncSemaphore(value: 1)
    private let originalSemaphore = AsyncSemaphore(value: 2)
    private let thumbPauseGate = AsyncPauseGate()
    private var thumbSession: URLSession!
    private var previewSession: URLSession!
    private var downloadSession: URLSession!

    private let taskLock = NSLock()
    private var activeDownloads: [Int: ActiveDownload] = [:]
    private var activeThumbDataTasks: [UUID: URLSessionDataTask] = [:]
    private var activeSmallMediaCount = 0
    private var lastSmallMediaFinishedAt = Date.distantPast
    private var loggedThumbCount = 0
    private let tempRootDir: URL

    private final class ActiveDownload {
        let destinationURL: URL
        let onBytesDelta: (@Sendable (Int64) -> Void)?
        var lastWrittenBytes: Int64 = 0
        var continuation: CheckedContinuation<URL, Error>?
        var movedSuccessfully = false

        init(destinationURL: URL, onBytesDelta: (@Sendable (Int64) -> Void)?) {
            self.destinationURL = destinationURL
            self.onBytesDelta = onBytesDelta
        }
    }

    public override init() {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("LumixFastDownloads", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        self.tempRootDir = dir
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
    }

    deinit {
        thumbSession?.invalidateAndCancel()
        previewSession?.invalidateAndCancel()
        downloadSession?.invalidateAndCancel()
    }

    /// Pauses and immediately cancels ALL in-flight grid thumbnail sockets when full-screen preview
    /// or batch import is active, giving 100% of the S5M2 camera's SD/Wi-Fi capacity exclusively to it.
    public func setPreviewPriorityActive(_ active: Bool) {
        Task { await thumbPauseGate.setPaused(active) }
        if active {
            let tasksToCancel = taskLock.withLock { () -> [URLSessionDataTask] in
                let list = Array(activeThumbDataTasks.values)
                activeThumbDataTasks.removeAll()
                return list
            }
            for t in tasksToCancel {
                t.cancel()
            }
        }
    }

    /// Waits until ALL queued/in-flight thumbnails and previews have finished AND stayed quiet for `quietMillis`.
    /// CRITICAL for Panasonic S5M2: `:60606` SOAP Browse holds a global SD/DMS lock for ~175ms/item (2.5-5s/page),
    /// freezing `:50001` thumbnail delivery completely. Background catalog paging MUST yield whenever thumbnails are active!
    public func waitUntilSmallMediaIdle(quietMillis: UInt64 = 450) async {
        let quietSec = Double(quietMillis) / 1000.0
        while !Task.isCancelled {
            let (active, sinceLast) = taskLock.withLock { () -> (Int, TimeInterval) in
                (activeSmallMediaCount, Date().timeIntervalSince(lastSmallMediaFinishedAt))
            }
            if active == 0 && sinceLast >= quietSec {
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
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
        isPreview: Bool = false
    ) async throws -> SmallMediaPayload {
        try Task.checkCancellation()
        if !isPreview {
            try await thumbPauseGate.waitIfPaused()
        }

        taskLock.withLock {
            activeSmallMediaCount += 1
        }
        defer {
            taskLock.withLock {
                activeSmallMediaCount = max(0, activeSmallMediaCount - 1)
                lastSmallMediaFinishedAt = Date()
            }
        }

        let sem = isPreview ? previewSemaphore : thumbSemaphore
        let targetSession = isPreview ? previewSession! : thumbSession!
        let timeoutSec: TimeInterval = isPreview ? 10 : 6
        let maxAttempts = isPreview ? 3 : 2

        try await sem.acquire(highPriority: isPreview || highPriority)
        defer {
            Task { await sem.release() }
        }

        let startTime = Date()
        var lastError: Error = CameraSourceError.downloadFailed(url.lastPathComponent)
        for attempt in 1...maxAttempts {
            try Task.checkCancellation()
            if !isPreview {
                try await thumbPauseGate.waitIfPaused()
            }
            var request = URLRequest(url: url)
            request.timeoutInterval = timeoutSec
            request.setValue("LUMIX Sync", forHTTPHeaderField: "User-Agent")
            request.setValue("close", forHTTPHeaderField: "Connection")
            if let convertHeader {
                request.setValue(convertHeader, forHTTPHeaderField: "X-CONVERT")
            }

            do {
                let payload = try await executeCancelableDataRequest(
                    request,
                    on: targetSession,
                    trackAsThumb: !isPreview,
                    priority: isPreview ? URLSessionTask.highPriority : URLSessionTask.defaultPriority
                )
                if isPreview {
                    let ms = Int(Date().timeIntervalSince(startTime) * 1000)
                    let kb = payload.data.count / 1024
                    let orientHint = payload.httpOrientation.map { ", hdrOrient=\($0)" } ?? ""
                    DebugLogger.shared.info("Perf", "Wi-Fi 预览 \(url.lastPathComponent): \(kb) KB, \(ms) ms\(orientHint)")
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
                if attempt < maxAttempts {
                    try? await Task.sleep(nanoseconds: 120_000_000)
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
        trackAsThumb: Bool,
        priority: Float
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
                    if trackAsThumb {
                        _ = self?.taskLock.withLock {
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
                            throwing: CameraSourceError.downloadFailed("缩略图 HTTP \(code): \(request.url?.lastPathComponent ?? "")")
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
                dt.priority = priority
                if trackAsThumb {
                    taskLock.withLock {
                        activeThumbDataTasks[token] = dt
                    }
                }
                _ = box.setAndStart(dt)
            }
        } onCancel: { [weak self] in
            if trackAsThumb {
                _ = self?.taskLock.withLock {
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
        try await originalSemaphore.acquire()
        defer {
            Task { await originalSemaphore.release() }
        }

        var lastError: Error = CameraSourceError.downloadFailed(suggestedFilename)
        for attempt in 1...max(1, maxAttempts) {
            try Task.checkCancellation()
            do {
                return try await performStreamingDownload(
                    url: url,
                    suggestedFilename: suggestedFilename,
                    onBytesDelta: onBytesDelta
                )
            } catch {
                lastError = error
                if Task.isCancelled { throw CameraSourceError.cancelled }
                DebugLogger.shared.warn(
                    "Downloader",
                    "下载 \(suggestedFilename) 第 \(attempt)/\(maxAttempts) 次失败: \(error.localizedDescription)"
                )
                if attempt < maxAttempts {
                    try? await Task.sleep(nanoseconds: UInt64(attempt) * 400_000_000)
                }
            }
        }
        throw lastError
    }

    private func performStreamingDownload(
        url: URL,
        suggestedFilename: String,
        onBytesDelta: (@Sendable (Int64) -> Void)?
    ) async throws -> URL {
        let ext = (suggestedFilename as NSString).pathExtension
        let safeExt = ext.isEmpty ? "bin" : ext
        let destURL = tempRootDir.appendingPathComponent("\(UUID().uuidString).\(safeExt)")

        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("LUMIX Sync", forHTTPHeaderField: "User-Agent")
        request.setValue("close", forHTTPHeaderField: "Connection")

        let task = downloadSession.downloadTask(with: request)
        let active = ActiveDownload(destinationURL: destURL, onBytesDelta: onBytesDelta)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                active.continuation = continuation
                taskLock.withLock {
                    activeDownloads[task.taskIdentifier] = active
                }
                task.resume()
            }
        } onCancel: {
            task.cancel()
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
        guard let active = taskLock.withLock({ activeDownloads[downloadTask.taskIdentifier] }) else { return }

        let delta = max(0, totalBytesWritten - active.lastWrittenBytes)
        active.lastWrittenBytes = totalBytesWritten
        if delta > 0 {
            active.onBytesDelta?(delta)
        }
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
                result: .failure(CameraSourceError.downloadFailed("下载未产出临时文件"))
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
