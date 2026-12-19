import Foundation

/// Coordinates high-speed batch transfer (up to 2 concurrent items) from any `CameraPhotoSource`
/// into `PHPhotoLibrary`, computing real-time rolling throughput (MB/s) and persisting import history.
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

            let totalBytes = items.reduce(Int64(0)) { $0 + $1.totalBytes(for: preference) }
            let tracker = SpeedProgressTracker(totalItems: items.count, totalBytes: totalBytes)
            let startDate = Date()

            DebugLogger.shared.info(
                "Transfer",
                "开始批量导入 \(items.count) 项，预计 \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))，链路=\(source.linkType.rawValue)"
            )

            // Pause background thumbnails & catalog pagination so 100% of camera Wi-Fi/USB goes to fast transfer!
            source.setPreviewPriorityActive(true)
            defer { source.setPreviewPriorityActive(false) }

            // 2 concurrent item workers match Wi-Fi 5GHz :50001 optimal pipeline & USB streaming throughput
            let concurrency = 2
            var succeeded = 0
            var failed = 0
            var errors: [String] = []
            var nextIndex = 0

            await withTaskGroup(of: (CameraPhotoItem, Result<Void, Error>).self) { group in
                func enqueueNext() {
                    guard !Task.isCancelled, nextIndex < items.count else { return }
                    let item = items[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        do {
                            try Task.checkCancellation()
                            let snap = await tracker.beginItem(filename: item.primaryFilename)
                            onProgress(snap)

                            let downloaded = try await source.downloadOriginalFiles(
                                for: item,
                                preference: preference,
                                onBytesProgress: { delta in
                                    Task {
                                        if let progress = await tracker.addBytes(delta, filename: item.primaryFilename) {
                                            onProgress(progress)
                                        }
                                    }
                                }
                            )

                            try Task.checkCancellation()
                            try await PhotoLibraryImporter.shared.importToPhotos(downloaded)
                            await ImportHistoryStore.shared.markImported(item)
                            return (item, .success(()))
                        } catch {
                            return (item, .failure(error))
                        }
                    }
                }

                for _ in 0..<min(concurrency, items.count) {
                    enqueueNext()
                }

                while let (item, result) = await group.next() {
                    switch result {
                    case .success:
                        succeeded += 1
                        onItemImported(item)
                        let snap = await tracker.markItemFinished(failed: false, filename: item.primaryFilename)
                        onProgress(snap)
                    case .failure(let error):
                        if case CameraSourceError.cancelled = error {
                            // Do not count cancellation as failure
                        } else if error is CancellationError {
                            // Ignore cancellation
                        } else {
                            failed += 1
                            let msg = "\(item.primaryFilename): \(error.localizedDescription)"
                            errors.append(msg)
                            DebugLogger.shared.error("Transfer", "导入失败 \(msg)")
                            let snap = await tracker.markItemFinished(failed: true, filename: item.primaryFilename)
                            onProgress(snap)
                        }
                    }
                    enqueueNext()
                }
            }

            let elapsed = max(0.05, Date().timeIntervalSince(startDate))
            let transferred = await tracker.transferredBytes()
            let avgSpeed = Double(transferred) / elapsed
            let avgMBs = avgSpeed / (1024.0 * 1024.0)
            DebugLogger.shared.info(
                "Transfer",
                "批量导入结束: 成功=\(succeeded) 失败=\(failed) 取消=\(Task.isCancelled) 平均速度=\(String(format: "%.2f", avgMBs)) MB/s"
            )

            return BatchResult(
                succeeded: succeeded,
                failed: failed,
                cancelled: Task.isCancelled,
                totalBytes: transferred,
                averageBytesPerSecond: avgSpeed,
                errors: errors
            )
        }

        activeTask = task
        return await task.value
    }
}

private actor SpeedProgressTracker {
    private let totalItems: Int
    private let totalBytes: Int64
    private var completedItems = 0
    private var failedCount = 0
    private var bytesTransferred: Int64 = 0
    private var currentFilename = ""
    private var samples: [(time: Date, bytes: Int64)] = []
    private var lastEmitTime = Date.distantPast

    init(totalItems: Int, totalBytes: Int64) {
        self.totalItems = totalItems
        self.totalBytes = totalBytes
    }

    func beginItem(filename: String) -> TransferProgressSnapshot {
        currentFilename = filename
        return snapshot(now: Date())
    }

    func addBytes(_ delta: Int64, filename: String) -> TransferProgressSnapshot? {
        guard delta > 0 else { return nil }
        let now = Date()
        bytesTransferred += delta
        currentFilename = filename
        samples.append((now, delta))
        trimOldSamples(now: now)

        // Throttle UI updates to ~10 Hz to keep main thread silky smooth at 120Hz
        if now.timeIntervalSince(lastEmitTime) >= 0.1 {
            lastEmitTime = now
            return snapshot(now: now)
        }
        return nil
    }

    func markItemFinished(failed: Bool, filename: String) -> TransferProgressSnapshot {
        if failed {
            failedCount += 1
        } else {
            completedItems += 1
        }
        currentFilename = filename
        let now = Date()
        lastEmitTime = now
        return snapshot(now: now)
    }

    func transferredBytes() -> Int64 {
        bytesTransferred
    }

    private func trimOldSamples(now: Date) {
        let cutoff = now.addingTimeInterval(-2.5)
        while let first = samples.first, first.time < cutoff {
            samples.removeFirst()
        }
    }

    private func rollingSpeed(now: Date) -> Double {
        trimOldSamples(now: now)
        guard let oldest = samples.first else { return 0 }
        let window = max(0.25, now.timeIntervalSince(oldest.time))
        let sum = samples.reduce(Int64(0)) { $0 + $1.bytes }
        return Double(sum) / window
    }

    private func snapshot(now: Date) -> TransferProgressSnapshot {
        TransferProgressSnapshot(
            completedItems: completedItems,
            totalItems: totalItems,
            bytesTransferred: bytesTransferred,
            totalBytes: totalBytes,
            currentSpeedBytesPerSecond: rollingSpeed(now: now),
            currentFilename: currentFilename,
            failedCount: failedCount
        )
    }
}
