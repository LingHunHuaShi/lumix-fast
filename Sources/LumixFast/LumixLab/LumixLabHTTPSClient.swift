import CryptoKit
import Foundation
import Security

public enum LumixLabHTTPError: LocalizedError, Sendable {
    case invalidBaseURL
    case notAuthenticated
    case httpStatus(Int)
    case malformedResponse
    case cameraRejected(code: Int?, detail: String)
    case certificateMismatch
    case transport(String)
    case timedOut(String)

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            return L10n.tr("error.http.invalid_url")
        case .notAuthenticated:
            return L10n.tr("error.http.not_authenticated")
        case .httpStatus(let code):
            return L10n.tr("error.http.status", code)
        case .malformedResponse:
            return L10n.tr("error.http.malformed")
        case .cameraRejected(let code, let detail):
            if let code {
                return L10n.tr("error.http.camera_rejected_code", code, detail)
            }
            return L10n.tr("error.http.camera_rejected", detail)
        case .certificateMismatch:
            return L10n.tr("error.http.cert_mismatch")
        case .transport(let detail), .timedOut(let detail):
            return L10n.tr("error.http.transport", detail)
        }
    }

    public var isLinkFailure: Bool {
        switch self {
        case .notAuthenticated, .invalidBaseURL, .certificateMismatch:
            return true
        case .httpStatus(let code):
            return code == 401 || code == 403
        case .transport, .timedOut, .malformedResponse, .cameraRejected:
            return false
        }
    }

    public var isTimeout: Bool {
        if case .timedOut = self { return true }
        return false
    }

    public var isTransientCameraBusyOrTransport: Bool {
        switch self {
        case .transport, .timedOut:
            return true
        case .httpStatus(let code):
            return code == 429 || code == 500 || code == 502 || code == 503 || code == 504
        case .cameraRejected(let code, let detail):
            if code == 401 { return false }
            let lower = detail.lowercased()
            if lower.contains("busy") || lower.contains("critical") || lower.contains("db") {
                return true
            }
            return code == 403 || code == 503
        default:
            return false
        }
    }
}

/// Strict leaf-certificate SHA-256 pinning delegate for Panasonic LUMIX Lab HTTPS (`:443`) sessions.
private class LumixLabPinningDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    fileprivate let lock = NSLock()
    private let expectedFingerprintProvider: @Sendable () -> Data?
    private var rejectedTaskIDs: Set<Int> = []
    private var sessionPinRejected = false

    init(expectedFingerprintProvider: @escaping @Sendable () -> Data?) {
        self.expectedFingerprintProvider = expectedFingerprintProvider
        super.init()
    }

    func resetRejectionState() {
        lock.withLock {
            rejectedTaskIDs.removeAll()
            sessionPinRejected = false
        }
    }

    func wasPinRejected() -> Bool {
        lock.withLock { sessionPinRejected || !rejectedTaskIDs.isEmpty }
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, taskID: nil, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, taskID: task.taskIdentifier, completionHandler: completionHandler)
    }

    fileprivate func handleChallenge(
        _ challenge: URLAuthenticationChallenge,
        taskID: Int?,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        // Fail closed: require a non-empty 32-byte SHA-256 fingerprint read over BLE.
        guard let expected = expectedFingerprintProvider(),
              expected.count == 32,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            markRejected(taskID: taskID)
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        let der = SecCertificateCopyData(leaf) as Data
        let digest = Data(SHA256.hash(data: der))
        guard digest == expected else {
            DebugLogger.shared.error(
                "HTTPS",
                "TLS 证书指纹不匹配: expected=\(LumixLabCodec.hexString(expected.prefix(6)))..., actual=\(LumixLabCodec.hexString(digest.prefix(6)))..."
            )
            markRejected(taskID: taskID)
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        lock.withLock { sessionPinRejected = false }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    fileprivate func markRejected(taskID: Int?) {
        lock.withLock {
            sessionPinRejected = true
            if let taskID {
                rejectedTaskIDs.insert(taskID)
            }
        }
    }
}

private struct StreamAttemptResult: Sendable {
    let statusCode: Int
    let bytesWritten: Int64
    let errorBody: Data
    let jsonErrorDetected: Bool
}

private final class TransferTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    func setAndResume(_ t: URLSessionDataTask) -> Bool {
        lock.withLock {
            task = t
            if cancelled {
                return false
            }
            t.resume()
            return true
        }
    }

    func cancel() {
        let t = lock.withLock { () -> URLSessionDataTask? in
            cancelled = true
            return task
        }
        t?.cancel()
    }
}

private final class TransferStreamSink: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private let reject200Status: Bool
    private let onBytesChunk: (@Sendable (Int64) -> Void)?
    private var statusCode: Int?
    private var isSuccessStatus = false
    private var rejectedFullBody = false
    private var jsonErrorDetected = false
    private var bytesWritten: Int64 = 0
    private var errorBody = Data()
    private var writeError: Error?
    private var finished = false
    private var continuation: CheckedContinuation<StreamAttemptResult, Error>?

    init(
        handle: FileHandle,
        reject200Status: Bool,
        onBytesChunk: (@Sendable (Int64) -> Void)?,
        continuation: CheckedContinuation<StreamAttemptResult, Error>
    ) {
        self.handle = handle
        self.reject200Status = reject200Status
        self.onBytesChunk = onBytesChunk
        self.continuation = continuation
    }

    func receive(response: URLResponse) -> URLSession.ResponseDisposition {
        guard let http = response as? HTTPURLResponse else {
            return .allow
        }
        if reject200Status && http.statusCode == 200 {
            lock.withLock {
                statusCode = http.statusCode
                isSuccessStatus = false
                rejectedFullBody = true
                jsonErrorDetected = false
            }
            return .cancel
        }
        let isJSON = (http.mimeType?.lowercased().contains("json") == true)
        lock.withLock {
            statusCode = http.statusCode
            jsonErrorDetected = isJSON
            isSuccessStatus = (200...299).contains(http.statusCode) && !isJSON
        }
        return .allow
    }

    func receive(data: Data) -> Error? {
        let (shouldWrite, chunkCallback): (Bool, (@Sendable (Int64) -> Void)?) = lock.withLock {
            if finished { return (false, nil) }
            if isSuccessStatus {
                return (true, onBytesChunk)
            }
            if errorBody.count < 2048 {
                let remaining = 2048 - errorBody.count
                errorBody.append(data.prefix(remaining))
            }
            return (false, nil)
        }
        guard shouldWrite else { return nil }
        do {
            try handle.write(contentsOf: data)
        } catch {
            lock.withLock {
                if writeError == nil { writeError = error }
            }
            return error
        }
        let delta = Int64(data.count)
        if delta > 0 {
            lock.withLock { bytesWritten += delta }
            chunkCallback?(delta)
        }
        return nil
    }

    func finish(error: Error?, pinRejected: Bool) {
        let taken: (CheckedContinuation<StreamAttemptResult, Error>?, Int?, Int64, Data, Error?, Bool, Bool) = lock.withLock {
            guard !finished else { return (nil, nil, 0, Data(), nil, false, false) }
            finished = true
            let cont = continuation
            continuation = nil
            return (cont, statusCode, bytesWritten, errorBody, writeError, rejectedFullBody, jsonErrorDetected)
        }
        guard let cont = taken.0 else { return }

        if taken.5, let code = taken.1 {
            cont.resume(returning: StreamAttemptResult(statusCode: code, bytesWritten: 0, errorBody: Data(), jsonErrorDetected: false))
            return
        }
        if let ioErr = taken.4 {
            cont.resume(throwing: ioErr)
            return
        }
        if let error {
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                if pinRejected {
                    cont.resume(throwing: LumixLabHTTPError.certificateMismatch)
                } else {
                    cont.resume(throwing: CancellationError())
                }
            } else if pinRejected {
                cont.resume(throwing: LumixLabHTTPError.certificateMismatch)
            } else if (error as? URLError)?.code == .timedOut {
                cont.resume(throwing: LumixLabHTTPError.timedOut(error.localizedDescription))
            } else {
                cont.resume(throwing: LumixLabHTTPError.transport(error.localizedDescription))
            }
            return
        }
        guard let code = taken.1 else {
            cont.resume(throwing: LumixLabHTTPError.malformedResponse)
            return
        }
        cont.resume(returning: StreamAttemptResult(statusCode: code, bytesWritten: taken.2, errorBody: taken.3, jsonErrorDetected: taken.6))
    }
}

/// Pinning-aware streaming delegate that writes incoming HTTP body chunks directly into the target `FileHandle`.
private final class LumixLabTransferDelegate: LumixLabPinningDelegate, URLSessionDataDelegate, @unchecked Sendable {
    private let sinkLock = NSLock()
    private var sinks: [Int: TransferStreamSink] = [:]

    func register(taskID: Int, sink: TransferStreamSink) {
        sinkLock.withLock { sinks[taskID] = sink }
    }

    func cancelAndFinish(taskID: Int) {
        guard let sink = unregister(taskID: taskID) else { return }
        sink.finish(error: CancellationError(), pinRejected: false)
    }

    private func unregister(taskID: Int) -> TransferStreamSink? {
        sinkLock.withLock { sinks.removeValue(forKey: taskID) }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let sink = sinkLock.withLock { sinks[dataTask.taskIdentifier] }
        let disposition = sink?.receive(response: response) ?? .allow
        completionHandler(disposition)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let sink = sinkLock.withLock { sinks[dataTask.taskIdentifier] }
        if let writeErr = sink?.receive(data: data) {
            DebugLogger.shared.error("HTTPS", "流式写入文件失败: \(writeErr.localizedDescription)")
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let sink = unregister(taskID: task.taskIdentifier) else { return }
        sink.finish(error: error, pinRejected: wasPinRejected())
    }
}

/// Fair, cancellation-safe gate preventing concurrent `/media/gallery/info` or downloads
/// from colliding with thumbnail traffic on S5M2's single embedded media/SD subsystem.
private final class CameraMediaGate: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let isExclusive: Bool
        let highPriority: Bool
        let order: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }

    private let maxConcurrentThumbnails = 2
    private let lock = NSLock()
    private var activeThumbnails = 0
    private var activeExclusive = false
    private var nextOrder: UInt64 = 0
    private var waiters: [Waiter] = []

    func acquireThumbnail() async throws {
        try await acquire(isExclusive: false, highPriority: false)
    }

    func releaseThumbnail() {
        let toWake = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            activeThumbnails = max(0, activeThumbnails - 1)
            return drainLocked()
        }
        for cont in toWake {
            cont.resume()
        }
    }

    func acquireExclusive(highPriority: Bool) async throws {
        try await acquire(isExclusive: true, highPriority: highPriority)
    }

    func releaseExclusive() {
        let toWake = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            activeExclusive = false
            return drainLocked()
        }
        for cont in toWake {
            cont.resume()
        }
    }

    private func acquire(isExclusive: Bool, highPriority: Bool) async throws {
        try Task.checkCancellation()
        let waiterID = UUID()

        enum Outcome {
            case granted
            case cancelled
            case parked
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let outcome: Outcome = lock.withLock {
                    if Task.isCancelled {
                        return .cancelled
                    }
                    if isExclusive {
                        let blockedByHigherOrFair = !highPriority && waiters.contains(where: { $0.highPriority || !$0.isExclusive })
                        if !activeExclusive && activeThumbnails == 0 && !blockedByHigherOrFair {
                            activeExclusive = true
                            return .granted
                        }
                    } else {
                        if !activeExclusive && activeThumbnails < maxConcurrentThumbnails && !waiters.contains(where: { $0.isExclusive && $0.highPriority }) {
                            activeThumbnails += 1
                            return .granted
                        }
                    }
                    nextOrder &+= 1
                    waiters.append(Waiter(
                        id: waiterID,
                        isExclusive: isExclusive,
                        highPriority: highPriority,
                        order: nextOrder,
                        continuation: continuation
                    ))
                    return .parked
                }
                switch outcome {
                case .granted:
                    continuation.resume()
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                case .parked:
                    break
                }
            }
        } onCancel: {
            let (removed, toWake) = self.lock.withLock { () -> (Waiter?, [CheckedContinuation<Void, Error>]) in
                guard let idx = self.waiters.firstIndex(where: { $0.id == waiterID }) else {
                    return (nil, [])
                }
                let w = self.waiters.remove(at: idx)
                return (w, self.drainLocked())
            }
            removed?.continuation.resume(throwing: CancellationError())
            for cont in toWake {
                cont.resume()
            }
        }
    }

    private func drainLocked() -> [CheckedContinuation<Void, Error>] {
        guard !activeExclusive, !waiters.isEmpty else { return [] }
        var woken: [CheckedContinuation<Void, Error>] = []

        // (a) High-priority exclusive waiter blocks new thumbnails until activeThumbnails hits 0.
        if let highIdx = earliestWaiterIndexLocked(where: { $0.isExclusive && $0.highPriority }) {
            if activeThumbnails == 0 {
                let w = waiters.remove(at: highIdx)
                activeExclusive = true
                woken.append(w.continuation)
            }
            return woken
        }

        // (b) Shared thumbnail waiters run up to maxConcurrentThumbnails.
        while activeThumbnails < maxConcurrentThumbnails {
            guard let thumbIdx = earliestWaiterIndexLocked(where: { !$0.isExclusive }) else {
                break
            }
            let w = waiters.remove(at: thumbIdx)
            activeThumbnails += 1
            woken.append(w.continuation)
        }

        // (c) Low-priority exclusive waiter runs only when the wire is completely idle.
        if activeThumbnails == 0,
           let lowIdx = earliestWaiterIndexLocked(where: { $0.isExclusive }) {
            let w = waiters.remove(at: lowIdx)
            activeExclusive = true
            woken.append(w.continuation)
        }

        return woken
    }

    private func earliestWaiterIndexLocked(where predicate: (Waiter) -> Bool) -> Int? {
        var bestIdx: Int?
        var bestOrder: UInt64 = .max
        for (idx, w) in waiters.enumerated() where predicate(w) {
            if w.order < bestOrder {
                bestOrder = w.order
                bestIdx = idx
            }
        }
        return bestIdx
    }
}

/// Thread-safe HTTPS `:443` client for the Panasonic LUMIX Lab JSON REST API with isolated
/// control, media thumbnail, and chunked `Range` transfer pools.
public final class LumixLabHTTPSClient: @unchecked Sendable {
    private static let chunkedDownloadThreshold: Int64 = 16 * 1024 * 1024 // 16 MiB
    private static let downloadChunkSize: Int64 = 8 * 1024 * 1024         // 8 MiB chunks

    private struct State {
        var baseURL: URL = URL(string: "https://192.168.54.1/")!
        var pinnedFingerprint: Data?
        var authToken: String?
        var useUnquotedAuthorization: Bool = false
        var generation: UInt64 = 0
    }

    private let lock = NSLock()
    private var state = State()
    private let mediaGate = CameraMediaGate()

    private let controlDelegate: LumixLabPinningDelegate
    private let thumbDelegate: LumixLabPinningDelegate
    private let transferDelegate: LumixLabTransferDelegate

    private let controlSession: URLSession
    private let thumbSession: URLSession
    private let transferSession: URLSession

    public init() {
        let fpBox = FingerprintBox()
        self.fpBox = fpBox
        let provider: @Sendable () -> Data? = { fpBox.current }

        self.controlDelegate = LumixLabPinningDelegate(expectedFingerprintProvider: provider)
        self.thumbDelegate = LumixLabPinningDelegate(expectedFingerprintProvider: provider)
        self.transferDelegate = LumixLabTransferDelegate(expectedFingerprintProvider: provider)

        let controlCfg = URLSessionConfiguration.ephemeral
        controlCfg.httpMaximumConnectionsPerHost = 1
        controlCfg.timeoutIntervalForRequest = 15
        controlCfg.timeoutIntervalForResource = 25
        controlCfg.waitsForConnectivity = false
        controlCfg.urlCache = nil
        controlCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.controlSession = URLSession(configuration: controlCfg, delegate: controlDelegate, delegateQueue: nil)

        let thumbCfg = URLSessionConfiguration.ephemeral
        thumbCfg.httpMaximumConnectionsPerHost = 2
        thumbCfg.timeoutIntervalForRequest = 8
        thumbCfg.timeoutIntervalForResource = 14
        thumbCfg.waitsForConnectivity = false
        thumbCfg.urlCache = nil
        thumbCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.thumbSession = URLSession(configuration: thumbCfg, delegate: thumbDelegate, delegateQueue: nil)

        let transferCfg = URLSessionConfiguration.ephemeral
        transferCfg.httpMaximumConnectionsPerHost = 1
        transferCfg.timeoutIntervalForRequest = 30
        transferCfg.timeoutIntervalForResource = 300
        transferCfg.waitsForConnectivity = false
        transferCfg.urlCache = nil
        transferCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.transferSession = URLSession(configuration: transferCfg, delegate: transferDelegate, delegateQueue: nil)
    }

    private let fpBox: FingerprintBox

    private final class FingerprintBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Data?
        var current: Data? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    // MARK: - Session Configuration

    public func configure(host: String, pinnedFingerprint: Data) throws {
        guard let url = URL(string: "https://\(host)/") else {
            throw LumixLabHTTPError.invalidBaseURL
        }
        fpBox.current = pinnedFingerprint
        lock.withLock {
            state.baseURL = url
            state.pinnedFingerprint = pinnedFingerprint
            state.authToken = nil
            state.useUnquotedAuthorization = false
            state.generation &+= 1
        }
        controlDelegate.resetRejectionState()
        thumbDelegate.resetRejectionState()
        transferDelegate.resetRejectionState()
        controlSession.reset {}
        thumbSession.reset {}
        transferSession.reset {}
    }

    public func reset() {
        lock.withLock {
            state.authToken = nil
            state.useUnquotedAuthorization = false
            state.generation &+= 1
        }
        controlSession.getAllTasks { $0.forEach { $0.cancel() } }
        thumbSession.getAllTasks { $0.forEach { $0.cancel() } }
        transferSession.getAllTasks { $0.forEach { $0.cancel() } }
    }

    public var isAuthenticated: Bool {
        lock.withLock { state.authToken?.isEmpty == false }
    }

    // MARK: - Auth & Control Endpoints

    /// Authenticates with `POST /auth` (retries once after 5s on initial camera warmup rejection).
    public func authenticate(
        appInfo: String = LumixLabConstants.appInfoText,
        uuid: UUID,
        friendlyName: String
    ) async throws -> String {
        let compactUUID = uuid.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        do {
            return try await performAuthenticate(appInfo: appInfo, compactUUID: compactUUID, friendlyName: friendlyName)
        } catch let err as LumixLabHTTPError {
            switch err {
            case .cameraRejected, .malformedResponse:
                DebugLogger.shared.warn("HTTPS", "首次 /auth 被拒绝（\(err.localizedDescription)），5 秒后按 LUMIX Lab 策略重试一次")
                try await Task.sleep(nanoseconds: 5_000_000_000)
                try Task.checkCancellation()
                return try await performAuthenticate(appInfo: appInfo, compactUUID: compactUUID, friendlyName: friendlyName)
            default:
                throw err
            }
        }
    }

    private func performAuthenticate(
        appInfo: String,
        compactUUID: String,
        friendlyName: String
    ) async throws -> String {
        let startGen = lock.withLock { state.generation }
        let req = LumixLabAuthRequest(appInfo: appInfo, uuid: compactUUID, friendlyName: friendlyName)
        let body = try JSONEncoder().encode(req)
        let (data, gen, _) = try await performDataRequest(
            session: controlSession,
            delegate: controlDelegate,
            path: "auth",
            body: body,
            requiresAuth: false,
            contentType: "application/json",
            accept: "application/json",
            timeout: 15
        )
        let decoded: LumixLabAuthResponse
        do {
            decoded = try JSONDecoder().decode(LumixLabAuthResponse.self, from: data)
        } catch {
            DebugLogger.shared.error("HTTPS", "/auth 解码失败: \(Self.previewText(data))")
            throw LumixLabHTTPError.malformedResponse
        }
        try validateHeader(decoded.header, generation: gen, expectedToken: nil)
        guard let token = decoded.data?.authToken, !token.isEmpty else {
            throw LumixLabHTTPError.malformedResponse
        }
        lock.withLock {
            if state.generation == startGen {
                state.authToken = token
            }
        }
        DebugLogger.shared.info("HTTPS", "/auth 鉴权成功")
        return token
    }

    private func withExclusiveMediaAccess<T>(highPriority: Bool, _ operation: () async throws -> T) async throws -> T {
        try await mediaGate.acquireExclusive(highPriority: highPriority)
        defer { mediaGate.releaseExclusive() }
        return try await operation()
    }

    private func withThumbnailMediaAccess<T>(_ operation: () async throws -> T) async throws -> T {
        try await mediaGate.acquireThumbnail()
        defer { mediaGate.releaseThumbnail() }
        return try await operation()
    }

    private func validateBinaryPayloadNotJSONError(
        _ data: Data,
        forceJSONCheck: Bool = false,
        generation: UInt64,
        expectedToken: String?
    ) throws {
        let firstNonWS = data.first(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0D && $0 != 0x0A })
        guard forceJSONCheck || (data.count < 4096 && firstNonWS == UInt8(ascii: "{")) else {
            return
        }
        if let decoded = try? JSONDecoder().decode(LumixLabEmptyResponse.self, from: data),
           decoded.header != nil {
            try validateHeader(decoded.header, generation: generation, expectedToken: expectedToken)
            throw LumixLabHTTPError.malformedResponse
        }
        if forceJSONCheck {
            throw LumixLabHTTPError.malformedResponse
        }
    }

    /// Selects SD slot (`"SD1"` or `"SD2"`) with up to 5 backoff retries while the camera initializes its media DB.
    public func setCurrentSD(_ slot: String) async throws {
        var lastError: Error?
        for attempt in 1...5 {
            try Task.checkCancellation()
            do {
                let body = try JSONEncoder().encode(LumixLabCurrentSDRequest(currentSD: slot))
                let (data, gen, token) = try await withExclusiveMediaAccess(highPriority: true) {
                    try await performDataRequest(
                        session: controlSession,
                        delegate: controlDelegate,
                        path: "media/gallery/current-sd",
                        body: body,
                        requiresAuth: true,
                        contentType: "application/json",
                        accept: "application/json",
                        timeout: 12
                    )
                }
                let decoded = try JSONDecoder().decode(LumixLabCurrentSDResponse.self, from: data)
                try validateHeader(decoded.header, generation: gen, expectedToken: token)
                guard decoded.data?.result == 0 else {
                    throw LumixLabHTTPError.cameraRejected(
                        code: decoded.header?.responseCode,
                        detail: L10n.tr("error.http.switch_slot", slot, decoded.data?.result.map(String.init) ?? "nil")
                    )
                }
                return
            } catch {
                lastError = error
                if attempt < 5 {
                    try await Task.sleep(nanoseconds: UInt64(attempt) * 400_000_000)
                }
            }
        }
        throw lastError ?? LumixLabHTTPError.malformedResponse
    }

    public func fetchCount() async throws -> Int {
        let body = try JSONEncoder().encode(LumixLabCountRequest(rating: nil, date: nil))
        var lastError: Error?
        for attempt in 1...4 {
            try Task.checkCancellation()
            do {
                let (data, gen, token) = try await withExclusiveMediaAccess(highPriority: true) {
                    try await performDataRequest(
                        session: controlSession,
                        delegate: controlDelegate,
                        path: "media/gallery/count",
                        body: body,
                        requiresAuth: true,
                        contentType: "application/json",
                        accept: "application/json",
                        timeout: 12
                    )
                }
                let decoded = try JSONDecoder().decode(LumixLabCountResponse.self, from: data)
                try validateHeader(decoded.header, generation: gen, expectedToken: token)
                return decoded.data?.count ?? 0
            } catch let err as LumixLabHTTPError where err.isTransientCameraBusyOrTransport && attempt < 4 {
                lastError = err
                try await Task.sleep(nanoseconds: UInt64(attempt) * 350_000_000)
            }
        }
        throw lastError ?? LumixLabHTTPError.malformedResponse
    }

    public func fetchGalleryInfo(startIndex: Int, limit: Int, highPriority: Bool = true) async throws -> [LumixLabGalleryItem] {
        let req = LumixLabGalleryInfoRequest(startIndex: startIndex, limit: limit, rating: nil, date: nil)
        let body = try JSONEncoder().encode(req)
        var lastError: Error?
        for attempt in 1...4 {
            try Task.checkCancellation()
            do {
                let (data, gen, token) = try await withExclusiveMediaAccess(highPriority: highPriority) {
                    try await performDataRequest(
                        session: controlSession,
                        delegate: controlDelegate,
                        path: "media/gallery/info",
                        body: body,
                        requiresAuth: true,
                        contentType: "application/json",
                        accept: "application/json",
                        timeout: 15
                    )
                }
                let decoded = try JSONDecoder().decode(LumixLabGalleryResponse.self, from: data)
                try validateHeader(decoded.header, generation: gen, expectedToken: token)
                return decoded.data?.dataList ?? []
            } catch let err as LumixLabHTTPError where err.isTransientCameraBusyOrTransport && attempt < 4 {
                lastError = err
                DebugLogger.shared.warn("HTTPS", "media/gallery/info 暂时繁忙（\(err.localizedDescription)），重试 (\(attempt)/3)")
                try await Task.sleep(nanoseconds: UInt64(attempt) * 400_000_000)
            }
        }
        throw lastError ?? LumixLabHTTPError.malformedResponse
    }

    /// Fetches grid thumbnail (`category = 1`) or full-screen preview (`category = 0`).
    /// Never pass `burstID` for main grid items — the camera hangs on non-burst items if `BurstId` is sent.
    public func fetchThumbnail(
        imageID: String,
        category: Int,
        burstID: String? = nil
    ) async throws -> Data {
        let req = LumixLabThumbnailRequest(imageID: imageID, thumbnailCategory: category, burstID: burstID)
        let body = try JSONEncoder().encode(req)
        var lastError: Error?
        for attempt in 1...3 {
            try Task.checkCancellation()
            do {
                let (data, gen, token): (Data, UInt64, String?)
                if attempt == 1 {
                    (data, gen, token) = try await withThumbnailMediaAccess {
                        try await performDataRequest(
                            session: thumbSession,
                            delegate: thumbDelegate,
                            path: "media/gallery/thumbnail",
                            body: body,
                            requiresAuth: true,
                            contentType: "application/json",
                            accept: "binary/octet-stream",
                            timeout: 3.5
                        )
                    }
                } else {
                    (data, gen, token) = try await withExclusiveMediaAccess(highPriority: true) {
                        try await performDataRequest(
                            session: thumbSession,
                            delegate: thumbDelegate,
                            path: "media/gallery/thumbnail",
                            body: body,
                            requiresAuth: true,
                            contentType: "application/json",
                            accept: "binary/octet-stream",
                            timeout: 3.5
                        )
                    }
                }
                guard !data.isEmpty else {
                    throw LumixLabHTTPError.malformedResponse
                }
                try validateBinaryPayloadNotJSONError(data, generation: gen, expectedToken: token)
                return data
            } catch let err as LumixLabHTTPError where !err.isLinkFailure && !err.isTimeout && attempt < 3 {
                lastError = err
                let delayNs: UInt64 = (attempt == 1) ? 350_000_000 : 750_000_000
                try await Task.sleep(nanoseconds: delayNs)
            }
        }
        throw lastError ?? LumixLabHTTPError.malformedResponse
    }

    /// Sends a camera command such as `"wifioff"` to cleanly shut down the camera's hotspot.
    public func sendCommand(_ command: String) async throws {
        let body = try JSONEncoder().encode(LumixLabCommandRequest(command: command))
        let (data, gen, token) = try await performDataRequest(
            session: controlSession,
            delegate: controlDelegate,
            path: "remote/camcmd",
            body: body,
            requiresAuth: true,
            contentType: "application/json",
            accept: "application/json",
            timeout: 5
        )
        if let decoded = try? JSONDecoder().decode(LumixLabEmptyResponse.self, from: data) {
            try validateHeader(decoded.header, generation: gen, expectedToken: token)
        }
    }

    /// Downloads an original photo/RAW/video directly into `destination` via streaming `FileHandle` writes,
    /// using `8 MiB` `Range` chunks for files >= 16 MiB with real-time watermarked progress reporting.
    public func downloadImageToFile(
        imageID: String,
        mediaType: LumixLabMediaType,
        imageSize: LumixLabImageSize = .original,
        burstID: String? = nil,
        expectedSize: Int64?,
        destination: URL,
        onBytesProgress: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> Int64 {
        let req = LumixLabImageRequest(
            imageID: imageID,
            type: mediaType.rawValue,
            imageSize: imageSize.rawValue,
            burstID: burstID
        )
        let body = try JSONEncoder().encode(req)
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }

        fm.createFile(atPath: destination.path, contents: nil)
        var succeeded = false
        defer {
            if !succeeded {
                try? fm.removeItem(at: destination)
            }
        }

        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        let watermark = ProgressWatermark(onBytesProgress)

        func resetHandle(to offset: Int64) throws {
            let uOffset = UInt64(max(0, offset))
            try handle.truncate(atOffset: uOffset)
            try handle.seek(toOffset: uOffset)
        }

        func streamChunkWithRetries(
            range: ClosedRange<Int64>?,
            chunkStart: Int64,
            timeout: TimeInterval,
            reject200Status: Bool
        ) async throws -> StreamAttemptResult {
            var networkAttempts = 0
            while true {
                try Task.checkCancellation()
                try resetHandle(to: chunkStart)
                let offsetTracker = OffsetTracker(start: chunkStart)
                let chunkCb: (@Sendable (Int64) -> Void)?
                if onBytesProgress != nil {
                    chunkCb = { @Sendable delta in
                        watermark.reportAbsoluteOffset(offsetTracker.add(delta))
                    }
                } else {
                    chunkCb = nil
                }

                let (request, gen, token, usedUnquoted) = try buildRequest(
                    path: "media/image",
                    body: body,
                    requiresAuth: true,
                    range: range,
                    contentType: "application/octet-stream",
                    accept: "binary/octet-stream",
                    timeout: timeout
                )
                transferDelegate.resetRejectionState()

                do {
                    let result = try await withExclusiveMediaAccess(highPriority: true) {
                        try await performStreamingRequest(
                            request: request,
                            handle: handle,
                            reject200Status: reject200Status,
                            onBytesChunk: chunkCb
                        )
                    }

                    if result.statusCode == 401,
                       !usedUnquoted,
                       switchToUnquotedAuth(expectedGeneration: gen, expectedToken: token) {
                        continue
                    }
                    if result.statusCode == 401 {
                        clearTokenIfMatches(expectedGeneration: gen, expectedToken: token)
                        throw LumixLabHTTPError.httpStatus(401)
                    }
                    if result.jsonErrorDetected {
                        try validateBinaryPayloadNotJSONError(
                            result.errorBody,
                            forceJSONCheck: true,
                            generation: gen,
                            expectedToken: token
                        )
                    }
                    if result.statusCode == 200 && reject200Status {
                        return result
                    }
                    if (200...299).contains(result.statusCode) {
                        if chunkStart == 0 && result.bytesWritten > 0 && result.bytesWritten < 2048,
                           let small = try? Data(contentsOf: destination) {
                            try validateBinaryPayloadNotJSONError(small, generation: gen, expectedToken: token)
                        }
                        return result
                    }
                    if result.statusCode == 416 {
                        throw LumixLabHTTPError.httpStatus(416)
                    }
                    if (result.statusCode == 500 || result.statusCode == 502 || result.statusCode == 503 || result.statusCode == 504),
                       networkAttempts < 3 {
                        networkAttempts += 1
                        DebugLogger.shared.warn("HTTPS", "media/image 返回 HTTP \(result.statusCode)，退避后重试 (\(networkAttempts)/3)")
                        try await Task.sleep(nanoseconds: UInt64(networkAttempts) * 350_000_000)
                        continue
                    }
                    DebugLogger.shared.warn("HTTPS", "media/image 返回 HTTP \(result.statusCode): \(Self.previewText(result.errorBody))")
                    throw LumixLabHTTPError.httpStatus(result.statusCode)
                } catch is CancellationError {
                    throw CancellationError()
                } catch let err as LumixLabHTTPError {
                    if err.isTransientCameraBusyOrTransport && networkAttempts < 3 {
                        networkAttempts += 1
                        DebugLogger.shared.warn("HTTPS", "media/image 暂时繁忙或中断（\(err.localizedDescription)），退避后重试 (\(networkAttempts)/3)")
                        try await Task.sleep(nanoseconds: UInt64(networkAttempts) * 350_000_000)
                        continue
                    }
                    throw err
                } catch {
                    throw error
                }
            }
        }

        // Single-shot streaming download for smaller files or unknown size
        guard let expectedSize, expectedSize >= Self.chunkedDownloadThreshold else {
            let result = try await streamChunkWithRetries(
                range: nil,
                chunkStart: 0,
                timeout: 120,
                reject200Status: false
            )
            succeeded = true
            return result.bytesWritten
        }

        // Chunked 8 MiB Range streaming directly into the target file (zero double-write)
        var written: Int64 = 0
        while written < expectedSize {
            try Task.checkCancellation()
            let end = min(written + Self.downloadChunkSize - 1, expectedSize - 1)
            let result: StreamAttemptResult
            do {
                result = try await streamChunkWithRetries(
                    range: written...end,
                    chunkStart: written,
                    timeout: 45,
                    reject200Status: written > 0
                )
            } catch LumixLabHTTPError.httpStatus(416) where written > 0 {
                break
            }

            if result.statusCode == 200 {
                if written == 0 {
                    // Camera returned full body on first Range request; already written at offset 0.
                    written = result.bytesWritten
                    break
                } else {
                    // Camera ignored Range on a subsequent chunk; restart cleanly as single-shot from offset 0.
                    DebugLogger.shared.warn("HTTPS", "相机忽略 Range 响应 200 OK，改用单次流式重新下载")
                    let full = try await streamChunkWithRetries(
                        range: nil,
                        chunkStart: 0,
                        timeout: 120,
                        reject200Status: false
                    )
                    written = full.bytesWritten
                    break
                }
            }

            guard result.bytesWritten > 0 else { break }
            written += result.bytesWritten

            if result.bytesWritten < Self.downloadChunkSize {
                break
            }
        }

        succeeded = true
        return written
    }

    // MARK: - Low-Level Request Plumbing

    private func buildRequest(
        path: String,
        body: Data,
        requiresAuth: Bool,
        range: ClosedRange<Int64>?,
        contentType: String,
        accept: String,
        timeout: TimeInterval
    ) throws -> (URLRequest, UInt64, String?, Bool) {
        let snapshot = lock.withLock { state }
        guard let url = URL(string: path, relativeTo: snapshot.baseURL)?.absoluteURL else {
            throw LumixLabHTTPError.invalidBaseURL
        }
        if requiresAuth, snapshot.authToken == nil {
            throw LumixLabHTTPError.notAuthenticated
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = timeout
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let range {
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        }
        if requiresAuth, let token = snapshot.authToken {
            let authHeader = snapshot.useUnquotedAuthorization ? "Bearer \(token)" : "'Bearer \(token)'"
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }
        return (request, snapshot.generation, snapshot.authToken, snapshot.useUnquotedAuthorization)
    }

    private func performDataRequest(
        session: URLSession,
        delegate: LumixLabPinningDelegate,
        path: String,
        body: Data,
        requiresAuth: Bool,
        contentType: String,
        accept: String,
        timeout: TimeInterval
    ) async throws -> (Data, UInt64, String?) {
        let (request, gen, token, usedUnquoted) = try buildRequest(
            path: path,
            body: body,
            requiresAuth: requiresAuth,
            range: nil,
            contentType: contentType,
            accept: accept,
            timeout: timeout
        )
        delegate.resetRejectionState()

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw LumixLabHTTPError.malformedResponse
            }

            if http.statusCode == 401, requiresAuth, !usedUnquoted, switchToUnquotedAuth(expectedGeneration: gen, expectedToken: token) {
                return try await performDataRequest(
                    session: session,
                    delegate: delegate,
                    path: path,
                    body: body,
                    requiresAuth: requiresAuth,
                    contentType: contentType,
                    accept: accept,
                    timeout: timeout
                )
            }

            if http.statusCode == 401, requiresAuth {
                clearTokenIfMatches(expectedGeneration: gen, expectedToken: token)
            }

            guard (200...299).contains(http.statusCode) else {
                DebugLogger.shared.warn("HTTPS", "\(path) 返回 HTTP \(http.statusCode): \(Self.previewText(data))")
                throw LumixLabHTTPError.httpStatus(http.statusCode)
            }
            return (data, gen, token)
        } catch let err as LumixLabHTTPError {
            throw err
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                if delegate.wasPinRejected() {
                    throw LumixLabHTTPError.certificateMismatch
                }
                throw CancellationError()
            }
            if delegate.wasPinRejected() {
                throw LumixLabHTTPError.certificateMismatch
            }
            if (error as? URLError)?.code == .timedOut {
                throw LumixLabHTTPError.timedOut(error.localizedDescription)
            }
            throw LumixLabHTTPError.transport(error.localizedDescription)
        }
    }

    private func performStreamingRequest(
        request: URLRequest,
        handle: FileHandle,
        reject200Status: Bool,
        onBytesChunk: (@Sendable (Int64) -> Void)?
    ) async throws -> StreamAttemptResult {
        let taskBox = TransferTaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let sink = TransferStreamSink(
                    handle: handle,
                    reject200Status: reject200Status,
                    onBytesChunk: onBytesChunk,
                    continuation: continuation
                )
                let task = transferSession.dataTask(with: request)
                transferDelegate.register(taskID: task.taskIdentifier, sink: sink)
                if !taskBox.setAndResume(task) {
                    transferDelegate.cancelAndFinish(taskID: task.taskIdentifier)
                }
            }
        } onCancel: {
            taskBox.cancel()
        }
    }

    private func validateHeader(
        _ header: LumixLabResponseHeader?,
        generation: UInt64,
        expectedToken: String?
    ) throws {
        guard let header, let code = header.responseCode else { return }
        guard code == 0 || code == 200 else {
            if code == 401 {
                clearTokenIfMatches(expectedGeneration: generation, expectedToken: expectedToken)
            }
            throw LumixLabHTTPError.cameraRejected(code: code, detail: header.messages ?? L10n.tr("error.http.no_detail"))
        }
    }

    private func switchToUnquotedAuth(expectedGeneration: UInt64, expectedToken: String?) -> Bool {
        lock.withLock {
            guard state.generation == expectedGeneration,
                  state.authToken == expectedToken,
                  !state.useUnquotedAuthorization else { return false }
            state.useUnquotedAuthorization = true
            return true
        }
    }

    private func clearTokenIfMatches(expectedGeneration: UInt64, expectedToken: String?) {
        lock.withLock {
            if state.generation == expectedGeneration && state.authToken == expectedToken {
                state.authToken = nil
            }
        }
    }

    private static func previewText(_ data: Data) -> String {
        let str = String(data: data, encoding: .utf8) ?? "<\(data.count)B binary>"
        return str.count > 240 ? String(str.prefix(240)) + "…" : str
    }
}

private final class ProgressWatermark: @unchecked Sendable {
    private let lock = NSLock()
    private var maxReported: Int64 = 0
    private let onProgress: (@Sendable (Int64) -> Void)?

    init(_ onProgress: (@Sendable (Int64) -> Void)?) {
        self.onProgress = onProgress
    }

    func reportAbsoluteOffset(_ offset: Int64) {
        guard let onProgress else { return }
        let delta: Int64 = lock.withLock {
            guard offset > maxReported else { return 0 }
            let d = offset - maxReported
            maxReported = offset
            return d
        }
        if delta > 0 {
            onProgress(delta)
        }
    }
}

private final class OffsetTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Int64

    init(start: Int64) {
        self.current = start
    }

    func add(_ delta: Int64) -> Int64 {
        lock.withLock {
            current += delta
            return current
        }
    }
}
