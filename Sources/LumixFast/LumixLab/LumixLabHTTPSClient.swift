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
        case .transport(let detail):
            return L10n.tr("error.http.transport", detail)
        }
    }

    public var isLinkFailure: Bool {
        switch self {
        case .notAuthenticated, .invalidBaseURL, .certificateMismatch:
            return true
        case .httpStatus(let code):
            return code == 401 || code == 403
        case .transport, .malformedResponse, .cameraRejected:
            return false
        }
    }
}

/// Strict leaf-certificate SHA-256 pinning delegate for Panasonic LUMIX Lab HTTPS (`:443`) sessions.
private final class LumixLabPinningDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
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

    private func handleChallenge(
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

    private func markRejected(taskID: Int?) {
        lock.withLock {
            sessionPinRejected = true
            if let taskID {
                rejectedTaskIDs.insert(taskID)
            }
        }
    }
}

/// Thread-safe HTTPS `:443` client for the Panasonic LUMIX Lab JSON REST API with isolated
/// control, media thumbnail, and chunked `Range` transfer pools.
public final class LumixLabHTTPSClient: @unchecked Sendable {
    private static let chunkedDownloadThreshold: Int64 = 16 * 1024 * 1024 // 16 MiB
    private static let downloadChunkSize: Int64 = 4 * 1024 * 1024         // 4 MiB chunks
    private static let interChunkPauseNs: UInt64 = 200_000_000            // 200 ms breather for camera HTTPD
    private static let streamCopyBufferSize = 128 * 1024

    private struct State {
        var baseURL: URL = URL(string: "https://192.168.54.1/")!
        var pinnedFingerprint: Data?
        var authToken: String?
        var useUnquotedAuthorization: Bool = false
        var generation: UInt64 = 0
    }

    private let lock = NSLock()
    private var state = State()

    private let controlDelegate: LumixLabPinningDelegate
    private let thumbDelegate: LumixLabPinningDelegate
    private let transferDelegate: LumixLabPinningDelegate

    private let controlSession: URLSession
    private let thumbSession: URLSession
    private let transferSession: URLSession

    public init() {
        let fpBox = FingerprintBox()
        self.fpBox = fpBox
        let provider: @Sendable () -> Data? = { fpBox.current }

        self.controlDelegate = LumixLabPinningDelegate(expectedFingerprintProvider: provider)
        self.thumbDelegate = LumixLabPinningDelegate(expectedFingerprintProvider: provider)
        self.transferDelegate = LumixLabPinningDelegate(expectedFingerprintProvider: provider)

        let controlCfg = URLSessionConfiguration.ephemeral
        controlCfg.httpMaximumConnectionsPerHost = 2
        controlCfg.timeoutIntervalForRequest = 15
        controlCfg.timeoutIntervalForResource = 25
        controlCfg.waitsForConnectivity = false
        controlCfg.urlCache = nil
        controlCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.controlSession = URLSession(configuration: controlCfg, delegate: controlDelegate, delegateQueue: nil)

        let thumbCfg = URLSessionConfiguration.ephemeral
        thumbCfg.httpMaximumConnectionsPerHost = 2
        thumbCfg.timeoutIntervalForRequest = 12
        thumbCfg.timeoutIntervalForResource = 20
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

    /// Selects SD slot (`"SD1"` or `"SD2"`) with up to 5 backoff retries while the camera initializes its media DB.
    public func setCurrentSD(_ slot: String) async throws {
        var lastError: Error?
        for attempt in 1...5 {
            try Task.checkCancellation()
            do {
                let body = try JSONEncoder().encode(LumixLabCurrentSDRequest(currentSD: slot))
                let (data, gen, token) = try await performDataRequest(
                    session: controlSession,
                    delegate: controlDelegate,
                    path: "media/gallery/current-sd",
                    body: body,
                    requiresAuth: true,
                    contentType: "application/json",
                    accept: "application/json",
                    timeout: 12
                )
                let decoded = try JSONDecoder().decode(LumixLabCurrentSDResponse.self, from: data)
                try validateHeader(decoded.header, generation: gen, expectedToken: token)
                guard decoded.data?.result == 0 else {
                    throw LumixLabHTTPError.cameraRejected(
                        code: decoded.header?.responseCode,
                        detail: L10n.tr("error.http.switch_slot", slot.rawValue, decoded.data?.result.map(String.init) ?? "nil")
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
        let (data, gen, token) = try await performDataRequest(
            session: controlSession,
            delegate: controlDelegate,
            path: "media/gallery/count",
            body: body,
            requiresAuth: true,
            contentType: "application/json",
            accept: "application/json",
            timeout: 12
        )
        let decoded = try JSONDecoder().decode(LumixLabCountResponse.self, from: data)
        try validateHeader(decoded.header, generation: gen, expectedToken: token)
        return decoded.data?.count ?? 0
    }

    public func fetchGalleryInfo(startIndex: Int, limit: Int) async throws -> [LumixLabGalleryItem] {
        let req = LumixLabGalleryInfoRequest(startIndex: startIndex, limit: limit, rating: nil, date: nil)
        let body = try JSONEncoder().encode(req)
        let (data, gen, token) = try await performDataRequest(
            session: controlSession,
            delegate: controlDelegate,
            path: "media/gallery/info",
            body: body,
            requiresAuth: true,
            contentType: "application/json",
            accept: "application/json",
            timeout: 15
        )
        let decoded = try JSONDecoder().decode(LumixLabGalleryResponse.self, from: data)
        try validateHeader(decoded.header, generation: gen, expectedToken: token)
        return decoded.data?.dataList ?? []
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

        do {
            let (data, _, _) = try await performDataRequest(
                session: thumbSession,
                delegate: thumbDelegate,
                path: "media/gallery/thumbnail",
                body: body,
                requiresAuth: true,
                contentType: "application/json",
                accept: "binary/octet-stream",
                timeout: 12
            )
            return data
        } catch let err as LumixLabHTTPError where !err.isLinkFailure {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 450_000_000)
            let (data, _, _) = try await performDataRequest(
                session: thumbSession,
                delegate: thumbDelegate,
                path: "media/gallery/thumbnail",
                body: body,
                requiresAuth: true,
                contentType: "application/json",
                accept: "binary/octet-stream",
                timeout: 12
            )
            return data
        }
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

    /// Downloads an original photo/RAW/video to `destination` using chunked `Range` streaming for files >= 16 MiB.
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

        // Single-shot streaming download for smaller files or unknown size
        guard let expectedSize, expectedSize >= Self.chunkedDownloadThreshold else {
            let tempURL = try await performDownloadRequest(
                path: "media/image",
                body: body,
                range: nil,
                timeout: 120
            )
            do {
                try fm.moveItem(at: tempURL, to: destination)
            } catch {
                try? fm.removeItem(at: tempURL)
                throw error
            }
            let size = (try? fm.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
            if size > 0 {
                onBytesProgress?(size)
            }
            return size
        }

        // Chunked 4 MiB Range download to keep the camera's embedded HTTPD responsive and memory flat.
        fm.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        var written: Int64 = 0
        while written < expectedSize {
            try Task.checkCancellation()
            let end = min(written + Self.downloadChunkSize - 1, expectedSize - 1)
            let tempURL: URL
            do {
                tempURL = try await performDownloadRequest(
                    path: "media/image",
                    body: body,
                    range: written...end,
                    timeout: 45
                )
            } catch LumixLabHTTPError.httpStatus(416) where written > 0 {
                break
            }
            defer { try? fm.removeItem(at: tempURL) }

            let copied = try Self.appendFile(from: tempURL, to: handle)
            guard copied > 0 else { break }
            written += copied
            onBytesProgress?(copied)

            if copied < Self.downloadChunkSize {
                break
            }
            if written < expectedSize {
                try await Task.sleep(nanoseconds: Self.interChunkPauseNs)
            }
        }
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
            throw LumixLabHTTPError.transport(error.localizedDescription)
        }
    }

    private func performDownloadRequest(
        path: String,
        body: Data,
        range: ClosedRange<Int64>?,
        timeout: TimeInterval
    ) async throws -> URL {
        let (request, gen, token, usedUnquoted) = try buildRequest(
            path: path,
            body: body,
            requiresAuth: true,
            range: range,
            contentType: "application/octet-stream",
            accept: "binary/octet-stream",
            timeout: timeout
        )
        transferDelegate.resetRejectionState()

        do {
            let (tempURL, response) = try await transferSession.download(for: request)
            guard let http = response as? HTTPURLResponse else {
                try? FileManager.default.removeItem(at: tempURL)
                throw LumixLabHTTPError.malformedResponse
            }

            if http.statusCode == 401, !usedUnquoted, switchToUnquotedAuth(expectedGeneration: gen, expectedToken: token) {
                try? FileManager.default.removeItem(at: tempURL)
                return try await performDownloadRequest(path: path, body: body, range: range, timeout: timeout)
            }

            if http.statusCode == 401 {
                clearTokenIfMatches(expectedGeneration: gen, expectedToken: token)
            }

            guard (200...299).contains(http.statusCode) else {
                try? FileManager.default.removeItem(at: tempURL)
                throw LumixLabHTTPError.httpStatus(http.statusCode)
            }
            return tempURL
        } catch let err as LumixLabHTTPError {
            throw err
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                if transferDelegate.wasPinRejected() {
                    throw LumixLabHTTPError.certificateMismatch
                }
                throw CancellationError()
            }
            if transferDelegate.wasPinRejected() {
                throw LumixLabHTTPError.certificateMismatch
            }
            throw LumixLabHTTPError.transport(error.localizedDescription)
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

    private static func appendFile(from sourceURL: URL, to destinationHandle: FileHandle) throws -> Int64 {
        let reader = try FileHandle(forReadingFrom: sourceURL)
        defer { try? reader.close() }
        var total: Int64 = 0
        while true {
            try Task.checkCancellation()
            let chunk = try reader.read(upToCount: streamCopyBufferSize) ?? Data()
            if chunk.isEmpty { break }
            try destinationHandle.write(contentsOf: chunk)
            total += Int64(chunk.count)
        }
        return total
    }

    private static func previewText(_ data: Data) -> String {
        let str = String(data: data, encoding: .utf8) ?? "<\(data.count)B binary>"
        return str.count > 240 ? String(str.prefix(240)) + "…" : str
    }
}
