import Foundation
import UIKit

/// Full Wi-Fi 5GHz `CameraPhotoSource` implementation for Panasonic Lumix cameras.
public final class WiFiCameraSource: CameraPhotoSource, @unchecked Sendable {
    public static let hostDefaultsKey = "com.lumixfast.wifi.cameraHost"

    public let linkType: CameraLinkType = .wifi

    public var onStateChange: (@Sendable (CameraConnectionState) -> Void)?
    public var onItemsUpdated: (@Sendable ([CameraPhotoItem]) -> Void)?
    public var onLoadingProgress: (@Sendable (CatalogLoadingProgress) -> Void)?

    private let commandActor = LumixCommandActor()
    private let demandController = PriorityDemandController()
    private let downloader: LumixMediaDownloader
    private let backgroundCatalogGate = AsyncPauseGate()
    private let thumbCoalescer = InFlightImageCoalescer()
    private let previewCoalescer = InFlightImageCoalescer()
    private let stateLock = NSLock()

    private var _state: CameraConnectionState = .disconnected(reason: nil)
    private var _cameraHost: String
    private var _dddInfo: LumixDDDInfo?
    private var _latestDeviceStatus: CameraDeviceStatus?
    private var _lastContentInfoFetchedAt: Date = .distantPast
    private var _heartbeatTask: Task<Void, Never>?
    private var _heartbeatID: UUID?
    private var _catalogStreamTask: Task<Void, Never>?
    private var _foregroundResumeTask: Task<Void, Never>?
    private var _foregroundResumeID: UUID?
    private var _isUserDisconnected = false
    private var _isInBackground = false
    private var _isBackgroundCatalogPaused = false
    private var _bgTaskID: UIBackgroundTaskIdentifier = .invalid

    // In-memory catalog snapshot retained across background/foreground cycles so returning to the app
    // never forces a slow full SOAP Browse re-fetch unless the card contents actually changed.
    private var _cachedCatalogItems: [CameraPhotoItem] = []
    private var _cachedCatalogSlot: SDSlot?
    private var _cachedCatalogTotalCount: Int = 0

    private var _bgObserver: (any NSObjectProtocol)?
    private var _fgObserver: (any NSObjectProtocol)?
    private var _activeObserver: (any NSObjectProtocol)?

    public var cachedCatalogItems: [CameraPhotoItem] {
        stateLock.withLock { _cachedCatalogItems }
    }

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
        self.downloader = LumixMediaDownloader(demandController: demandController)
        installAppLifecycleObservers()
    }

    deinit {
        if let _bgObserver { NotificationCenter.default.removeObserver(_bgObserver) }
        if let _fgObserver { NotificationCenter.default.removeObserver(_fgObserver) }
        if let _activeObserver { NotificationCenter.default.removeObserver(_activeObserver) }
        _heartbeatTask?.cancel()
        _catalogStreamTask?.cancel()
        _foregroundResumeTask?.cancel()
    }

    private func installAppLifecycleObservers() {
        let nc = NotificationCenter.default
        _bgObserver = nc.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleDidEnterBackground()
        }
        _fgObserver = nc.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleWillEnterForeground()
        }
        _activeObserver = nc.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleDidBecomeActive()
        }
    }

    // MARK: - Connection Lifecycle

    public func connect() async throws {
        cancelForegroundResume()
        stopHeartbeat()
        setUserDisconnected(false)
        await setBackgroundCatalogPausedAsync(false)
        updateState(.discovering)

        let preferredHost = configuredHost
        DebugLogger.shared.info("WiFi", "开始连接 Lumix Wi-Fi (目标 IP: \(preferredHost))")

        let discovered = await LumixSSDPDiscovery.discover(preferredHost: preferredHost, timeoutSeconds: 2.0)
        let targetHost: String
        let targetDDDURL: URL
        let prefetchedDDDData: Data?

        if let first = discovered.first {
            targetHost = first.host
            targetDDDURL = first.dddURL
            prefetchedDDDData = first.prefetchedDDDData
        } else {
            // Even if discovery timed out, attempt one direct DDD request to get an explicit network error
            targetHost = preferredHost
            guard let directURL = URL(string: "http://\(preferredHost):60606/Lumix/Server0/ddd") else {
                let err = CameraSourceError.invalidEndpoint(preferredHost)
                updateState(.error(err.localizedDescription))
                throw err
            }
            targetDDDURL = directURL
            prefetchedDDDData = nil
        }

        do {
            let ddd: LumixDDDInfo
            if let prefetchedDDDData {
                ddd = LumixDDDParser.parse(data: prefetchedDDDData, cameraHost: targetHost)
                DebugLogger.shared.info(
                    "WiFi",
                    "DDD(复用直连缓存): model=\(ddd.modelNumber) friendly=\(ddd.friendlyName) fw=\(ddd.firmwareVersion ?? "?") cap=\(ddd.camCapability ?? "none") cds=\(ddd.cdsControlURL.absoluteString)"
                )
            } else {
                updateState(.connecting(detail: L10n.tr("source.wifi.reading_info", targetHost)))
                ddd = try await commandActor.fetchDDD(dddURL: targetDDDURL, cameraHost: targetHost)
            }

            updateState(.connecting(detail: L10n.tr("source.wifi.handshaking", ddd.friendlyName)))
            let clientUUID = LumixCrypto.persistentClientUUID()
            _ = try await commandActor.handshake(
                cameraHost: targetHost,
                requiresEncryption: ddd.requiresEncryptedHandshake,
                clientUUID: clientUUID,
                deviceName: LumixCrypto.defaultDeviceName,
                onAwaitingApproval: { [weak self] in
                    self?.updateState(.awaitingCameraApproval(
                        prompt: L10n.tr("source.wifi.approve_on_camera", ddd.friendlyName)
                    ))
                }
            )

            updateState(.connecting(detail: L10n.tr("source.wifi.entering_playback")))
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
                _lastContentInfoFetchedAt = Date()
            }

            updateState(.connected(deviceStatus))
            startHeartbeatLoop()
        } catch {
            DebugLogger.shared.error("WiFi", "连接失败: \(error.localizedDescription)")
            updateState(.error(error.localizedDescription))
            throw error
        }
    }

    public func setPreviewPriorityActive(_ active: Bool) {
        downloader.setPreviewPriorityActive(active)
    }

    @discardableResult
    public func beginDemand(_ kind: CameraDemandKind) -> UUID {
        let token = demandController.beginDemand(kind)
        if kind == .transfer {
            thumbCoalescer.cancelAll(below: .activeTransfer)
            previewCoalescer.cancelAll(below: .activeTransfer)
        } else if kind == .preview {
            thumbCoalescer.cancelAll(below: .activePreview)
        } else if kind == .scrolling {
            thumbCoalescer.cancelAll(below: .visibleThumbnail)
        }
        return token
    }

    public func endDemand(_ token: UUID) {
        demandController.endDemand(token)
    }

    public func disconnect() async {
        setUserDisconnected(true)
        cancelForegroundResume()
        setPreviewPriorityActive(false)
        await setBackgroundCatalogPausedAsync(false)
        thumbCoalescer.cancelAll(below: .activeTransfer)
        previewCoalescer.cancelAll(below: .activeTransfer)
        stopHeartbeat()
        cancelCatalogStream()
        await MainActor.run { self.endBackgroundKeepAlive() }
        await commandActor.resetSession()
        stateLock.withLock {
            _dddInfo = nil
            _latestDeviceStatus = nil
            _cachedCatalogItems = []
            _cachedCatalogSlot = nil
            _cachedCatalogTotalCount = 0
        }
        onLoadingProgress?(.idle)
        updateState(.disconnected(reason: L10n.tr("source.wifi.disconnected")))
        DebugLogger.shared.info("WiFi", "已主动断开连接")
    }

    // MARK: - Browsing & Dual SD Slot Switching

    public func refreshPhotoList() async throws -> [CameraPhotoItem] {
        guard let ddd = currentDDD() else {
            throw CameraSourceError.notConnected
        }

        cancelCatalogStream()
        let host = configuredHost
        let (cachedTotal, cachedAge) = stateLock.withLock {
            (_latestDeviceStatus?.totalContentCount ?? 0, Date().timeIntervalSince(_lastContentInfoFetchedAt))
        }
        let knownTotal: Int
        if cachedTotal > 0 && cachedAge < 2.5 {
            knownTotal = cachedTotal
        } else if let info = try? await commandActor.getContentInfo(cameraHost: host), info.totalContentNumber > 0 {
            knownTotal = info.totalContentNumber
            stateLock.withLock {
                _lastContentInfoFetchedAt = Date()
                if let prev = _latestDeviceStatus {
                    _latestDeviceStatus = CameraDeviceStatus(
                        linkType: prev.linkType,
                        modelName: prev.modelName,
                        friendlyName: prev.friendlyName,
                        firmwareVersion: prev.firmwareVersion,
                        batteryText: prev.batteryText,
                        currentSlot: prev.currentSlot,
                        sd1Inserted: prev.sd1Inserted,
                        sd2Inserted: prev.sd2Inserted,
                        totalContentCount: info.totalContentNumber,
                        endpointDescription: prev.endpointDescription
                    )
                }
            }
            DebugLogger.shared.info("WiFi", "刷新卡槽媒体数: result=\(info.result) total=\(knownTotal)")
        } else {
            knownTotal = cachedTotal
        }

        onLoadingProgress?(
            CatalogLoadingProgress(
                isLoading: true,
                loadedCount: 0,
                totalCount: knownTotal > 0 ? knownTotal : nil,
                message: L10n.tr("source.wifi.loading_latest")
            )
        )

        // FAST FIRST SCREEN: Fetch only the NEWEST 16 photos FIRST (4 rows x 4 cols on iPhone Pro Max)
        // so the camera returns XML in ~2.5s, then yield 100% of the camera to finish ALL 16 thumbnails
        // BEFORE background paging starts! (Lumix SOAP Browse holds a ~175ms/item global SD lock.)
        let firstBatchSize = 16
        let bgPageSize = 15
        var actualStart = knownTotal > firstBatchSize ? (knownTotal - firstBatchSize) : 0
        DebugLogger.shared.info("WiFi", "极速首屏加载(新->旧): start=\(actualStart) count=\(firstBatchSize) total=\(knownTotal)")

        let browseT0 = Date()
        var firstPage = try await commandActor.browseContentDirectory(
            cdsControlURL: ddd.cdsControlURL,
            objectID: "0",
            startingIndex: actualStart,
            requestedCount: firstBatchSize
        )
        DebugLogger.shared.info("Perf", "首屏 SOAP Browse(\(firstBatchSize)项) 耗时: \(Int(Date().timeIntervalSince(browseT0) * 1000)) ms")

        // If get_content_info count exceeded CDS TotalMatches (e.g. burst groups), jump to TRUE newest tail!
        if firstPage.items.isEmpty && firstPage.containers.isEmpty && actualStart > 0 {
            if firstPage.totalMatches > 0 {
                actualStart = max(0, firstPage.totalMatches - firstBatchSize)
            } else {
                actualStart = 0
            }
            DebugLogger.shared.info("WiFi", "校正最新页起点: start=\(actualStart) totalMatches=\(firstPage.totalMatches)")
            firstPage = try await commandActor.browseContentDirectory(
                cdsControlURL: ddd.cdsControlURL,
                objectID: "0",
                startingIndex: actualStart,
                requestedCount: firstBatchSize
            )
        }
        // Self-healing guard: if CDS still returned empty despite knownTotal > 0 (e.g. camera exited playmode),
        // re-send `playmode` once and retry fetching the newest tail!
        if firstPage.items.isEmpty && firstPage.containers.isEmpty {
            _ = try? await commandActor.sendPlayMode(cameraHost: configuredHost)
            try await Task.sleep(nanoseconds: 500_000_000)
            let retryStart = knownTotal > firstBatchSize ? (knownTotal - firstBatchSize) : 0
            actualStart = retryStart
            firstPage = try await commandActor.browseContentDirectory(
                cdsControlURL: ddd.cdsControlURL,
                objectID: "0",
                startingIndex: retryStart,
                requestedCount: firstBatchSize
            )
            if firstPage.items.isEmpty && firstPage.containers.isEmpty && retryStart > 0 {
                actualStart = 0
                firstPage = try await commandActor.browseContentDirectory(
                    cdsControlURL: ddd.cdsControlURL,
                    objectID: "0",
                    startingIndex: 0,
                    requestedCount: firstBatchSize
                )
            }
        }

        var collected = firstPage.items
        var seenIDs = Set(collected.map(\.id))
        let totalMatches = max(firstPage.totalMatches, knownTotal)

        // If first page had nested containers, expand them right away
        if !firstPage.containers.isEmpty {
            for container in firstPage.containers {
                if let nested = try? await browseRecursive(cdsControlURL: ddd.cdsControlURL, objectID: container.id) {
                    for item in nested where seenIDs.insert(item.id).inserted {
                        collected.append(item)
                    }
                }
            }
        }

        let initialSorted = sortNewestFirst(collected)
        DebugLogger.shared.info("WiFi", "首屏已就绪: \(initialSorted.count) / \(totalMatches) 项")
        updateCachedCatalog(items: initialSorted, totalCount: totalMatches)
        onItemsUpdated?(initialSorted)

        // Stream remaining pages backwards in background if there are older photos
        let hasEarlierPages = (actualStart > 0)
        let hasLaterPages = (actualStart + firstPage.numberReturned < totalMatches && firstPage.numberReturned > 0)
        if hasEarlierPages || hasLaterPages {
            onLoadingProgress?(
                CatalogLoadingProgress(
                    isLoading: true,
                    loadedCount: initialSorted.count,
                    totalCount: totalMatches,
                    message: nil
                )
            )
            let cdsURL = ddd.cdsControlURL
            let seedItems = collected
            let seedIDs = seenIDs
            let resolvedStart = actualStart
            let streamTask = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.streamRemainingPages(
                    cdsControlURL: cdsURL,
                    pageSize: bgPageSize,
                    initialStart: resolvedStart,
                    initialReturned: firstPage.numberReturned,
                    totalMatches: totalMatches,
                    seedItems: seedItems,
                    seedIDs: seedIDs
                )
            }
            stateLock.withLock {
                _catalogStreamTask = streamTask
            }
        } else {
            onLoadingProgress?(.idle)
        }

        return initialSorted
    }

    private func cancelCatalogStream() {
        let task = stateLock.withLock { () -> Task<Void, Never>? in
            let t = _catalogStreamTask
            _catalogStreamTask = nil
            return t
        }
        task?.cancel()
    }

    private func sortNewestFirst(_ items: [CameraPhotoItem]) -> [CameraPhotoItem] {
        items.sorted { lhs, rhs in
            if let ld = lhs.captureDate, let rd = rhs.captureDate, ld != rd {
                return ld > rd
            }
            if (lhs.captureDate != nil) != (rhs.captureDate != nil) {
                return lhs.captureDate != nil
            }
            return lhs.id > rhs.id
        }
    }

    private func streamRemainingPages(
        cdsControlURL: URL,
        pageSize: Int,
        initialStart: Int,
        initialReturned: Int,
        totalMatches: Int,
        seedItems: [CameraPhotoItem],
        seedIDs: Set<String>
    ) async {
        var collected = seedItems
        var seenIDs = seedIDs
        var childContainers: [LumixBrowseContainer] = []
        var pagesSinceEmit = 0

        // Give UIKit MainActor a beat to dequeue visible cells and enqueue their DT*.JPG requests,
        // then WAIT until ALL visible thumbnails finish loading so the camera's global SOAP Browse lock
        // NEVER freezes first-screen thumbnail rendering!
        try? await Task.sleep(nanoseconds: 250_000_000)

        // 1. Any newer tail beyond initialStart + initialReturned (if total grew)
        var tailStart = initialStart + initialReturned
        while tailStart < totalMatches && !Task.isCancelled {
            do {
                try await backgroundCatalogGate.waitIfPaused()
                try await demandController.waitUntilCatalogBackgroundReady(quietMillis: 180)
                try await backgroundCatalogGate.waitIfPaused()
            } catch {
                break
            }
            if Task.isCancelled { break }

            do {
                let page = try await commandActor.browseContentDirectory(
                    cdsControlURL: cdsControlURL,
                    objectID: "0",
                    startingIndex: tailStart,
                    requestedCount: pageSize
                )
                guard page.numberReturned > 0 else { break }
                childContainers.append(contentsOf: page.containers)
                for item in page.items where seenIDs.insert(item.id).inserted {
                    collected.append(item)
                }
                tailStart += page.numberReturned
                pagesSinceEmit += 1
            } catch {
                if isInBackground() || isBackgroundCatalogPaused() {
                    try? await backgroundCatalogGate.waitIfPaused()
                    continue
                }
                break
            }
        }

        // 2. Older pages walking backwards from newest to oldest — strictly yielding to thumbnails, scrolling, previews & transfers!
        var cursorEnd = initialStart
        while cursorEnd > 0 && !Task.isCancelled {
            do {
                try await backgroundCatalogGate.waitIfPaused()
                try await demandController.waitUntilCatalogBackgroundReady(quietMillis: 180)
                try await backgroundCatalogGate.waitIfPaused()
            } catch {
                break
            }
            if Task.isCancelled { break }

            let start = max(0, cursorEnd - pageSize)
            let count = cursorEnd - start
            let page: LumixBrowsePage
            do {
                page = try await commandActor.browseContentDirectory(
                    cdsControlURL: cdsControlURL,
                    objectID: "0",
                    startingIndex: start,
                    requestedCount: count
                )
            } catch {
                if isInBackground() || isBackgroundCatalogPaused() {
                    // App went to background mid-request; wait until foreground resume restores the session, then retry this page!
                    try? await backgroundCatalogGate.waitIfPaused()
                    continue
                }
                break
            }

            childContainers.append(contentsOf: page.containers)
            for item in page.items where seenIDs.insert(item.id).inserted {
                collected.append(item)
            }
            cursorEnd = start
            pagesSinceEmit += 1

            let effectiveTotal = max(totalMatches, collected.count)
            onLoadingProgress?(
                CatalogLoadingProgress(
                    isLoading: true,
                    loadedCount: collected.count,
                    totalCount: effectiveTotal,
                    message: nil
                )
            )

            // Emit each small page promptly so scrolling stays smooth without waiting multiple pages
            if pagesSinceEmit >= 1 || cursorEnd == 0 {
                pagesSinceEmit = 0
                let sorted = sortNewestFirst(collected)
                updateCachedCatalog(items: sorted, totalCount: effectiveTotal)
                onItemsUpdated?(sorted)
            }

            // Brief beat so newly visible cells (if user is scrolling) register their thumbnail requests
            if cursorEnd > 0 {
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
        }

        // 3. Any nested containers discovered during background scan
        for container in childContainers where !Task.isCancelled {
            do {
                try await backgroundCatalogGate.waitIfPaused()
                try await demandController.waitUntilCatalogBackgroundReady(quietMillis: 180)
            } catch {
                break
            }
            if let nested = try? await browseRecursive(cdsControlURL: cdsControlURL, objectID: container.id) {
                for item in nested where seenIDs.insert(item.id).inserted {
                    collected.append(item)
                }
            }
        }

        if !Task.isCancelled {
            let finalSorted = sortNewestFirst(collected)
            DebugLogger.shared.info("WiFi", "后台完整目录加载完毕，共 \(finalSorted.count) 项")
            updateCachedCatalog(items: finalSorted, totalCount: max(totalMatches, finalSorted.count))
            onItemsUpdated?(finalSorted)
            onLoadingProgress?(.idle)
        }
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
        cancelCatalogStream()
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
            _lastContentInfoFetchedAt = Date()
            _cachedCatalogItems = []
            _cachedCatalogSlot = updatedStatus.currentSlot
            _cachedCatalogTotalCount = contentInfo.totalContentNumber
        }
        updateState(.connected(updatedStatus))
    }

    // MARK: - Media Fetch & Streaming Download

    public func loadThumbnailImage(for item: CameraPhotoItem, highPriority: Bool) async throws -> UIImage {
        let priority: CameraWorkPriority = highPriority ? .visibleThumbnail : .thumbnailPrefetch
        let key = item.dedupKey

        return try await thumbCoalescer.load(
            key: key,
            priority: priority,
            onPromote: { [weak self] newPrio in
                self?.downloader.promote(key: key, to: newPrio, isPreview: false)
            }
        ) { [weak self] in
            guard let self else { throw CameraSourceError.cancelled }
            let payload: LumixMediaDownloader.SmallMediaPayload
            if let url = item.thumbnailResource?.url ?? item.previewResource?.url {
                payload = try await self.downloader.fetchSmallMediaPayload(
                    url: url,
                    highPriority: highPriority,
                    isPreview: false,
                    workPriority: priority,
                    coalesceKey: key
                )
            } else if let url = item.jpgResource?.url {
                payload = try await self.downloader.fetchSmallMediaPayload(
                    url: url,
                    convertHeader: "SmallSize",
                    highPriority: highPriority,
                    isPreview: false,
                    workPriority: priority,
                    coalesceKey: key
                )
            } else {
                throw CameraSourceError.resourceUnavailable(item.primaryFilename)
            }

            let img = await Task.detached(priority: highPriority ? .userInitiated : .utility) {
                ImageThumbnailCache.decodeImage(
                    from: payload.data,
                    maxPixelSize: ThumbnailTier.listMaxPixelSize,
                    fallbackEXIFOrientation: payload.httpOrientation,
                    bakeOrientation: true
                )
            }.value
            guard let img else { throw CameraSourceError.resourceUnavailable(item.primaryFilename) }
            return img
        }
    }

    public func loadPreviewImage(for item: CameraPhotoItem) async throws -> UIImage {
        try await loadPreviewImage(for: item, priority: .activePreview)
    }

    public func loadPreviewImage(for item: CameraPhotoItem, priority: CameraWorkPriority) async throws -> UIImage {
        let key = item.dedupKey
        if priority == .activePreview {
            // Preempt any stale neighbor prewarm for a DIFFERENT photo immediately while preserving an in-flight match!
            previewCoalescer.cancelAll(below: .activePreview, excludingKey: key)
            downloader.cancelStalePreviewPrewarms(excludingKey: key)
        }

        return try await previewCoalescer.load(
            key: key,
            priority: priority,
            onPromote: { [weak self] newPrio in
                self?.downloader.promote(key: key, to: newPrio, isPreview: true)
            }
        ) { [weak self] in
            guard let self else { throw CameraSourceError.cancelled }
            let payload: LumixMediaDownloader.SmallMediaPayload
            if let url = item.previewResource?.url ?? item.thumbnailResource?.url {
                payload = try await self.downloader.fetchSmallMediaPayload(
                    url: url,
                    highPriority: priority >= .activePreview,
                    isPreview: true,
                    workPriority: priority,
                    coalesceKey: key
                )
            } else if let url = item.jpgResource?.url {
                payload = try await self.downloader.fetchSmallMediaPayload(
                    url: url,
                    convertHeader: "MediumSize",
                    highPriority: priority >= .activePreview,
                    isPreview: true,
                    workPriority: priority,
                    coalesceKey: key
                )
            } else {
                throw CameraSourceError.resourceUnavailable(item.primaryFilename)
            }

            let img = await Task.detached(priority: priority >= .activePreview ? .userInitiated : .utility) {
                ImageThumbnailCache.decodeImage(
                    from: payload.data,
                    maxPixelSize: ThumbnailTier.previewMaxPixelSize,
                    fallbackEXIFOrientation: payload.httpOrientation,
                    bakeOrientation: false
                )
            }.value
            guard let img else { throw CameraSourceError.resourceUnavailable(item.primaryFilename) }
            return img
        }
    }

    public func loadThumbnailData(for item: CameraPhotoItem, highPriority: Bool) async throws -> Data {
        // Tier 1 (List Grid): strictly smallest thumbnail DT*.JPG (CAM_TN, 160x120, ~5-15 KB);
        // NEVER download full-size original DO*.JPG / DO*.RW2 for grid cells!
        if let url = item.thumbnailResource?.url ?? item.previewResource?.url {
            return try await downloader.fetchSmallMediaData(url: url, highPriority: highPriority, isPreview: false)
        }
        if let url = item.jpgResource?.url {
            return try await downloader.fetchSmallMediaData(url: url, convertHeader: "SmallSize", highPriority: highPriority, isPreview: false)
        }
        throw CameraSourceError.resourceUnavailable(item.primaryFilename)
    }

    public func loadPreviewData(for item: CameraPhotoItem) async throws -> Data {
        // Tier 2 (Full-Screen Preview): dedicated preview lane (never blocked by grid thumbnails!),
        // strictly DL*.JPG (CAM_LRGTN, ~1600x1066, ~80-150 KB).
        if let url = item.previewResource?.url ?? item.thumbnailResource?.url {
            return try await downloader.fetchSmallMediaData(url: url, highPriority: true, isPreview: true)
        }
        if let url = item.jpgResource?.url {
            return try await downloader.fetchSmallMediaData(url: url, convertHeader: "MediumSize", highPriority: true, isPreview: true)
        }
        throw CameraSourceError.resourceUnavailable(item.primaryFilename)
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

        if wantJPG && wantRAW,
           let jpgRes = item.jpgResource, let jpgURL = jpgRes.url,
           let rawRes = item.rawResource, let rawURL = rawRes.url {
            // Overlap JPG + RAW setup/transfer through the 2-slot originalPool so even single-photo
            // RAW+JPG imports or tail items avoid serialized TCP/camera open-close latency.
            var stagedFiles: [URL] = []
            do {
                try await withThrowingTaskGroup(of: (Bool, URL, String).self) { group in
                    group.addTask {
                        let local = try await self.downloader.downloadOriginalFile(
                            url: jpgURL,
                            suggestedFilename: jpgRes.filename,
                            onBytesDelta: onBytesProgress
                        )
                        return (true, local, jpgRes.filename)
                    }
                    group.addTask {
                        let local = try await self.downloader.downloadOriginalFile(
                            url: rawURL,
                            suggestedFilename: rawRes.filename,
                            onBytesDelta: onBytesProgress
                        )
                        return (false, local, rawRes.filename)
                    }
                    for try await (isJPG, localURL, name) in group {
                        stagedFiles.append(localURL)
                        if isJPG {
                            jpgLocalURL = localURL
                            jpgName = name
                        } else {
                            rawLocalURL = localURL
                            rawName = name
                        }
                    }
                }
            } catch {
                for url in stagedFiles {
                    try? FileManager.default.removeItem(at: url)
                }
                throw error
            }
        } else {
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

    // MARK: - App Lifecycle (Background Keep-Alive & Seamless Foreground Resume)

    private func handleDidEnterBackground() {
        let shouldPreserve = stateLock.withLock { () -> Bool in
            guard !_isUserDisconnected, _dddInfo != nil else { return false }
            _isInBackground = true
            _isBackgroundCatalogPaused = true
            return true
        }
        guard shouldPreserve else { return }

        cancelForegroundResume()
        syncBackgroundCatalogGate()
        DebugLogger.shared.info("WiFi", "应用进入后台，暂停后台翻页并申请系统保活窗口以维持 Wi-Fi 会话")

        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.beginBackgroundKeepAlive()
            }
        } else {
            Task { @MainActor [weak self] in
                self?.beginBackgroundKeepAlive()
            }
        }
    }

    private func handleWillEnterForeground() {
        endBackgroundKeepAliveIfNeeded()
        triggerForegroundResumeIfNeeded(source: "willEnterForeground")
    }

    private func handleDidBecomeActive() {
        endBackgroundKeepAliveIfNeeded()
        triggerForegroundResumeIfNeeded(source: "didBecomeActive")
    }

    private func endBackgroundKeepAliveIfNeeded() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.endBackgroundKeepAlive()
            }
        } else {
            Task { @MainActor [weak self] in
                self?.endBackgroundKeepAlive()
            }
        }
    }

    private func triggerForegroundResumeIfNeeded(source: String) {
        let shouldResume = stateLock.withLock { () -> Bool in
            guard !_isUserDisconnected, _dddInfo != nil else {
                _isInBackground = false
                return false
            }
            let wasBackground = _isInBackground
            let heartbeatStopped = (_heartbeatTask == nil)
            let alreadyResuming = (_foregroundResumeTask != nil)
            _isInBackground = false
            return (wasBackground || heartbeatStopped) && !alreadyResuming
        }
        guard shouldResume else { return }
        DebugLogger.shared.info("WiFi", "返回前台 (\(source))，开始静默校验并恢复 Wi-Fi 会话")
        scheduleForegroundResume()
    }

    @MainActor
    private func beginBackgroundKeepAlive() {
        let existing = stateLock.withLock { _bgTaskID }
        guard existing == .invalid else { return }

        let taskID = UIApplication.shared.beginBackgroundTask(withName: "com.lumixfast.wifi.keepalive") { [weak self] in
            guard let self else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self.handleBackgroundTimeExpiring()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleBackgroundTimeExpiring()
                }
            }
        }
        guard taskID != .invalid else {
            DebugLogger.shared.info("WiFi", "系统未分配后台保活时间，直接挂起心跳并保留会话与照片缓存")
            stopHeartbeat()
            return
        }
        stateLock.withLock {
            _bgTaskID = taskID
        }
    }

    @MainActor
    private func endBackgroundKeepAlive() {
        let taskID = stateLock.withLock { () -> UIBackgroundTaskIdentifier in
            let id = _bgTaskID
            _bgTaskID = .invalid
            return id
        }
        if taskID != .invalid {
            UIApplication.shared.endBackgroundTask(taskID)
        }
    }

    @MainActor
    private func handleBackgroundTimeExpiring() {
        DebugLogger.shared.info("WiFi", "后台保活窗口即将到期，优雅挂起心跳并保留当前连接状态与照片目录缓存")
        stopHeartbeat()
        endBackgroundKeepAlive()
    }

    private func scheduleForegroundResume() {
        let resumeID = UUID()
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.resumeSessionOnForeground(resumeID: resumeID)
        }
        let previous = stateLock.withLock { () -> Task<Void, Never>? in
            let old = _foregroundResumeTask
            _foregroundResumeTask = task
            _foregroundResumeID = resumeID
            return old
        }
        previous?.cancel()
    }

    private func cancelForegroundResume() {
        let task = stateLock.withLock { () -> Task<Void, Never>? in
            let t = _foregroundResumeTask
            _foregroundResumeTask = nil
            _foregroundResumeID = nil
            return t
        }
        task?.cancel()
    }

    private func clearForegroundResumeReference(id: UUID) {
        stateLock.withLock {
            if _foregroundResumeID == id {
                _foregroundResumeTask = nil
                _foregroundResumeID = nil
            }
        }
    }

    private func resumeSessionOnForeground(resumeID: UUID) async {
        defer { clearForegroundResumeReference(id: resumeID) }
        guard !Task.isCancelled, !isUserDisconnected(), !isInBackground() else { return }

        let host = configuredHost

        // Step 1: Fast probe of the existing X-SESSION_ID (~10ms). Try twice because iOS Wi-Fi
        // radio/sockets can take 150-300ms to wake right after returning from suspension.
        var aliveState: LumixStateInfo?
        for probe in 1...2 {
            if Task.isCancelled || isUserDisconnected() || isInBackground() { return }
            if let st = try? await commandActor.getState(cameraHost: host) {
                aliveState = st
                break
            }
            if probe == 1 {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }

        if let st = aliveState {
            DebugLogger.shared.info("WiFi", "前台恢复：原 Wi-Fi 会话仍有效 (mode=\(st.camMode ?? "?"), cur=\(st.currentSD?.rawValue ?? "?"))")
            var latestState = st
            if st.camMode?.lowercased() != "play" {
                _ = try? await commandActor.sendPlayMode(cameraHost: host)
                for _ in 1...10 {
                    if Task.isCancelled || isUserDisconnected() || isInBackground() { return }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    if let polled = try? await commandActor.getState(cameraHost: host) {
                        latestState = polled
                        if polled.camMode?.lowercased() == "play" { break }
                    }
                }
            }

            let contentInfo = try? await commandActor.getContentInfo(cameraHost: host)
            refreshStatusFromForegroundProbe(latestState, totalContentCount: contentInfo?.totalContentNumber)
            startHeartbeatLoop()

            let (cachedItems, cachedSlot, cachedTotal) = cachedCatalogSnapshot()
            let currentSlot = latestState.currentSD ?? cachedSlot
            let newTotal = contentInfo?.totalContentNumber ?? cachedTotal

            let canReuse = !cachedItems.isEmpty
                && cachedSlot == currentSlot
                && (newTotal == 0 || newTotal == cachedTotal)

            await setBackgroundCatalogPausedAsync(false)
            if canReuse {
                DebugLogger.shared.info("WiFi", "复用已缓存照片目录 (\(cachedItems.count) 项，总数=\(cachedTotal))，无需重新拉取")
            } else if !isInBackground() && !isUserDisconnected() {
                DebugLogger.shared.info("WiFi", "检测到相册变化 (缓存=\(cachedTotal) -> 当前=\(newTotal))，增量刷新列表")
                _ = try? await refreshPhotoList()
            }
            return
        }

        // Step 2: Session timed out while suspended -> silently re-handshake using persistent clientUUID
        // (camera auto-approves without prompting) while keeping the gallery intact on screen.
        DebugLogger.shared.info("WiFi", "原会话已休眠超时，尝试静默恢复握手并复用照片缓存...")
        let reconnected = await attemptSilentReconnectWithCacheReuse(reason: L10n.tr("source.wifi.restoring_session"), showReconnectingBanner: false)
        if !reconnected && !Task.isCancelled && !isUserDisconnected() && !isInBackground() {
            await setBackgroundCatalogPausedAsync(false)
            markSessionLost(reason: L10n.tr("source.wifi.connection_lost"))
        }
    }

    @discardableResult
    private func attemptSilentReconnectWithCacheReuse(
        reason: String,
        showReconnectingBanner: Bool
    ) async -> Bool {
        for attempt in 1...3 {
            if Task.isCancelled || isUserDisconnected() || isInBackground() {
                return false
            }
            if showReconnectingBanner || attempt > 1 {
                updateState(.reconnecting(attempt: attempt, reason: reason))
            }
            DebugLogger.shared.info("WiFi", "静默重连尝试 (\(attempt)/3)...")
            do {
                let (ddd, deviceStatus, contentInfo) = try await performSilentReconnect(allowSSDPFallback: attempt >= 2)
                if Task.isCancelled || isUserDisconnected() { return false }

                let reusable = await canReuseCachedCatalog(
                    ddd: ddd,
                    currentSlot: deviceStatus.currentSlot,
                    newTotal: contentInfo.totalContentNumber
                )
                startHeartbeatLoop()
                await setBackgroundCatalogPausedAsync(false)

                if reusable {
                    let cachedCount = stateLock.withLock { _cachedCatalogItems.count }
                    DebugLogger.shared.info("WiFi", "静默重连成功并验证目录未变更，直接复用缓存 (\(cachedCount) 项)")
                } else if contentInfo.totalContentNumber > 0 && !isInBackground() && !isUserDisconnected() {
                    DebugLogger.shared.info("WiFi", "静默重连成功，目录有更新，重新拉取照片列表")
                    _ = try? await refreshPhotoList()
                }
                return true
            } catch {
                DebugLogger.shared.warn("WiFi", "静默重连第 \(attempt) 次失败: \(error.localizedDescription)")
                if attempt < 3 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        }
        return false
    }

    private func performSilentReconnect(
        allowSSDPFallback: Bool
    ) async throws -> (ddd: LumixDDDInfo, status: CameraDeviceStatus, contentInfo: LumixContentInfo) {
        let preferredHost = configuredHost
        var targetHost = preferredHost
        let ddd: LumixDDDInfo

        if let existingDDD = currentDDD(), existingDDD.cdsControlURL.host == preferredHost {
            if let directURL = URL(string: "http://\(preferredHost):60606/Lumix/Server0/ddd"),
               let freshDDD = try? await commandActor.fetchDDD(dddURL: directURL, cameraHost: preferredHost) {
                ddd = freshDDD
            } else if allowSSDPFallback,
                      let first = (await LumixSSDPDiscovery.discover(preferredHost: preferredHost, timeoutSeconds: 1.5)).first {
                targetHost = first.host
                if let prefetched = first.prefetchedDDDData {
                    ddd = LumixDDDParser.parse(data: prefetched, cameraHost: targetHost)
                } else {
                    ddd = try await commandActor.fetchDDD(dddURL: first.dddURL, cameraHost: targetHost)
                }
            } else {
                ddd = existingDDD
            }
        } else if allowSSDPFallback,
                  let first = (await LumixSSDPDiscovery.discover(preferredHost: preferredHost, timeoutSeconds: 1.5)).first {
            targetHost = first.host
            if let prefetched = first.prefetchedDDDData {
                ddd = LumixDDDParser.parse(data: prefetched, cameraHost: targetHost)
            } else {
                ddd = try await commandActor.fetchDDD(dddURL: first.dddURL, cameraHost: targetHost)
            }
        } else {
            guard let directURL = URL(string: "http://\(preferredHost):60606/Lumix/Server0/ddd") else {
                throw CameraSourceError.invalidEndpoint(preferredHost)
            }
            ddd = try await commandActor.fetchDDD(dddURL: directURL, cameraHost: preferredHost)
        }

        let clientUUID = LumixCrypto.persistentClientUUID()
        _ = try await commandActor.handshake(
            cameraHost: targetHost,
            requiresEncryption: ddd.requiresEncryptedHandshake,
            clientUUID: clientUUID,
            deviceName: LumixCrypto.defaultDeviceName,
            onAwaitingApproval: { [weak self] in
                self?.updateState(.awaitingCameraApproval(
                    prompt: L10n.tr("source.wifi.approve_on_camera", ddd.friendlyName)
                ))
            }
        )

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
            _lastContentInfoFetchedAt = Date()
        }
        updateState(.connected(deviceStatus))
        return (ddd, deviceStatus, contentInfo)
    }

    private func canReuseCachedCatalog(
        ddd: LumixDDDInfo,
        currentSlot: SDSlot?,
        newTotal: Int
    ) async -> Bool {
        let (cachedItems, cachedSlot, cachedTotal) = cachedCatalogSnapshot()
        guard !cachedItems.isEmpty,
              cachedSlot == currentSlot,
              newTotal > 0,
              newTotal == cachedTotal else {
            return false
        }

        // Single-item tail probe (~175ms): verify the newest item ID and media URLs still match
        // so we can reuse the entire in-memory catalog with 0 full Browse re-fetches.
        do {
            var probeIndex = max(0, newTotal - 1)
            var probePage = try await commandActor.browseContentDirectory(
                cdsControlURL: ddd.cdsControlURL,
                objectID: "0",
                startingIndex: probeIndex,
                requestedCount: 1
            )
            if probePage.items.isEmpty && probePage.totalMatches > 0 && probeIndex >= probePage.totalMatches {
                probeIndex = probePage.totalMatches - 1
                probePage = try await commandActor.browseContentDirectory(
                    cdsControlURL: ddd.cdsControlURL,
                    objectID: "0",
                    startingIndex: probeIndex,
                    requestedCount: 1
                )
            }
            guard let latestItem = probePage.items.first else {
                return false
            }
            return cachedItems.contains { existing in
                existing.id == latestItem.id
                    && existing.thumbnailResource?.url == latestItem.thumbnailResource?.url
                    && existing.jpgResource?.url == latestItem.jpgResource?.url
                    && existing.rawResource?.url == latestItem.rawResource?.url
            }
        } catch {
            DebugLogger.shared.warn("WiFi", "尾项校验失败，将重新刷新照片列表: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Adaptive Heartbeat & Foreground Auto-Reconnect

    private func startHeartbeatLoop() {
        stopHeartbeat()
        let heartbeatID = UUID()
        let task = Task { [weak self] in
            var consecutiveFailures = 0
            var backgroundFailures = 0
            var lastHeartbeatAt = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard let self, !Task.isCancelled else { break }
                if self.isUserDisconnected() { break }

                // During active high-speed transfers, avoid interrupting camera RTOS/airtime every 2.5s
                // while media bytes are actively flowing on :50001 (still ping at least every 8s to keep session alive).
                let now = Date()
                if self.demandController.isDemandActive(.transfer),
                   now.timeIntervalSince(self.downloader.lastMediaActivityDate) < 5.0,
                   now.timeIntervalSince(lastHeartbeatAt) < 8.0 {
                    consecutiveFailures = 0
                    continue
                }

                let host = self.configuredHost
                do {
                    let camState = try await self.commandActor.getState(cameraHost: host)
                    lastHeartbeatAt = Date()
                    consecutiveFailures = 0
                    backgroundFailures = 0
                    self.refreshStatusFromHeartbeat(camState)
                } catch {
                    if self.isInBackground() {
                        backgroundFailures += 1
                        if backgroundFailures >= 2 {
                            DebugLogger.shared.info("Heartbeat", "后台网络已挂起，暂停心跳等待返回前台自动恢复: \(error.localizedDescription)")
                            self.clearHeartbeatTaskReference(id: heartbeatID)
                            break
                        }
                        continue
                    }

                    consecutiveFailures += 1
                    DebugLogger.shared.warn("Heartbeat", "心跳失败 (\(consecutiveFailures)/4): \(error.localizedDescription)")
                    if consecutiveFailures >= 4 {
                        self.clearHeartbeatTaskReference(id: heartbeatID)
                        await self.attemptForegroundAutoReconnect()
                        break
                    }
                }
            }
        }
        stateLock.withLock {
            _heartbeatTask = task
            _heartbeatID = heartbeatID
        }
    }

    private func attemptForegroundAutoReconnect() async {
        guard !Task.isCancelled, !isUserDisconnected(), !isInBackground() else { return }
        let reconnected = await attemptSilentReconnectWithCacheReuse(reason: L10n.tr("source.wifi.heartbeat_timeout"), showReconnectingBanner: true)
        if !reconnected && !Task.isCancelled && !isUserDisconnected() && !isInBackground() {
            markSessionLost(reason: L10n.tr("source.wifi.connection_lost"))
        }
    }

    private func markSessionLost(reason: String) {
        stopHeartbeat()
        cancelCatalogStream()
        stateLock.withLock {
            _dddInfo = nil
            _latestDeviceStatus = nil
        }
        onLoadingProgress?(.idle)
        updateState(.disconnected(reason: reason))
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

    private func refreshStatusFromForegroundProbe(_ camState: LumixStateInfo, totalContentCount: Int?) {
        let updatedStatus: CameraDeviceStatus? = stateLock.withLock {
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
                totalContentCount: totalContentCount ?? prev.totalContentCount,
                endpointDescription: prev.endpointDescription
            )
            _latestDeviceStatus = updated
            if totalContentCount != nil {
                _lastContentInfoFetchedAt = Date()
            }
            return updated
        }
        if let updatedStatus {
            updateState(.connected(updatedStatus))
        }
    }

    private func stopHeartbeat() {
        let task = stateLock.withLock { () -> Task<Void, Never>? in
            let t = _heartbeatTask
            _heartbeatTask = nil
            _heartbeatID = nil
            return t
        }
        task?.cancel()
    }

    private func clearHeartbeatTaskReference(id: UUID) {
        stateLock.withLock {
            if _heartbeatID == id {
                _heartbeatTask = nil
                _heartbeatID = nil
            }
        }
    }

    private func updateCachedCatalog(items: [CameraPhotoItem], totalCount: Int) {
        stateLock.withLock {
            _cachedCatalogItems = items
            _cachedCatalogSlot = _latestDeviceStatus?.currentSlot
            if let reported = _latestDeviceStatus?.totalContentCount, reported > 0 {
                _cachedCatalogTotalCount = reported
            } else {
                _cachedCatalogTotalCount = totalCount
            }
        }
    }

    private func cachedCatalogSnapshot() -> (items: [CameraPhotoItem], slot: SDSlot?, totalCount: Int) {
        stateLock.withLock {
            (_cachedCatalogItems, _cachedCatalogSlot, _cachedCatalogTotalCount)
        }
    }

    private func setBackgroundCatalogPausedAsync(_ paused: Bool) async {
        stateLock.withLock {
            _isBackgroundCatalogPaused = paused
        }
        await syncBackgroundCatalogGateNow()
    }

    private func syncBackgroundCatalogGate() {
        Task { [weak self] in
            await self?.syncBackgroundCatalogGateNow()
        }
    }

    private func syncBackgroundCatalogGateNow() async {
        let shouldPause = stateLock.withLock {
            _isBackgroundCatalogPaused
        }
        await backgroundCatalogGate.setPaused(shouldPause)
    }

    private func isInBackground() -> Bool {
        stateLock.withLock { _isInBackground }
    }

    private func isBackgroundCatalogPaused() -> Bool {
        stateLock.withLock { _isBackgroundCatalogPaused }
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
