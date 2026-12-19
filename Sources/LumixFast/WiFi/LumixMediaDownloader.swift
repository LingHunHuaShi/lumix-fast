import Foundation

/// Lightweight cooperative async semaphore to bound concurrent HTTP streams cleanly.
public actor AsyncSemaphore {
    private var permits: Int
    private var waiters: [CheckedContinuation<Void, Error>] = []

    public init(value: Int) {
        self.permits = max(1, value)
    }

    public func acquire() async throws {
        try Task.checkCancellation()
        if permits > 0 {
            permits -= 1
            return
        }
        try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
        }
    }

    public func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            permits += 1
        }
    }
}

/// High-throughput HTTP downloader dedicated to port `:50001` media endpoints on Lumix S5M2.
/// - Uses an isolated `URLSession` with HTTP Keep-Alive so media transfer never blocks `/cam.cgi` heartbeats.
/// - Bounds thumbnail/preview fetches to 3 concurrent streams with memory+disk LRU caching.
/// - Bounds original JPG/RW2 downloads to 2 concurrent streaming `downloadTask`s written directly to temp files
///   (zero peak memory bloat for 30MB RW2 files), with automatic retry and live byte progress callbacks.
public final class LumixMediaDownloader: NSObject, @unchecked Sendable {
    private let thumbSemaphore = AsyncSemaphore(value: 3)
    private let originalSemaphore = AsyncSemaphore(value: 2)
    private var session: URLSession!

    private let taskLock = NSLock()
    private var activeDownloads: [Int: ActiveDownload] = [:]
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

        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 6
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 300
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil

        let queue = OperationQueue()
        queue.name = "com.lumixfast.media.downloader"
        queue.maxConcurrentOperationCount = 6

        self.session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }

    deinit {
        session?.invalidateAndCancel()
    }

    public func fetchSmallMediaData(url: URL, cacheKey: String) async throws -> Data {
        try await thumbSemaphore.acquire()
        defer {
            Task { await thumbSemaphore.release() }
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("LUMIX Sync", forHTTPHeaderField: "User-Agent")
        request.setValue("keep-alive", forHTTPHeaderField: "Connection")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw CameraSourceError.downloadFailed("缩略图 HTTP \(code): \(url.lastPathComponent)")
        }
        _ = ImageThumbnailCache.shared.store(data: data, forKey: cacheKey)
        return data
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
        request.setValue("keep-alive", forHTTPHeaderField: "Connection")

        let task = session.downloadTask(with: request)
        let active = ActiveDownload(destinationURL: destURL, onBytesDelta: onBytesDelta)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                active.continuation = continuation
                taskLock.lock()
                activeDownloads[task.taskIdentifier] = active
                taskLock.unlock()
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
        taskLock.lock()
        let active = activeDownloads[downloadTask.taskIdentifier]
        taskLock.unlock()
        guard let active else { return }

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
        taskLock.lock()
        let active = activeDownloads[downloadTask.taskIdentifier]
        taskLock.unlock()
        guard let active else { return }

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
        taskLock.lock()
        let active = activeDownloads[task.taskIdentifier]
        taskLock.unlock()
        guard let active else { return }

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
        taskLock.lock()
        let active = activeDownloads.removeValue(forKey: id)
        taskLock.unlock()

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
