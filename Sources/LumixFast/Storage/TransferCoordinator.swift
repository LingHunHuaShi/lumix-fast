import Foundation
import UIKit

/// Coordinates high-speed decoupled producer-consumer batch transfers from any `CameraPhotoSource`
/// into `PHPhotoLibrary`:
/// - Producers run at `source.optimalTransferConcurrency` (Wi-Fi: 2 concurrent HTTP streams;
///   USB Auto / USB Storage: 1 contiguous 4 MB sequential reader to prevent SD/FAT cluster thrashing).
/// - Consumer drains staged payloads in parallel micro-batches (up to 5 photos per `PHPhotoLibrary.performChanges`
///   transaction) so the camera/USB pipe NEVER stalls waiting for `assetsd` SQLite commits!
/// - Lock-backed `SpeedProgressTracker` updates rolling MB/s synchronously with zero per-chunk Task spawns.
public actor TransferCoordinator {
    public struct BatchResult: Sendable {
        public let succeeded: Int
        public let failed: Int
        public let cancelled: Bool
        public let totalBytes: Int64
        public let averageBytesPerSecond: Double
        public let errors: [String]
    }

    private var activeTask: Task<BatchResult, Never>?

    public init() {}

    public func cancelCurrentBatch() {
        activeTask?.cancel()
    }

    public nonisolated static func cleanupStaleTemporaryDirectories() {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory
        let subdirs = [
            "LumixFastDownloads",
            "LumixFastLabDownloads",
            "LumixFastUSBDownloads",
            "LumixFastUSBStage",
            "LumixFastShareStage"
        ]
        var removedCount = 0
        for name in subdirs {
            let dirURL = tempRoot.appendingPathComponent(name, isDirectory: true)
            guard fm.fileExists(atPath: dirURL.path),
                  let entries = try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil) else {
                continue
            }
            for entry in entries {
                if (try? fm.removeItem(at: entry)) != nil {
                    removedCount += 1
                }
            }
        }
        if removedCount > 0 {
            DebugLogger.shared.info("Storage", "启动时清理残留临时传输文件: \(removedCount) 项")
        }
    }

    public func importBatch(
        items: [CameraPhotoItem],
        from source: any CameraPhotoSource,
        preference: ImportFormatPreference,
        onProgress: @escaping @Sendable (TransferProgressSnapshot) -> Void,
        onItemImported: @escaping @Sendable (CameraPhotoItem) -> Void
    ) async -> BatchResult {
        activeTask?.cancel()

        let task = Task<BatchResult, Never> {
            guard !items.isEmpty else {
                return BatchResult(succeeded: 0, failed: 0, cancelled: false, totalBytes: 0, averageBytesPerSecond: 0, errors: [])
            }

            let authorized = await PhotoLibraryImporter.shared.requestWriteAuthorization()
            if !authorized {
                return BatchResult(
                    succeeded: 0,
                    failed: items.count,
                    cancelled: false,
                    totalBytes: 0,
                    averageBytesPerSecond: 0,
                    errors: [CameraSourceError.photoLibraryDenied.localizedDescription]
                )
            }

            let bgLease = await MainActor.run { () -> BackgroundTaskLease in
                let lease = BackgroundTaskLease()
                lease.begin(name: "com.lumixfast.transfer.batch")
                return lease
            }
            defer {
                Task { @MainActor in
                    bgLease.end()
                }
            }

            let allSizesKnown = items.allSatisfy { $0.totalBytes(for: preference) > 0 }
            let totalBytes = items.reduce(Int64(0)) { $0 + $1.totalBytes(for: preference) }
            let tracker = SpeedProgressTracker(totalItems: items.count, totalBytes: totalBytes, allItemSizesKnown: allSizesKnown)
            let startDate = Date()
            let concurrency = max(1, source.optimalTransferConcurrency)

            DebugLogger.shared.info(
                "Transfer",
                "开始批量导入 \(items.count) 项，预计 \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))，链路=\(source.linkType.rawValue)，读取并发=\(concurrency)"
            )

            // Claim exclusive `.transfer` demand so 100% of camera Wi-Fi/USB goes to fast transfer!
            let demandToken = source.beginDemand(.transfer)
            defer { source.endDemand(demandToken) }

            // Bounded staging buffer (max 4 items queued ahead of PhotoKit) keeps temp disk tiny
            // while completely hiding `PHPhotoLibrary.performChanges` latency from the USB/Wi-Fi pipe.
            let staging = BoundedStagingBuffer(capacity: 4)
            let stats = BatchOutcomeCollector()

            // Consumer task: commits downloaded files into PHPhotoLibrary in parallel micro-batches
            let consumerTask = Task.detached(priority: .userInitiated) {
                while let first = await staging.popFirst() {
                    if Task.isCancelled {
                        Self.cleanupTempFiles(for: first)
                        break
                    }
                    var microBatch: [DownloadedPhotoFiles] = [first]
                    // Drain any already-ready staged items immediately (up to 5 per transaction)
                    microBatch.append(contentsOf: await staging.drainAvailable(maxCount: 4))

                    // For multi-item USB/fast batches, briefly coalesce (100ms) if another item is finishing right now
                    if microBatch.count < 4, items.count > 1, !Task.isCancelled, !(await staging.isDone()) {
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        if !Task.isCancelled {
                            microBatch.append(contentsOf: await staging.drainAvailable(maxCount: 5 - microBatch.count))
                        }
                    }

                    if Task.isCancelled {
                        for f in microBatch {
                            Self.cleanupTempFiles(for: f)
                        }
                        break
                    }

                    let outcomes = await PhotoLibraryImporter.shared.importBatchToPhotos(
                        microBatch,
                        preAuthorized: true
                    )

                    var succeededItems: [CameraPhotoItem] = []
                    succeededItems.reserveCapacity(outcomes.count)

                    for (item, outcome) in outcomes {
                        switch outcome {
                        case .success:
                            succeededItems.append(item)
                            stats.recordSuccess()
                            onItemImported(item)
                            onProgress(tracker.markItemFinished(failed: false, filename: item.primaryFilename))
                        case .failure(let error):
                            let msg = "\(item.primaryFilename): \(error.localizedDescription)"
                            stats.recordFailure(msg)
                            DebugLogger.shared.error("Transfer", "写入相册失败 \(msg)")
                            onProgress(tracker.markItemFinished(failed: true, filename: item.primaryFilename))
                        }
                    }

                    if !succeededItems.isEmpty {
                        await ImportHistoryStore.shared.markImported(items: succeededItems)
                    }
                }
            }

            // Producer stage: streams original files from camera/SD card at link-optimal concurrency
            let indexCounter = AtomicIndexCounter(total: items.count)
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<min(concurrency, items.count) {
                    group.addTask {
                        while !Task.isCancelled, let idx = indexCounter.nextIndex() {
                            let item = items[idx]
                            onProgress(tracker.beginItem(filename: item.primaryFilename))

                            do {
                                try Task.checkCancellation()
                                let downloaded = try await source.downloadOriginalFiles(
                                    for: item,
                                    preference: preference,
                                    onBytesProgress: { delta in
                                        if let progress = tracker.addBytes(delta, filename: item.primaryFilename) {
                                            onProgress(progress)
                                        }
                                    }
                                )
                                try Task.checkCancellation()

                                let accepted = await staging.push(downloaded)
                                if !accepted {
                                    Self.cleanupTempFiles(for: downloaded)
                                    break
                                }
                            } catch {
                                if case CameraSourceError.cancelled = error {
                                    break
                                } else if error is CancellationError {
                                    break
                                } else {
                                    let msg = "\(item.primaryFilename): \(error.localizedDescription)"
                                    stats.recordFailure(msg)
                                    DebugLogger.shared.error("Transfer", "下载失败 \(msg)")
                                    onProgress(tracker.markItemFinished(failed: true, filename: item.primaryFilename))
                                }
                            }
                        }
                    }
                }
                await group.waitForAll()
            }

            let wasCancelled = Task.isCancelled
            await staging.finish(discardQueued: wasCancelled)
            if wasCancelled {
                consumerTask.cancel()
            }
            await consumerTask.value

            let finalStats = stats.snapshot()
            let elapsed = max(0.05, Date().timeIntervalSince(startDate))
            let transferred = tracker.transferredBytes()
            let avgSpeed = Double(transferred) / elapsed
            let avgMBs = avgSpeed / (1024.0 * 1024.0)
            DebugLogger.shared.info(
                "Transfer",
                "批量导入结束: 成功=\(finalStats.succeeded) 失败=\(finalStats.failed) 取消=\(wasCancelled) 平均速度=\(String(format: "%.2f", avgMBs)) MB/s"
            )

            return BatchResult(
                succeeded: finalStats.succeeded,
                failed: finalStats.failed,
                cancelled: wasCancelled,
                totalBytes: transferred,
                averageBytesPerSecond: avgSpeed,
                errors: finalStats.errors
            )
        }

        activeTask = task
        return await task.value
    }

    private static func cleanupTempFiles(for files: DownloadedPhotoFiles) {
        guard files.areTemporaryFiles else { return }
        let fm = FileManager.default
        for url in [files.jpgFileURL, files.rawFileURL, files.videoFileURL].compactMap({ $0 }) {
            if fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
            }
        }
    }
}

@MainActor
private final class BackgroundTaskLease {
    private var id: UIBackgroundTaskIdentifier = .invalid

    init() {}

    func begin(name: String) {
        guard id == .invalid else { return }
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated {
                self?.end()
            }
        }
    }

    func end() {
        guard id != .invalid else { return }
        let current = id
        id = .invalid
        UIApplication.shared.endBackgroundTask(current)
    }
}

// MARK: - Pipeline Support Primitives

private final class AtomicIndexCounter: @unchecked Sendable {
    private let lock = NSLock()
    private let total: Int
    private var current = 0

    init(total: Int) {
        self.total = total
    }

    func nextIndex() -> Int? {
        lock.withLock {
            guard current < total else { return nil }
            let idx = current
            current += 1
            return idx
        }
    }
}

private final class BatchOutcomeCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var succeeded = 0
    private var failed = 0
    private var errors: [String] = []

    func recordSuccess() {
        lock.withLock { succeeded += 1 }
    }

    func recordFailure(_ message: String) {
        lock.withLock {
            failed += 1
            errors.append(message)
        }
    }

    func snapshot() -> (succeeded: Int, failed: Int, errors: [String]) {
        lock.withLock { (succeeded, failed, errors) }
    }
}

/// Bounded producer-consumer staging queue decoupling camera/USB I/O from `PHPhotoLibrary` commits.
private actor BoundedStagingBuffer {
    private struct PushWaiter {
        let id: UUID
        let item: DownloadedPhotoFiles
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let capacity: Int
    private var queue: [DownloadedPhotoFiles] = []
    private var finished = false
    private var pushWaiters: [PushWaiter] = []
    private var popWaiter: CheckedContinuation<DownloadedPhotoFiles?, Never>?

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    func isDone() -> Bool {
        finished
    }

    func push(_ item: DownloadedPhotoFiles) async -> Bool {
        if finished || Task.isCancelled {
            return false
        }
        if let consumer = popWaiter {
            popWaiter = nil
            consumer.resume(returning: item)
            return true
        }
        if queue.count < capacity {
            queue.append(item)
            return true
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if finished || Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                if let consumer = popWaiter {
                    popWaiter = nil
                    consumer.resume(returning: item)
                    continuation.resume(returning: true)
                    return
                }
                if queue.count < capacity {
                    queue.append(item)
                    continuation.resume(returning: true)
                    return
                }
                pushWaiters.append(PushWaiter(id: waiterID, item: item, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelPushWaiter(id: waiterID) }
        }
    }

    func popFirst() async -> DownloadedPhotoFiles? {
        if !queue.isEmpty {
            let first = queue.removeFirst()
            promoteNextPushWaiterIfSpace()
            return first
        }
        if !pushWaiters.isEmpty {
            let pw = pushWaiters.removeFirst()
            pw.continuation.resume(returning: true)
            return pw.item
        }
        if finished {
            return nil
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<DownloadedPhotoFiles?, Never>) in
                if !queue.isEmpty {
                    let first = queue.removeFirst()
                    promoteNextPushWaiterIfSpace()
                    continuation.resume(returning: first)
                    return
                }
                if !pushWaiters.isEmpty {
                    let pw = pushWaiters.removeFirst()
                    pw.continuation.resume(returning: true)
                    continuation.resume(returning: pw.item)
                    return
                }
                if finished || Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                popWaiter = continuation
            }
        } onCancel: {
            Task { await self.cancelPopWaiter() }
        }
    }

    func drainAvailable(maxCount: Int) -> [DownloadedPhotoFiles] {
        guard maxCount > 0 else { return [] }
        var result: [DownloadedPhotoFiles] = []
        result.reserveCapacity(min(maxCount, queue.count + pushWaiters.count))
        while result.count < maxCount {
            if !queue.isEmpty {
                result.append(queue.removeFirst())
                promoteNextPushWaiterIfSpace()
            } else if !pushWaiters.isEmpty {
                let pw = pushWaiters.removeFirst()
                pw.continuation.resume(returning: true)
                result.append(pw.item)
            } else {
                break
            }
        }
        return result
    }

    func finish(discardQueued: Bool) {
        finished = true
        let pendingPushes = pushWaiters
        pushWaiters.removeAll()
        for pw in pendingPushes {
            pw.continuation.resume(returning: false)
        }

        if discardQueued {
            let fm = FileManager.default
            for staged in queue where staged.areTemporaryFiles {
                for url in [staged.jpgFileURL, staged.rawFileURL, staged.videoFileURL].compactMap({ $0 }) {
                    try? fm.removeItem(at: url)
                }
            }
            queue.removeAll()
        }

        if queue.isEmpty, let consumer = popWaiter {
            popWaiter = nil
            consumer.resume(returning: nil)
        }
    }

    private func promoteNextPushWaiterIfSpace() {
        while queue.count < capacity && !pushWaiters.isEmpty {
            let pw = pushWaiters.removeFirst()
            queue.append(pw.item)
            pw.continuation.resume(returning: true)
        }
    }

    private func cancelPushWaiter(id: UUID) {
        if let idx = pushWaiters.firstIndex(where: { $0.id == id }) {
            let removed = pushWaiters.remove(at: idx)
            removed.continuation.resume(returning: false)
        }
    }

    private func cancelPopWaiter() {
        if let consumer = popWaiter {
            popWaiter = nil
            consumer.resume(returning: nil)
        }
    }
}

/// Lock-backed rolling throughput tracker: updates synchronously on every byte chunk
/// with ZERO Swift `Task` spawns and amortized O(1) sliding-window trimming!
private final class SpeedProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let totalItems: Int
    private let totalBytes: Int64
    private let allItemSizesKnown: Bool
    private var completedItems = 0
    private var failedCount = 0
    private var bytesTransferred: Int64 = 0
    private var currentFilename = ""
    private var samples: [(time: Date, bytes: Int64)] = []
    private var sampleHead = 0
    private var rollingBytesSum: Int64 = 0
    private var lastEmitTime = Date.distantPast

    init(totalItems: Int, totalBytes: Int64, allItemSizesKnown: Bool = true) {
        self.totalItems = totalItems
        self.totalBytes = totalBytes
        self.allItemSizesKnown = allItemSizesKnown
    }

    func beginItem(filename: String) -> TransferProgressSnapshot {
        lock.withLock {
            currentFilename = filename
            return snapshotLocked(now: Date())
        }
    }

    func addBytes(_ delta: Int64, filename: String) -> TransferProgressSnapshot? {
        guard delta > 0 else { return nil }
        return lock.withLock {
            let now = Date()
            bytesTransferred += delta
            currentFilename = filename
            samples.append((now, delta))
            rollingBytesSum += delta
            trimOldSamplesLocked(now: now)

            // Throttle UI updates to ~10 Hz to keep main thread silky smooth at 120Hz
            if now.timeIntervalSince(lastEmitTime) >= 0.1 {
                lastEmitTime = now
                return snapshotLocked(now: now)
            }
            return nil
        }
    }

    func markItemFinished(failed: Bool, filename: String) -> TransferProgressSnapshot {
        lock.withLock {
            if failed {
                failedCount += 1
            } else {
                completedItems += 1
            }
            currentFilename = filename
            let now = Date()
            lastEmitTime = now
            return snapshotLocked(now: now)
        }
    }

    func transferredBytes() -> Int64 {
        lock.withLock { bytesTransferred }
    }

    private func trimOldSamplesLocked(now: Date) {
        let cutoff = now.addingTimeInterval(-2.5)
        while sampleHead < samples.count && samples[sampleHead].time < cutoff {
            rollingBytesSum -= samples[sampleHead].bytes
            sampleHead += 1
        }
        if sampleHead >= 256 {
            samples.removeFirst(sampleHead)
            sampleHead = 0
        }
        if sampleHead >= samples.count {
            samples.removeAll(keepingCapacity: true)
            sampleHead = 0
            rollingBytesSum = 0
        }
    }

    private func rollingSpeedLocked(now: Date) -> Double {
        trimOldSamplesLocked(now: now)
        guard sampleHead < samples.count else { return 0 }
        let oldest = samples[sampleHead]
        let window = max(0.25, now.timeIntervalSince(oldest.time))
        return Double(max(0, rollingBytesSum)) / window
    }

    private func snapshotLocked(now: Date) -> TransferProgressSnapshot {
        TransferProgressSnapshot(
            completedItems: completedItems,
            totalItems: totalItems,
            bytesTransferred: bytesTransferred,
            totalBytes: totalBytes,
            currentSpeedBytesPerSecond: rollingSpeedLocked(now: now),
            currentFilename: currentFilename,
            failedCount: failedCount,
            allItemSizesKnown: allItemSizesKnown
        )
    }
}
