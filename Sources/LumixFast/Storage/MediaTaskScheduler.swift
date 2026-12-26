import Darwin
import Foundation
import UIKit

/// Strict total-order priority tiers ensuring whatever is currently displayed in front of the user
/// ALWAYS preempts background work across Wi-Fi, USB Auto, and USB External Storage.
public enum CameraWorkPriority: Int, Sendable, Comparable {
    /// Background Wi-Fi catalog paging (`streamRemainingPages`) & low-priority background work.
    case catalogBackground = 10
    /// Off-screen gallery grid prefetch (`prefetchItemsAt`).
    case thumbnailPrefetch = 20
    /// Full-screen preview neighbor prewarm (`+1 / -1 / +2`).
    case previewPrewarm = 30
    /// On-screen visible gallery grid cell thumbnails.
    case visibleThumbnail = 40
    /// The single full-screen photo currently displayed in front of the user.
    case activePreview = 50
    /// User-initiated original file transfer / import (single or batch).
    case activeTransfer = 60

    public static func < (lhs: CameraWorkPriority, rhs: CameraWorkPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// High-level foreground user activity demands tracked via reference-counted tokens.
public enum CameraDemandKind: String, Sendable, Hashable {
    /// User is actively importing original files (single or batch).
    case transfer
    /// Full-screen preview pager is open in front of the user.
    case preview
    /// User is actively dragging or decelerating the gallery scroll view.
    case scrolling
}

/// Thread-safe, synchronous, reference-counted demand controller.
/// Eliminates async race conditions from naive `Task { await gate.setPaused(...) }` patterns:
/// state changes take effect atomically on the calling thread and immediately notify observers
/// and wake eligible waiters.
public final class PriorityDemandController: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let priority: CameraWorkPriority
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var tokens: [UUID: CameraDemandKind] = [:]
    private var counts: [CameraDemandKind: Int] = [:]
    private var activeCounts: [CameraWorkPriority: Int] = [:]
    private var lastForegroundActivityAt: Date = .distantPast
    private var lastCameraMediaActivityAt: Date = .distantPast
    private var waiters: [Waiter] = []
    private var onDemandChangedHandlers: [UUID: @Sendable (Set<CameraDemandKind>) -> Void] = [:]

    public init() {}

    /// Registers an active user-facing demand and returns a token that MUST be paired with `endDemand(_:)`.
    @discardableResult
    public func beginDemand(_ kind: CameraDemandKind) -> UUID {
        let token = UUID()
        let (activeKinds, handlers) = lock.withLock { () -> (Set<CameraDemandKind>, [@Sendable (Set<CameraDemandKind>) -> Void]) in
            tokens[token] = kind
            counts[kind, default: 0] += 1
            return (activeKindsLocked(), Array(onDemandChangedHandlers.values))
        }
        for handler in handlers {
            handler(activeKinds)
        }
        return token
    }

    /// Ends a previously registered demand token and synchronously wakes any newly eligible waiters.
    public func endDemand(_ token: UUID) {
        let (activeKinds, handlers, toWake) = lock.withLock { () -> (Set<CameraDemandKind>, [@Sendable (Set<CameraDemandKind>) -> Void], [CheckedContinuation<Void, Error>]) in
            guard let kind = tokens.removeValue(forKey: token) else {
                return (activeKindsLocked(), [], [])
            }
            let next = max(0, (counts[kind] ?? 1) - 1)
            counts[kind] = next
            return (activeKindsLocked(), Array(onDemandChangedHandlers.values), popEligibleWaitersLocked())
        }
        for cont in toWake {
            cont.resume()
        }
        for handler in handlers {
            handler(activeKinds)
        }
    }

    /// Registers a synchronous observer invoked whenever the active demand set changes.
    @discardableResult
    public func addObserver(_ handler: @escaping @Sendable (Set<CameraDemandKind>) -> Void) -> UUID {
        let id = UUID()
        lock.withLock {
            onDemandChangedHandlers[id] = handler
        }
        return id
    }

    public func removeObserver(_ id: UUID) {
        _ = lock.withLock {
            onDemandChangedHandlers.removeValue(forKey: id)
        }
    }

    public func isDemandActive(_ kind: CameraDemandKind) -> Bool {
        lock.withLock { (counts[kind] ?? 0) > 0 }
    }

    public func beginActivity(priority: CameraWorkPriority) {
        lock.withLock {
            activeCounts[priority, default: 0] += 1
            if priority >= .visibleThumbnail {
                lastForegroundActivityAt = Date()
            }
            if priority >= .thumbnailPrefetch {
                lastCameraMediaActivityAt = Date()
            }
        }
    }

    public func endActivity(priority: CameraWorkPriority) {
        let (toWake, handlers, activeKinds) = lock.withLock { () -> ([CheckedContinuation<Void, Error>], [@Sendable (Set<CameraDemandKind>) -> Void], Set<CameraDemandKind>) in
            let next = max(0, (activeCounts[priority] ?? 1) - 1)
            activeCounts[priority] = next
            if priority >= .visibleThumbnail {
                lastForegroundActivityAt = Date()
            }
            if priority >= .thumbnailPrefetch {
                lastCameraMediaActivityAt = Date()
            }
            let notify = (next == 0) ? Array(onDemandChangedHandlers.values) : []
            return (popEligibleWaitersLocked(), notify, activeKindsLocked())
        }
        for cont in toWake {
            cont.resume()
        }
        for handler in handlers {
            handler(activeKinds)
        }
    }

    /// Returns whether a task of `priority` is permitted to run under the current user-facing demands.
    public func isAllowed(_ priority: CameraWorkPriority) -> Bool {
        lock.withLock { isAllowedLocked(priority) }
    }

    /// Suspends cooperatively until `priority` is permitted under current user-facing demands.
    public func waitUntilAllowed(_ priority: CameraWorkPriority) async throws {
        try Task.checkCancellation()
        if isAllowed(priority) {
            return
        }

        enum ParkOutcome {
            case resumeNow
            case cancelledBeforePark
            case parked
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let outcome: ParkOutcome = lock.withLock {
                    if Task.isCancelled {
                        return .cancelledBeforePark
                    }
                    if isAllowedLocked(priority) {
                        return .resumeNow
                    }
                    waiters.append(Waiter(id: waiterID, priority: priority, continuation: continuation))
                    return .parked
                }
                switch outcome {
                case .resumeNow:
                    continuation.resume()
                case .cancelledBeforePark:
                    continuation.resume(throwing: CancellationError())
                case .parked:
                    break
                }
            }
        } onCancel: {
            let removed = self.lock.withLock { self.removeWaiterLocked(id: waiterID) }
            removed?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Waits until background catalog paging is allowed AND foreground thumbnail/preview traffic
    /// has been quiet for at least `quietMillis` (event-driven with short settle check, zero heavy polling).
    public func waitUntilCatalogBackgroundReady(quietMillis: UInt64 = 180) async throws {
        let quietSec = Double(quietMillis) / 1000.0
        while !Task.isCancelled {
            try await waitUntilAllowed(.catalogBackground)
            try Task.checkCancellation()

            let remaining: TimeInterval = lock.withLock {
                guard isAllowedLocked(.catalogBackground) else { return 0.1 }
                let elapsed = Date().timeIntervalSince(lastCameraMediaActivityAt)
                return max(0, quietSec - elapsed)
            }
            if remaining <= 0.005 {
                return
            }
            try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
        }
        throw CancellationError()
    }

    // MARK: - Locked Helpers

    private func activeKindsLocked() -> Set<CameraDemandKind> {
        var set = Set<CameraDemandKind>()
        for (kind, count) in counts where count > 0 {
            set.insert(kind)
        }
        return set
    }

    private func hasActiveLocked(atOrAbove minPriority: CameraWorkPriority) -> Bool {
        for (prio, count) in activeCounts where prio >= minPriority && count > 0 {
            return true
        }
        return false
    }

    private func isAllowedLocked(_ priority: CameraWorkPriority) -> Bool {
        let transferActive = (counts[.transfer] ?? 0) > 0
        let previewActive = (counts[.preview] ?? 0) > 0
        let scrollingActive = (counts[.scrolling] ?? 0) > 0

        switch priority {
        case .activeTransfer:
            return true
        case .activePreview:
            return !transferActive
        case .visibleThumbnail:
            return !transferActive && !previewActive
        case .previewPrewarm:
            if transferActive { return false }
            if hasActiveLocked(atOrAbove: .activePreview) { return false }
            return true
        case .thumbnailPrefetch:
            if transferActive || previewActive || scrollingActive { return false }
            if hasActiveLocked(atOrAbove: .visibleThumbnail) { return false }
            return true
        case .catalogBackground:
            if transferActive || previewActive || scrollingActive { return false }
            if hasActiveLocked(atOrAbove: .thumbnailPrefetch) { return false }
            return true
        }
    }

    private func popEligibleWaitersLocked() -> [CheckedContinuation<Void, Error>] {
        guard !waiters.isEmpty else { return [] }
        var woken: [CheckedContinuation<Void, Error>] = []
        var remaining: [Waiter] = []
        remaining.reserveCapacity(waiters.count)
        for w in waiters {
            if isAllowedLocked(w.priority) {
                woken.append(w.continuation)
            } else {
                remaining.append(w)
            }
        }
        waiters = remaining
        return woken
    }

    private func removeWaiterLocked(id: UUID) -> Waiter? {
        guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return nil }
        return waiters.remove(at: idx)
    }
}

/// Lock-backed, cancellation-safe, priority-aware permit pool supporting:
/// - Strict priority preemption (`CameraWorkPriority` descending).
/// - LIFO ordering for `.visibleThumbnail` and `.activePreview` (newest viewport item wins).
/// - FIFO ordering for `.thumbnailPrefetch`, `.previewPrewarm`, and `.activeTransfer`.
/// - Dynamic `promote(key:to:)` so an already-queued prefetch/prewarm jumps to #1 when visible.
/// - Synchronous `release()` with zero actor hop or Task allocation overhead.
public final class PriorityPermitPool: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let key: String?
        var priority: CameraWorkPriority
        var order: UInt64
        let continuation: CheckedContinuation<CameraWorkPriority, Error>
    }

    private let lock = NSLock()
    private let demandController: PriorityDemandController?
    private var permits: Int
    private var nextOrder: UInt64 = 0
    private var waiters: [Waiter] = []
    private var observerID: UUID?

    public init(value: Int, demandController: PriorityDemandController? = nil) {
        self.permits = max(1, value)
        self.demandController = demandController
        if let demandController {
            self.observerID = demandController.addObserver { [weak self] _ in
                self?.wakeEligibleIfPermitsAvailable()
            }
        }
    }

    deinit {
        if let observerID {
            demandController?.removeObserver(observerID)
        }
    }

    /// Acquires a permit at `priority`, respecting `demandController` if configured, and returns
    /// the effective priority at grant time (which may have been boosted via `promote(key:to:)`).
    @discardableResult
    public func acquire(priority: CameraWorkPriority, key: String? = nil) async throws -> CameraWorkPriority {
        try Task.checkCancellation()

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CameraWorkPriority, Error>) in
                let action: Int = lock.withLock {
                    if Task.isCancelled {
                        return -1
                    }
                    let allowed = demandController?.isAllowed(priority) ?? true
                    let hasHigherWaiting = waiters.contains { $0.priority > priority && (demandController?.isAllowed($0.priority) ?? true) }
                    if permits > 0 && allowed && !hasHigherWaiting {
                        permits -= 1
                        return 1
                    }
                    nextOrder &+= 1
                    waiters.append(Waiter(
                        id: waiterID,
                        key: key,
                        priority: priority,
                        order: nextOrder,
                        continuation: continuation
                    ))
                    return 0
                }
                if action == 1 {
                    continuation.resume(returning: priority)
                } else if action == -1 {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let removed = self.lock.withLock { () -> Waiter? in
                guard let idx = self.waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                return self.waiters.remove(at: idx)
            }
            removed?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Promotes any queued waiter matching `key` to `newPriority` (and refreshes its LIFO order).
    public func promote(key: String, to newPriority: CameraWorkPriority) {
        let toWake = lock.withLock { () -> (CheckedContinuation<CameraWorkPriority, Error>, CameraWorkPriority)? in
            var promoted = false
            for idx in waiters.indices where waiters[idx].key == key {
                if newPriority > waiters[idx].priority {
                    waiters[idx].priority = newPriority
                    nextOrder &+= 1
                    waiters[idx].order = nextOrder
                    promoted = true
                }
            }
            guard promoted, permits > 0, let next = popBestEligibleWaiterLocked() else { return nil }
            permits -= 1
            return next
        }
        if let (cont, prio) = toWake {
            cont.resume(returning: prio)
        }
    }

    /// Synchronously releases a permit and wakes the highest-priority eligible waiter.
    public func release() {
        let next = lock.withLock { () -> (CheckedContinuation<CameraWorkPriority, Error>, CameraWorkPriority)? in
            if let entry = popBestEligibleWaiterLocked() {
                return entry
            }
            permits += 1
            return nil
        }
        if let (cont, prio) = next {
            cont.resume(returning: prio)
        }
    }

    private func wakeEligibleIfPermitsAvailable() {
        let woken = lock.withLock { () -> [(CheckedContinuation<CameraWorkPriority, Error>, CameraWorkPriority)] in
            var list: [(CheckedContinuation<CameraWorkPriority, Error>, CameraWorkPriority)] = []
            while permits > 0, let entry = popBestEligibleWaiterLocked() {
                permits -= 1
                list.append(entry)
            }
            return list
        }
        for (cont, prio) in woken {
            cont.resume(returning: prio)
        }
    }

    private func popBestEligibleWaiterLocked() -> (CheckedContinuation<CameraWorkPriority, Error>, CameraWorkPriority)? {
        var bestIdx: Int?
        for idx in waiters.indices {
            let candidate = waiters[idx]
            if let demandController, !demandController.isAllowed(candidate.priority) {
                continue
            }
            guard let curBest = bestIdx else {
                bestIdx = idx
                continue
            }
            let current = waiters[curBest]
            if candidate.priority != current.priority {
                if candidate.priority > current.priority {
                    bestIdx = idx
                }
            } else {
                // LIFO for user-visible cells & active preview; FIFO for prefetch / prewarm / transfer
                let useLIFO = (candidate.priority == .visibleThumbnail || candidate.priority == .activePreview)
                if useLIFO ? (candidate.order > current.order) : (candidate.order < current.order) {
                    bestIdx = idx
                }
            }
        }
        guard let idx = bestIdx else { return nil }
        let removed = waiters.remove(at: idx)
        return (removed.continuation, removed.priority)
    }
}

/// Deduplicates concurrent image requests for the same logical key across gallery cells,
/// prefetchers, preview pages, and neighbor prewarmers.
/// - Joining an existing in-flight request never duplicates camera I/O.
/// - Joining at a higher priority immediately calls `onPromote` to boost the underlying queued/active job.
/// - Cancelling one subscriber ONLY cancels the underlying work task when ZERO subscribers remain!
public final class InFlightImageCoalescer: @unchecked Sendable {
    private struct Subscriber {
        let id: UUID
        let priority: CameraWorkPriority
        let continuation: CheckedContinuation<UIImage, Error>
    }

    private final class Entry: @unchecked Sendable {
        var highestPriority: CameraWorkPriority
        var subscribers: [Subscriber] = []
        var workTask: Task<Void, Never>?
        let onPromote: (@Sendable (CameraWorkPriority) -> Void)?

        init(priority: CameraWorkPriority, onPromote: (@Sendable (CameraWorkPriority) -> Void)?) {
            self.highestPriority = priority
            self.onPromote = onPromote
        }
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    public init() {}

    /// Fetches or joins an in-flight image load for `key`.
    public func load(
        key: String,
        priority: CameraWorkPriority,
        onPromote: (@Sendable (CameraWorkPriority) -> Void)? = nil,
        work: @escaping @Sendable () async throws -> UIImage
    ) async throws -> UIImage {
        try Task.checkCancellation()
        let subID = UUID()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UIImage, Error>) in
                var shouldStartWork = false
                var promoteCallback: (@Sendable (CameraWorkPriority) -> Void)?
                var promotePriority: CameraWorkPriority?
                var entryRef: Entry?

                let cancelledEarly = lock.withLock { () -> Bool in
                    if Task.isCancelled {
                        return true
                    }
                    if let existing = entries[key] {
                        existing.subscribers.append(Subscriber(id: subID, priority: priority, continuation: continuation))
                        if priority > existing.highestPriority {
                            existing.highestPriority = priority
                            promoteCallback = existing.onPromote
                            promotePriority = priority
                        }
                        return false
                    } else {
                        let created = Entry(priority: priority, onPromote: onPromote)
                        created.subscribers.append(Subscriber(id: subID, priority: priority, continuation: continuation))
                        entries[key] = created
                        entryRef = created
                        shouldStartWork = true
                        return false
                    }
                }

                if cancelledEarly {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                if let cb = promoteCallback, let prio = promotePriority {
                    cb(prio)
                }

                if shouldStartWork, let entry = entryRef {
                    let taskPriority: TaskPriority = priority >= .visibleThumbnail ? .userInitiated : .utility
                    let task = Task.detached(priority: taskPriority) { [weak self] in
                        let result: Result<UIImage, Error>
                        do {
                            let img = try await work()
                            result = .success(img)
                        } catch {
                            result = .failure(error)
                        }
                        self?.complete(key: key, entry: entry, result: result)
                    }
                    let cancelNow = lock.withLock { () -> Bool in
                        guard entries[key] === entry else { return true }
                        entry.workTask = task
                        return entry.subscribers.isEmpty
                    }
                    if cancelNow {
                        task.cancel()
                    }
                }
            }
        } onCancel: {
            self.cancelSubscriber(key: key, subscriberID: subID)
        }
    }

    /// Cancels all in-flight entries whose highest active priority is strictly below `threshold`
    /// (e.g., cancels stale `.previewPrewarm` entries when the user swipes to a different `.activePreview`!).
    public func cancelAll(below threshold: CameraWorkPriority, excludingKey: String? = nil) {
        let toCancel = lock.withLock { () -> [(Task<Void, Never>?, [Subscriber])] in
            var victims: [(Task<Void, Never>?, [Subscriber])] = []
            let keys = Array(entries.keys)
            for key in keys {
                if key == excludingKey { continue }
                guard let entry = entries[key], entry.highestPriority < threshold else { continue }
                entries.removeValue(forKey: key)
                victims.append((entry.workTask, entry.subscribers))
                entry.subscribers.removeAll()
            }
            return victims
        }
        for (task, subs) in toCancel {
            task?.cancel()
            for sub in subs {
                sub.continuation.resume(throwing: CancellationError())
            }
        }
    }

    private func cancelSubscriber(key: String, subscriberID: UUID) {
        let (removedSub, taskToCancel) = lock.withLock { () -> (Subscriber?, Task<Void, Never>?) in
            guard let entry = entries[key],
                  let idx = entry.subscribers.firstIndex(where: { $0.id == subscriberID }) else {
                return (nil, nil)
            }
            let sub = entry.subscribers.remove(at: idx)
            if entry.subscribers.isEmpty {
                entries.removeValue(forKey: key)
                return (sub, entry.workTask)
            }
            // Recompute highest remaining priority
            entry.highestPriority = entry.subscribers.map(\.priority).max() ?? .catalogBackground
            return (sub, nil)
        }
        taskToCancel?.cancel()
        removedSub?.continuation.resume(throwing: CancellationError())
    }

    private func complete(key: String, entry: Entry, result: Result<UIImage, Error>) {
        let subs = lock.withLock { () -> [Subscriber] in
            guard entries[key] === entry else { return [] }
            entries.removeValue(forKey: key)
            let list = entry.subscribers
            entry.subscribers.removeAll()
            return list
        }
        for sub in subs {
            switch result {
            case .success(let img):
                sub.continuation.resume(returning: img)
            case .failure(let err):
                sub.continuation.resume(throwing: err)
            }
        }
    }
}

/// High-speed, zero-per-chunk-allocation POSIX streaming file copier (4 MB page-aligned buffer).
/// Maximizes sequential USB-C MSC / SD card throughput while reporting exact byte deltas
/// and cleaning up partial destination files cleanly on cancellation or I/O error.
public enum FastFileStreamer {
    public static let defaultChunkBytes = 4 * 1024 * 1024 // 4 MB sequential USB-C optimal chunk

    public static func streamCopy(
        from sourceURL: URL,
        into tempDir: URL,
        fileExtension: String,
        accessSecurityScope: Bool = false,
        chunkSize: Int = defaultChunkBytes,
        onBytesDelta: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let scoped = accessSecurityScope ? sourceURL.startAccessingSecurityScopedResource() : false
            defer {
                if scoped { sourceURL.stopAccessingSecurityScopedResource() }
            }

            let fm = FileManager.default
            if !fm.fileExists(atPath: tempDir.path) {
                try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
            }
            let safeExt = fileExtension.isEmpty ? "bin" : fileExtension
            let destURL = tempDir.appendingPathComponent("\(UUID().uuidString).\(safeExt)")
            guard fm.createFile(atPath: destURL.path, contents: nil) else {
                throw CameraSourceError.downloadFailed(L10n.tr("error.download.create_temp_failed", destURL.lastPathComponent))
            }

            let srcFD: Int32 = sourceURL.withUnsafeFileSystemRepresentation { ptr in
                guard let ptr else { return -1 }
                return Darwin.open(ptr, O_RDONLY)
            }
            guard srcFD >= 0 else {
                let err = errno
                try? fm.removeItem(at: destURL)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
            }
            defer { Darwin.close(srcFD) }

            let dstFD: Int32 = destURL.withUnsafeFileSystemRepresentation { ptr in
                guard let ptr else { return -1 }
                return Darwin.open(ptr, O_WRONLY | O_TRUNC)
            }
            guard dstFD >= 0 else {
                let err = errno
                try? fm.removeItem(at: destURL)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
            }
            defer { Darwin.close(dstFD) }

            let effectiveChunk = max(64 * 1024, chunkSize)
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: effectiveChunk, alignment: 4096)
            defer { buffer.deallocate() }

            var succeeded = false
            defer {
                if !succeeded {
                    try? fm.removeItem(at: destURL)
                }
            }

            while true {
                if Task.isCancelled {
                    throw CameraSourceError.cancelled
                }
                let bytesRead = Darwin.read(srcFD, buffer, effectiveChunk)
                if bytesRead == 0 {
                    break
                }
                if bytesRead < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
                }

                var totalWritten = 0
                while totalWritten < bytesRead {
                    let written = Darwin.write(dstFD, buffer.advanced(by: totalWritten), bytesRead - totalWritten)
                    if written < 0 {
                        let err = errno
                        if err == EINTR { continue }
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
                    }
                    totalWritten += written
                }
                onBytesDelta?(Int64(bytesRead))
            }

            succeeded = true
            return destURL
        }.value
    }
}
