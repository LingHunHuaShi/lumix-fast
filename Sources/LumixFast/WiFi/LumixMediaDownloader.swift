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

/// High-throughput HTTP downloader dedicated to port `:50001` media endpoints on Lumix S5M2.
/// - Uses an isolated `URLSession` with HTTP Keep-Alive so media transfer never blocks `/cam.cgi` heartbeats.
/// - Bounds thumbnail/preview fetches to 6 concurrent streams with in-flight deduplication (DT*.JPG is ~5-15 KB).
/// - Bounds original JPG/RW2 downloads to 2 concurrent streaming `downloadTask`s written directly to temp files
///   (zero peak memory bloat for 30MB RW2 files), with automatic retry and live byte progress callbacks.
public final class LumixMediaDownloader: NSObject, @unchecked Sendable {
    private let thumbSemaphore = AsyncSemaphore(value: 4)
    private let originalSemaphore = AsyncSemaphore(value: 2)
    private var session: URLSession!

    private let taskLock = NSLock()
    private var activeDownloads: [Int: ActiveDownload] = [:]
    private var inFlightSmallTasks: [URL: Task<Data, Error>] = [:]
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
        config.httpShouldUsePipelining = true
        config.timeoutIntervalForRequest = 15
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

    public func fetchSmallMediaData(url: URL, convertHeader: String? = nil, highPriority: Bool = true) async throws -> Data {
        // Deduplicate concurrent requests for the same thumbnail/preview URL
        if let existing = taskLock.withLock({ inFlightSmallTasks[url] }) {
            return try await existing.value
        }

        let fetchTask = Task<Data, Error> {
            try await thumbSemaphore.acquire(highPriority: highPriority)
            defer {
                Task { await thumbSemaphore.release() }
            }

            var request = URLRequest(url: url)
            request.timeoutInterval = 10
            request.setValue("LUMIX Sync", forHTTPHeaderField: "User-Agent")
            request.setValue("keep-alive", forHTTPHeaderField: "Connection")
            if let convertHeader {
                request.setValue(convertHeader, forHTTPHeaderField: "X-CONVERT")
            }

            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                throw CameraSourceError.downloadFailed("缩略图 HTTP \(code): \(url.lastPathComponent)")
            }
            return data
        }

        taskLock.withLock {
            inFlightSmallTasks[url] = fetchTask
        }
        defer {
            _ = taskLock.withLock {
                inFlightSmallTasks.removeValue(forKey: url)
            }
        }
        return try await fetchTask.value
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
