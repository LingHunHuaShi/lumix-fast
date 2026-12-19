import Foundation

/// Full Wi-Fi 5GHz `CameraPhotoSource` implementation for Panasonic Lumix S5M2 (firmware 3.74)
/// and compatible Lumix bodies.
public final class WiFiCameraSource: CameraPhotoSource, @unchecked Sendable {
    public static let hostDefaultsKey = "com.lumixfast.wifi.cameraHost"

    public let linkType: CameraLinkType = .wifi

    public var onStateChange: (@Sendable (CameraConnectionState) -> Void)?
    public var onItemsUpdated: (@Sendable ([CameraPhotoItem]) -> Void)?

    private let commandActor = LumixCommandActor()
    private let downloader = LumixMediaDownloader()
    private let stateLock = NSLock()

    private var _state: CameraConnectionState = .disconnected(reason: nil)
    private var _cameraHost: String
    private var _dddInfo: LumixDDDInfo?
    private var _latestDeviceStatus: CameraDeviceStatus?
    private var _heartbeatTask: Task<Void, Never>?
    private var _isUserDisconnected = false

    public var configuredHost: String {
        get {
            stateLock.withLock { _cameraHost }
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = trimmed.isEmpty ? LumixSSDPDiscovery.defaultHotspotIP : trimmed
            stateLock.withLock {
                _cameraHost = value
            }
            UserDefaults.standard.set(value, forKey: Self.hostDefaultsKey)
        }
    }

    public var currentState: CameraConnectionState {
        get async {
            stateLock.withLock { _state }
        }
    }

    public init() {
        let saved = UserDefaults.standard.string(forKey: Self.hostDefaultsKey)
        self._cameraHost = (saved?.isEmpty == false ? saved! : LumixSSDPDiscovery.defaultHotspotIP)
    }

    deinit {
        _heartbeatTask?.cancel()
    }

    // MARK: - Connection Lifecycle

    public func connect() async throws {
        stopHeartbeat()
        setUserDisconnected(false)
        updateState(.discovering)

        let preferredHost = configuredHost
        DebugLogger.shared.info("WiFi", "开始连接 Lumix Wi-Fi (目标 IP: \(preferredHost))")

        let discovered = await LumixSSDPDiscovery.discover(preferredHost: preferredHost, timeoutSeconds: 2.0)
        let targetHost: String
        let targetDDDURL: URL

        if let first = discovered.first {
            targetHost = first.host
            targetDDDURL = first.dddURL
        } else {
            // Even if discovery timed out, attempt one direct DDD request to get an explicit network error
            targetHost = preferredHost
            guard let directURL = URL(string: "http://\(preferredHost):60606/Lumix/Server0/ddd") else {
                let err = CameraSourceError.invalidEndpoint(preferredHost)
                updateState(.error(err.localizedDescription))
                throw err
            }
            targetDDDURL = directURL
        }

        do {
            updateState(.connecting(detail: "读取相机信息 (\(targetHost))..."))
            let ddd = try await commandActor.fetchDDD(dddURL: targetDDDURL, cameraHost: targetHost)

            updateState(.connecting(detail: "正在与 \(ddd.friendlyName) 加密握手..."))
            let clientUUID = LumixCrypto.persistentClientUUID()
            _ = try await commandActor.handshake(
                cameraHost: targetHost,
                requiresEncryption: ddd.requiresEncryptedHandshake,
                clientUUID: clientUUID,
                deviceName: LumixCrypto.defaultDeviceName,
                onAwaitingApproval: { [weak self] in
                    self?.updateState(.awaitingCameraApproval(
                        prompt: "请在 \(ddd.friendlyName) 相机屏幕上点击“是”允许连接"
                    ))
                }
            )

            updateState(.connecting(detail: "切换回放模式并启用 RAW 传输..."))
            let (camState, contentInfo) = try await commandActor.postHandshakeInit(
                cameraHost: targetHost,
                deviceName: LumixCrypto.defaultDeviceName
            )

            let deviceStatus = CameraDeviceStatus(
                linkType: .wifi,
                modelName: ddd.modelNumber,
                friendlyName: ddd.friendlyName,
                firmwareVersion: ddd.firmwareVersion,
                batteryText: camState.displayBattery,
                currentSlot: camState.currentSD,
                sd1Inserted: camState.sd1Inserted,
                sd2Inserted: camState.sd2Inserted,
                totalContentCount: contentInfo.totalContentNumber,
                endpointDescription: targetHost
            )

            stateLock.withLock {
                _cameraHost = targetHost
                _dddInfo = ddd
                _latestDeviceStatus = deviceStatus
            }

            updateState(.connected(deviceStatus))
            startHeartbeatLoop()
        } catch {
            DebugLogger.shared.error("WiFi", "连接失败: \(error.localizedDescription)")
            updateState(.error(error.localizedDescription))
            throw error
        }
    }

    public func disconnect() async {
        setUserDisconnected(true)
        stopHeartbeat()
        await commandActor.resetSession()
        stateLock.withLock {
            _dddInfo = nil
            _latestDeviceStatus = nil
        }
        updateState(.disconnected(reason: "已断开 Wi-Fi 连接"))
        DebugLogger.shared.info("WiFi", "已主动断开连接")
    }

    // MARK: - Browsing & Dual SD Slot Switching

    public func refreshPhotoList() async throws -> [CameraPhotoItem] {
        guard let ddd = currentDDD() else {
            throw CameraSourceError.notConnected
        }

        let host = configuredHost
        if let info = try? await commandActor.getContentInfo(cameraHost: host) {
            DebugLogger.shared.info("WiFi", "刷新前卡槽媒体数: total=\(info.totalContentNumber)")
            if info.totalContentNumber == 0 {
                DebugLogger.shared.info("WiFi", "当前卡槽暂无照片 (total=0)，跳过 SOAP Browse")
                onItemsUpdated?([])
                return []
            }
        }

        DebugLogger.shared.info("WiFi", "开始分页拉取照片目录: \(ddd.cdsControlURL.absoluteString)")
        var items = try await browseRecursive(cdsControlURL: ddd.cdsControlURL, objectID: "0")
        if items.isEmpty {
            // Brief retry in case camera DLNA index just warmed up after playmode / slot switch
            try await Task.sleep(nanoseconds: 600_000_000)
            items = try await browseRecursive(cdsControlURL: ddd.cdsControlURL, objectID: "0")
        }
        // Sort newest first (reverse camera chronological order if dates match, or by captureDate descending)
        let sorted = items.sorted { lhs, rhs in
            if let ld = lhs.captureDate, let rd = rhs.captureDate, ld != rd {
                return ld > rd
            }
            return lhs.id > rhs.id
        }
        DebugLogger.shared.info("WiFi", "目录加载完成，共 \(sorted.count) 项")
        onItemsUpdated?(sorted)
        return sorted
    }

    private func browseRecursive(cdsControlURL: URL, objectID: String) async throws -> [CameraPhotoItem] {
        var collected: [CameraPhotoItem] = []
        var childContainers: [LumixBrowseContainer] = []
        var seenIDs = Set<String>()
        var startIndex = 0
        let pageSize = 50
        var totalMatches = Int.max

        while startIndex < totalMatches {
            try Task.checkCancellation()
            let page = try await commandActor.browseContentDirectory(
                cdsControlURL: cdsControlURL,
                objectID: objectID,
                startingIndex: startIndex,
                requestedCount: pageSize
            )
            totalMatches = page.totalMatches

            for container in page.containers {
                childContainers.append(container)
            }
            for item in page.items where seenIDs.insert(item.id).inserted {
                collected.append(item)
            }

            if page.numberReturned <= 0 {
                break
            }
            startIndex += page.numberReturned
        }

        // Support nested <container> folders cleanly if present
        for container in childContainers {
            try Task.checkCancellation()
            let nested = try await browseRecursive(cdsControlURL: cdsControlURL, objectID: container.id)
            for item in nested where seenIDs.insert(item.id).inserted {
                collected.append(item)
            }
        }

        return collected
    }

    public func switchSDSlot(_ slot: SDSlot) async throws {
        guard let ddd = currentDDD() else {
            throw CameraSourceError.notConnected
        }
        let host = configuredHost
        let (camState, contentInfo) = try await commandActor.switchSDSlot(cameraHost: host, slot: slot)

        let updatedStatus = CameraDeviceStatus(
            linkType: .wifi,
            modelName: ddd.modelNumber,
            friendlyName: ddd.friendlyName,
            firmwareVersion: ddd.firmwareVersion,
            batteryText: camState.displayBattery,
            currentSlot: camState.currentSD ?? slot,
            sd1Inserted: camState.sd1Inserted,
            sd2Inserted: camState.sd2Inserted,
            totalContentCount: contentInfo.totalContentNumber,
            endpointDescription: host
        )
        stateLock.withLock {
            _latestDeviceStatus = updatedStatus
        }
        updateState(.connected(updatedStatus))
    }

    // MARK: - Media Fetch & Streaming Download

    public func loadThumbnailData(for item: CameraPhotoItem) async throws -> Data {
        guard let url = item.thumbnailResource?.url ?? item.previewResource?.url ?? item.jpgResource?.url else {
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }
        return try await downloader.fetchSmallMediaData(url: url, cacheKey: "wifi-tn-\(item.dedupKey)")
    }

    public func loadPreviewData(for item: CameraPhotoItem) async throws -> Data {
        guard let url = item.previewResource?.url ?? item.jpgResource?.url ?? item.thumbnailResource?.url else {
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }
        return try await downloader.fetchSmallMediaData(url: url, cacheKey: "wifi-lrg-\(item.dedupKey)")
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

        var jpgLocalURL: URL?
        var jpgName: String?
        var rawLocalURL: URL?
        var rawName: String?
        var videoLocalURL: URL?
        var videoName: String?

        if wantJPG, let res = item.jpgResource, let url = res.url {
            jpgLocalURL = try await downloader.downloadOriginalFile(
                url: url,
                suggestedFilename: res.filename,
                onBytesDelta: onBytesProgress
            )
            jpgName = res.filename
        }

        if wantRAW, let res = item.rawResource, let url = res.url {
            rawLocalURL = try await downloader.downloadOriginalFile(
                url: url,
                suggestedFilename: res.filename,
                onBytesDelta: onBytesProgress
            )
            rawName = res.filename
        }

        if jpgLocalURL == nil && rawLocalURL == nil, let res = item.videoResource, let url = res.url {
            videoLocalURL = try await downloader.downloadOriginalFile(
                url: url,
                suggestedFilename: res.filename,
                onBytesDelta: onBytesProgress
            )
            videoName = res.filename
        }

        guard jpgLocalURL != nil || rawLocalURL != nil || videoLocalURL != nil else {
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }

        return DownloadedPhotoFiles(
            item: item,
            jpgFileURL: jpgLocalURL,
            jpgOriginalFilename: jpgName,
            rawFileURL: rawLocalURL,
            rawOriginalFilename: rawName,
            videoFileURL: videoLocalURL,
            videoOriginalFilename: videoName,
            areTemporaryFiles: true
        )
    }

    // MARK: - 1 Hz Heartbeat & Auto-Reconnect

    private func startHeartbeatLoop() {
        stopHeartbeat()
        let task = Task { [weak self] in
            var consecutiveFailures = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { break }
                if self.isUserDisconnected() { break }

                let host = self.configuredHost
                do {
                    let camState = try await self.commandActor.getState(cameraHost: host)
                    consecutiveFailures = 0
                    self.refreshStatusFromHeartbeat(camState)
                } catch {
                    consecutiveFailures += 1
                    DebugLogger.shared.warn("Heartbeat", "心跳失败 (\(consecutiveFailures)/3): \(error.localizedDescription)")
                    if consecutiveFailures >= 3 {
                        await self.attemptAutoReconnect()
                        break
                    }
                }
            }
        }
        stateLock.withLock {
            _heartbeatTask = task
        }
    }

    private func attemptAutoReconnect() async {
        for attempt in 1...5 {
            if Task.isCancelled || isUserDisconnected() { return }
            updateState(.reconnecting(attempt: attempt, reason: "心跳超时"))
            DebugLogger.shared.info("WiFi", "尝试自动重连 (\(attempt)/5)...")
            do {
                try await connect()
                DebugLogger.shared.info("WiFi", "自动重连成功")
                return
            } catch {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        if !isUserDisconnected() {
            updateState(.disconnected(reason: "Wi-Fi 连接已断开，请检查热点后重新连接"))
        }
    }

    private func refreshStatusFromHeartbeat(_ camState: LumixStateInfo) {
        let updatedIfChanged: CameraDeviceStatus? = stateLock.withLock {
            guard let prev = _latestDeviceStatus else { return nil }
            let updated = CameraDeviceStatus(
                linkType: .wifi,
                modelName: prev.modelName,
                friendlyName: prev.friendlyName,
                firmwareVersion: prev.firmwareVersion,
                batteryText: camState.displayBattery ?? prev.batteryText,
                currentSlot: camState.currentSD ?? prev.currentSlot,
                sd1Inserted: camState.sd1Inserted,
                sd2Inserted: camState.sd2Inserted,
                totalContentCount: prev.totalContentCount,
                endpointDescription: prev.endpointDescription
            )
            let changed = (updated != prev)
            _latestDeviceStatus = updated
            return changed ? updated : nil
        }

        if let updated = updatedIfChanged {
            updateState(.connected(updated))
        }
    }

    private func stopHeartbeat() {
        let task = stateLock.withLock { () -> Task<Void, Never>? in
            let t = _heartbeatTask
            _heartbeatTask = nil
            return t
        }
        task?.cancel()
    }

    private func currentDDD() -> LumixDDDInfo? {
        stateLock.withLock { _dddInfo }
    }

    private func setUserDisconnected(_ flag: Bool) {
        stateLock.withLock {
            _isUserDisconnected = flag
        }
    }

    private func isUserDisconnected() -> Bool {
        stateLock.withLock { _isUserDisconnected }
    }

    private func updateState(_ newState: CameraConnectionState) {
        let callback = stateLock.withLock { () -> (@Sendable (CameraConnectionState) -> Void)? in
            _state = newState
            return onStateChange
        }
        callback?(newState)
    }
}
