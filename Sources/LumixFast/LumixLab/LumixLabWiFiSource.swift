import CoreGraphics
import CryptoKit
import Darwin
import Foundation
@preconcurrency import Network
@preconcurrency import NetworkExtension
@preconcurrency import Security
import UIKit

/// Unified LUMIX Lab `CameraPhotoSource` combining:
/// 1. `CoreBluetooth` auto-pairing, credential decryption, 5GHz band toggle, and remote Wi-Fi AP activation (`1FE71B85`).
/// 2. Dual-track Wi-Fi hotspot join: tries `NEHotspotConfigurationManager` first (paid cert = 1-tap system popup),
///    and gracefully falls back under free sideload / LiveContainer to live `NWPathMonitor` + `:443` auto-detection
///    paired with embedded step-by-step UI guidance.
/// 3. HTTPS `:443` JSON REST catalog streaming, dual SD slot switching (S5M2/G9II/GH7/S1II), letterbox-trimmed
///    thumbnails, full-screen previews, and 4 MiB `Range` chunked downloads integrated with `PriorityDemandController`.
/// Generation-safe gate holding grid thumbnail fetches until the fast (~1s) JSON catalog stream completes
/// so a hanging thumbnail item cannot wedge S5M2's HTTPD threads before all catalog pages are retrieved.
private final class CatalogPhaseGate: @unchecked Sendable {
    private struct Waiter {
        let continuation: CheckedContinuation<Void, Error>
        var timeoutTask: Task<Void, Never>?
    }

    private let lock = NSLock()
    private var isOpen = true
    private var generation: UInt64 = 0
    private var waiters: [UUID: Waiter] = [:]

    func closeForNewGeneration() -> UInt64 {
        lock.withLock {
            generation &+= 1
            isOpen = false
            return generation
        }
    }

    func open(ifGeneration expected: UInt64) {
        let entries = lock.withLock { () -> [Waiter] in
            guard generation == expected, !isOpen else { return [] }
            isOpen = true
            let list = Array(waiters.values)
            waiters.removeAll()
            return list
        }
        for entry in entries {
            entry.timeoutTask?.cancel()
            entry.continuation.resume()
        }
    }

    func openAll() {
        let entries = lock.withLock { () -> [Waiter] in
            generation &+= 1
            isOpen = true
            let list = Array(waiters.values)
            waiters.removeAll()
            return list
        }
        for entry in entries {
            entry.timeoutTask?.cancel()
            entry.continuation.resume()
        }
    }

    func waitUntilOpen(maxWaitNanoseconds: UInt64 = 8_000_000_000) async throws {
        try Task.checkCancellation()
        if lock.withLock({ isOpen }) {
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let outcome: Int = lock.withLock {
                    if Task.isCancelled { return -1 }
                    if isOpen { return 1 }
                    waiters[id] = Waiter(continuation: continuation, timeoutTask: nil)
                    return 0
                }
                if outcome == 1 {
                    continuation.resume()
                    return
                }
                if outcome == -1 {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let timeout = Task.detached(priority: .utility) { [weak self] in
                    try? await Task.sleep(nanoseconds: maxWaitNanoseconds)
                    guard !Task.isCancelled, let self else { return }
                    let entry = self.lock.withLock { self.waiters.removeValue(forKey: id) }
                    entry?.continuation.resume()
                }
                let shouldCancelTimeout = lock.withLock { () -> Bool in
                    if waiters[id] != nil {
                        waiters[id]?.timeoutTask = timeout
                        return false
                    }
                    return true
                }
                if shouldCancelTimeout {
                    timeout.cancel()
                }
            }
        } onCancel: {
            let entry = self.lock.withLock { self.waiters.removeValue(forKey: id) }
            entry?.timeoutTask?.cancel()
            entry?.continuation.resume(throwing: CancellationError())
        }
    }
}

public final class LumixLabWiFiSource: CameraPhotoSource, @unchecked Sendable {
    public let linkType: CameraLinkType = .wifi
    public var optimalTransferConcurrency: Int { 1 }

    public var onStateChange: (@Sendable (CameraConnectionState) -> Void)?
    public var onItemsUpdated: (@Sendable ([CameraPhotoItem]) -> Void)?
    public var onLoadingProgress: (@Sendable (CatalogLoadingProgress) -> Void)?
    public var onWorkflowStateChange: (@Sendable (LumixLabWorkflowState) -> Void)?

    public let bleManager: LumixLabBLEManager

    private let httpsClient = LumixLabHTTPSClient()
    private let demandController = PriorityDemandController()
    private let catalogPhaseGate = CatalogPhaseGate()
    private let thumbPool: PriorityPermitPool
    private let previewPool: PriorityPermitPool
    private let transferPool: PriorityPermitPool
    private let thumbCoalescer = InFlightImageCoalescer()
    private let previewCoalescer = InFlightImageCoalescer()
    private let stateLock = NSLock()
    private let clientUUID: UUID

    private var _state: CameraConnectionState = .disconnected(reason: L10n.tr("source.lab.initial_disconnected"))
    private var _workflowState: LumixLabWorkflowState = .unpaired
    private var _latestDeviceStatus: CameraDeviceStatus?
    private var _currentSlot: SDSlot = .sd1
    private var _confirmedRemoteSlot: SDSlot?
    private var _activeHost: String = LumixLabConstants.defaultHotspotHost
    private var _activeCredentials: LumixLabWiFiCredentials?
    private var _appliedHotspotSSID: String?
    private var _cachedCatalogItems: [CameraPhotoItem] = []
    private var _labItemsByID: [String: LumixLabGalleryItem] = [:]
    private var _quarantinedThumbnailKeys: Set<String> = []
    private var _cameraUsesExplicitThumbCategory1 = false
    private var _catalogStreamTask: Task<Void, Never>?
    private var _hotspotMonitorTask: Task<Void, Never>?
    private var _pathMonitor: NWPathMonitor?
    private let pathMonitorQueue = DispatchQueue(label: "com.lumixfast.lab.wifi.path")
    private var _pendingJoinContinuation: CheckedContinuation<Void, Error>?
    private var _isConnectingWiFi = false
    private var _isFinishingHotspotJoin = false
    private var _legacyPreviewToken: UUID?
    private var _fgObserver: (any NSObjectProtocol)?

    public var cachedCatalogItems: [CameraPhotoItem] {
        stateLock.withLock { _cachedCatalogItems }
    }

    public var currentWorkflowState: LumixLabWorkflowState {
        stateLock.withLock { _workflowState }
    }

    public var currentState: CameraConnectionState {
        get async {
            stateLock.withLock { _state }
        }
    }

    @MainActor
    public init() {
        let uuid = LumixLabStore.persistentClientUUID()
        self.clientUUID = uuid
        self.bleManager = LumixLabBLEManager(clientUUID: uuid)
        self.thumbPool = PriorityPermitPool(value: 2, demandController: demandController)
        self.previewPool = PriorityPermitPool(value: 1, demandController: demandController)
        self.transferPool = PriorityPermitPool(value: 1, demandController: demandController)

        wireBLECallbacks()
        installForegroundObserver()

        if let paired = bleManager.pairedCamera {
            _workflowState = .waitingForPairedCamera(cameraName: paired.displayName)
            _state = .disconnected(reason: L10n.tr("source.lab.waiting_paired", paired.displayName))
        } else {
            _workflowState = .unpaired
            _state = .disconnected(reason: L10n.tr("source.lab.scan_to_pair"))
        }
    }

    deinit {
        if let _fgObserver { NotificationCenter.default.removeObserver(_fgObserver) }
        _catalogStreamTask?.cancel()
        _hotspotMonitorTask?.cancel()
        _pathMonitor?.cancel()
    }

    // MARK: - BLE Lifecycle & UI Actions

    @MainActor
    public func startBLEIfNeeded() {
        bleManager.startIfNeeded()
    }

    @MainActor
    public func startScanning() {
        bleManager.startManualScan()
    }

    @MainActor
    public func stopScanning() {
        bleManager.stopManualScan()
    }

    @MainActor
    public func pairWithCamera(id: UUID) {
        bleManager.pairWithDiscoveredCamera(id: id)
    }

    @MainActor
    public func reconnectBLE() {
        bleManager.reconnectPairedCamera()
    }

    @MainActor
    public func unpairCamera() {
        cancelWiFiSetupInternal(releaseAP: false)
        httpsClient.reset()
        bleManager.unpairCamera()
        clearCatalogCache()
        updateWorkflow(.unpaired)
        updateState(.disconnected(reason: L10n.tr("source.lab.unpaired_disconnected")))
    }

    @MainActor
    public func setWiFiFrequencyBand(_ band: LumixLabFrequencyBand) async throws {
        try await bleManager.setWiFiFrequencyBand(band)
    }

    /// Triggered when the user taps "我已连上，立即检测" or returns to foreground from Settings / Control Center.
    @MainActor
    public func probeHotspotNow() {
        guard case .awaitingHotspotJoin(let creds, _, _) = currentWorkflowState else { return }
        Task { [weak self] in
            guard let self else { return }
            if let host = await self.detectCameraHost(
                expectedFingerprint: creds.certificateFingerprint,
                attempts: 2,
                perAttemptTimeout: 1.5
            ) {
                await self.finishHotspotJoin(host: host, credentials: creds)
            }
        }
    }

    /// Cancels an in-progress BLE pairing/handshake or Wi-Fi AP activation / hotspot join wait.
    @MainActor
    public func cancelWiFiSetup() {
        cancelWiFiSetupInternal(releaseAP: true)
        if !bleManager.isReady {
            bleManager.cancelActiveConnection()
        }
        if let telemetry = bleManager.telemetry, bleManager.isReady {
            let hasOnce = bleManager.pairedCamera?.hasConnectedWiFiOnce ?? false
            updateWorkflow(.bleReady(telemetry: telemetry, hasConnectedWiFiOnce: hasOnce))
            updateState(.disconnected(reason: L10n.tr("source.lab.ble_connected_prompt", telemetry.displayName)))
        } else if let paired = bleManager.pairedCamera {
            updateWorkflow(.waitingForPairedCamera(cameraName: paired.displayName))
            updateState(.disconnected(reason: L10n.tr("source.lab.waiting_online", paired.displayName)))
        } else {
            updateWorkflow(.unpaired)
            updateState(.disconnected(reason: L10n.tr("source.lab.pair_first")))
        }
    }

    // MARK: - CameraPhotoSource Connection Lifecycle

    public func connect() async throws {
        let alreadyConnected = stateLock.withLock { _state.isConnected }
        if alreadyConnected { return }

        let (bleReady, cameraName, pairedExists, hasOnce) = await MainActor.run {
            (
                bleManager.isReady,
                bleManager.telemetry?.displayName ?? bleManager.pairedCamera?.displayName ?? L10n.tr("common.lumix_camera"),
                bleManager.pairedCamera != nil,
                bleManager.pairedCamera?.hasConnectedWiFiOnce ?? false
            )
        }

        guard bleReady else {
            if pairedExists {
                await MainActor.run { bleManager.reconnectPairedCamera() }
                throw CameraSourceError.protocolError(L10n.tr("source.lab.ble_not_connected"))
            } else {
                await MainActor.run { bleManager.startManualScan() }
                throw CameraSourceError.protocolError(L10n.tr("source.lab.scan_and_pair_first"))
            }
        }

        stateLock.withLock { _isConnectingWiFi = true }
        defer { stateLock.withLock { _isConnectingWiFi = false } }

        do {
            // 1. Read Wi-Fi credentials & TLS certificate fingerprint over BLE
            updateWorkflow(.readingCredentials(cameraName: cameraName))
            updateState(.connecting(detail: L10n.tr("source.lab.reading_creds", cameraName)))
            let creds = try await bleManager.readWiFiCredentials()
            stateLock.withLock { _activeCredentials = creds }

            // 2. Ask camera to enable its internal Wi-Fi AP via ACTION_MODE=0x01
            updateWorkflow(.startingCameraAP(cameraName: cameraName, ssid: creds.ssid))
            updateState(.connecting(detail: L10n.tr("source.lab.starting_ap")))
            try await bleManager.enableCameraWiFiAP(timeoutSeconds: 12)

            // 3. Try system auto-join via NEHotspotConfigurationManager first (paid cert = 1-tap popup)
            updateWorkflow(.joiningHotspotAuto(ssid: creds.ssid))
            updateState(.connecting(detail: L10n.tr("source.lab.joining_hotspot", creds.ssid)))

            let autoJoined = await trySystemAutoJoinHotspot(credentials: creds)
            if autoJoined {
                if let host = await detectCameraHost(
                    expectedFingerprint: creds.certificateFingerprint,
                    attempts: 10,
                    perAttemptTimeout: 1.5
                ) {
                    try await authenticateAndComplete(host: host, credentials: creds)
                    return
                }
            }

            // 4. Dual-track fallback (free sideload / LiveContainer without HotspotConfiguration entitlement):
            //    Wait while live-probing 192.168.54.1:443 so iOS Auto-Join (outdoors) or Control Center switch (indoors)
            //    immediately authenticates and opens the gallery!
            let isFirstTime = !hasOnce
            let notice = isFirstTime
                ? L10n.tr("source.lab.guide_first_time")
                : L10n.tr("source.lab.guide_returning", creds.ssid)
            updateWorkflow(.awaitingHotspotJoin(credentials: creds, isFirstTime: isFirstTime, autoJoinNotice: notice))
            updateState(.awaitingCameraApproval(prompt: L10n.tr("source.lab.hotspot_ready", creds.ssid)))

            try await waitForManualOrAutoHotspotJoin(credentials: creds)
        } catch is CancellationError {
            await MainActor.run { bleManager.releaseCameraWiFiAP() }
            throw CameraSourceError.cancelled
        } catch {
            await MainActor.run { bleManager.releaseCameraWiFiAP() }
            let hint = recoveryHint(for: error)
            updateWorkflow(.failed(message: error.localizedDescription, recoveryHint: hint, canRetryWiFi: true))
            updateState(.error(error.localizedDescription))
            throw error
        }
    }

    public func disconnect() async {
        cancelCatalogStream()
        catalogPhaseGate.openAll()
        thumbCoalescer.cancelAll(below: .activeTransfer)
        previewCoalescer.cancelAll(below: .activeTransfer)
        setPreviewPriorityActive(false)
        stopHotspotMonitoring()

        let wasConnected = stateLock.withLock { _state.isConnected }
        let appliedSSID = stateLock.withLock { () -> String? in
            let s = _appliedHotspotSSID
            _appliedHotspotSSID = nil
            return s
        }

        if wasConnected {
            do {
                try await httpsClient.sendCommand("wifioff")
                DebugLogger.shared.info("LabWiFi", "已向相机发送 wifioff 关闭机内 Wi-Fi 热点")
            } catch {
                DebugLogger.shared.warn("LabWiFi", "发送 wifioff 失败（可能已断开）: \(error.localizedDescription)")
            }
        } else {
            await MainActor.run { bleManager.releaseCameraWiFiAP() }
        }

        httpsClient.reset()
        if let appliedSSID {
            NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: appliedSSID)
        }

        clearCatalogCache()
        onLoadingProgress?(.idle)

        await MainActor.run {
            if let telemetry = bleManager.telemetry, bleManager.isReady {
                let hasOnce = bleManager.pairedCamera?.hasConnectedWiFiOnce ?? false
                updateWorkflow(.bleReady(telemetry: telemetry, hasConnectedWiFiOnce: hasOnce))
                updateState(.disconnected(reason: L10n.tr("source.lab.disconnected_ble_alive")))
            } else if let paired = bleManager.pairedCamera {
                updateWorkflow(.waitingForPairedCamera(cameraName: paired.displayName))
                updateState(.disconnected(reason: L10n.tr("source.lab.disconnected_waiting_ble", paired.displayName)))
            } else {
                updateWorkflow(.unpaired)
                updateState(.disconnected(reason: L10n.tr("source.lab.disconnected")))
            }
        }
    }

    // MARK: - Catalog & Dual SD Slot Switching

    public func refreshPhotoList() async throws -> [CameraPhotoItem] {
        guard httpsClient.isAuthenticated else {
            throw CameraSourceError.notConnected
        }

        cancelCatalogStream()
        let catalogGen = catalogPhaseGate.closeForNewGeneration()
        var handedGateToStream = false
        defer {
            if !handedGateToStream {
                catalogPhaseGate.open(ifGeneration: catalogGen)
            }
        }

        thumbCoalescer.cancelAll(below: .visibleThumbnail)
        onLoadingProgress?(
            CatalogLoadingProgress(isLoading: true, loadedCount: 0, totalCount: nil, message: L10n.tr("source.lab.loading_catalog"))
        )

        let (slot, confirmedSlot) = stateLock.withLock { (_currentSlot, _confirmedRemoteSlot) }
        let slotName = (slot == .sd1) ? "SD1" : "SD2"
        var didCallSetCurrentSD = false
        if confirmedSlot != slot {
            didCallSetCurrentSD = true
            do {
                try await httpsClient.setCurrentSD(slotName)
                stateLock.withLock { _confirmedRemoteSlot = slot }
                DebugLogger.shared.info("LabWiFi", "已确认当前存储卡槽: \(slotName)")
            } catch {
                DebugLogger.shared.warn("LabWiFi", "setCurrentSD(\(slotName)) 警告（单卡槽或已就绪时可忽略）: \(error.localizedDescription)")
            }
        }

        let totalCount: Int
        do {
            totalCount = try await httpsClient.fetchCount()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if !didCallSetCurrentSD {
                stateLock.withLock { _confirmedRemoteSlot = nil }
                do {
                    try await httpsClient.setCurrentSD(slotName)
                    stateLock.withLock { _confirmedRemoteSlot = slot }
                } catch {
                    DebugLogger.shared.warn("LabWiFi", "刷新重试 setCurrentSD(\(slotName)) 警告: \(error.localizedDescription)")
                }
                totalCount = try await httpsClient.fetchCount()
            } else {
                throw error
            }
        }
        DebugLogger.shared.info("LabWiFi", "当前卡槽照片总数: \(totalCount)")

        updateDeviceTotalCount(totalCount)

        guard totalCount > 0 else {
            stateLock.withLock {
                _cachedCatalogItems = []
                _labItemsByID = [:]
                _quarantinedThumbnailKeys.removeAll()
                _cameraUsesExplicitThumbCategory1 = false
            }
            onItemsUpdated?([])
            onLoadingProgress?(.idle)
            return []
        }

        onLoadingProgress?(
            CatalogLoadingProgress(isLoading: true, loadedCount: 0, totalCount: totalCount, message: L10n.tr("source.lab.loading_latest"))
        )

        let firstPageSize = 24
        let firstStart = max(0, totalCount - firstPageSize)
        let firstLimit = totalCount - firstStart
        let rawFirstPage = try await httpsClient.fetchGalleryInfo(startIndex: firstStart, limit: firstLimit, highPriority: true)
        let sortedFirst = Self.sortedNewestFirst(rawFirstPage)

        var labMap: [String: LumixLabGalleryItem] = [:]
        var loggedSpecialCount = 0
        stateLock.withLock {
            _quarantinedThumbnailKeys.removeAll()
            _cameraUsesExplicitThumbCategory1 = false
        }
        let photoItems = ingestGalleryItems(sortedFirst, into: &labMap, loggedSpecialCount: &loggedSpecialCount)

        stateLock.withLock {
            _cachedCatalogItems = photoItems
            _labItemsByID = labMap
        }
        onItemsUpdated?(photoItems)

        if firstStart > 0 {
            onLoadingProgress?(
                CatalogLoadingProgress(isLoading: true, loadedCount: photoItems.count, totalCount: totalCount, message: nil)
            )
            let seedItems = photoItems
            let seedMap = labMap
            let seedSpecialCount = loggedSpecialCount
            handedGateToStream = true
            let task = Task<Void, Never> { [weak self] in
                await self?.streamRemainingPages(
                    initialCursor: firstStart,
                    totalCount: totalCount,
                    seedItems: seedItems,
                    seedMap: seedMap,
                    initialLoggedSpecialCount: seedSpecialCount,
                    catalogGeneration: catalogGen
                )
            }
            stateLock.withLock { _catalogStreamTask = task }
        } else {
            onLoadingProgress?(.idle)
        }

        return photoItems
    }

    public func switchSDSlot(_ slot: SDSlot) async throws {
        guard httpsClient.isAuthenticated else {
            throw CameraSourceError.notConnected
        }
        cancelCatalogStream()
        catalogPhaseGate.openAll()
        let slotName = (slot == .sd1) ? "SD1" : "SD2"
        try await httpsClient.setCurrentSD(slotName)

        let updatedStatus = stateLock.withLock { () -> CameraDeviceStatus? in
            _currentSlot = slot
            _confirmedRemoteSlot = slot
            _cachedCatalogItems = []
            _labItemsByID = [:]
            _quarantinedThumbnailKeys.removeAll()
            _cameraUsesExplicitThumbCategory1 = false
            guard let prev = _latestDeviceStatus else { return nil }
            let next = CameraDeviceStatus(
                linkType: prev.linkType,
                modelName: prev.modelName,
                friendlyName: prev.friendlyName,
                firmwareVersion: prev.firmwareVersion,
                batteryText: prev.batteryText,
                currentSlot: slot,
                sd1Inserted: prev.sd1Inserted,
                sd2Inserted: prev.sd2Inserted,
                totalContentCount: nil,
                endpointDescription: prev.endpointDescription
            )
            _latestDeviceStatus = next
            return next
        }
        if let updatedStatus {
            updateState(.connected(updatedStatus))
            updateWorkflow(.connected(updatedStatus))
        }
    }

    private func ingestGalleryItems(
        _ rawList: [LumixLabGalleryItem],
        into map: inout [String: LumixLabGalleryItem],
        loggedSpecialCount: inout Int
    ) -> [CameraPhotoItem] {
        var added: [CameraPhotoItem] = []
        added.reserveCapacity(rawList.count)
        var sawCat1 = false
        for raw in rawList {
            if raw.thumbnailCategory == 1 {
                sawCat1 = true
            }
            let converted = raw.toCameraPhotoItem()
            guard map[converted.id] == nil else { continue }
            map[converted.id] = raw
            added.append(converted)

            let isUnusual = (raw.burstCount ?? 0) > 0
                || (raw.burstType ?? 0) > 0
                || (raw.thumbnailCategory != nil && raw.thumbnailCategory != 1 && raw.thumbnailCategory != 0)
                || (raw.fileSize == 0 && (raw.rawSize ?? 0) == 0)
            if isUnusual && loggedSpecialCount < 8 {
                loggedSpecialCount += 1
                DebugLogger.shared.info(
                    "LabWiFi",
                    "检测到特殊媒体条目: id=\(raw.imageID) file=\(raw.fileName ?? "nil") type=\(raw.type ?? -1) size=\(raw.fileSize ?? -1) rawSize=\(raw.rawSize ?? -1) thumbCat=\(raw.thumbnailCategory ?? -1) burstCount=\(raw.burstCount ?? -1) burstType=\(raw.burstType ?? -1) burstId=\(raw.burstID ?? "nil")"
                )
            }
        }
        if sawCat1 {
            stateLock.withLock { _cameraUsesExplicitThumbCategory1 = true }
        }
        return added
    }

    // MARK: - Thumbnails, Previews & Original Downloads

    public func loadThumbnailData(for item: CameraPhotoItem, highPriority: Bool) async throws -> Data {
        try await catalogPhaseGate.waitUntilOpen()
        let priority: CameraWorkPriority = highPriority ? .visibleThumbnail : .thumbnailPrefetch
        let imageID = resolveImageID(for: item)
        let (rawMeta, usesExplicitCat1) = stateLock.withLock {
            (_labItemsByID[item.id], _cameraUsesExplicitThumbCategory1)
        }
        if (rawMeta?.fileSize == 0 && (rawMeta?.rawSize ?? 0) == 0) || (rawMeta?.thumbnailCategory ?? 1) < 0 {
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }

        let category: Int
        if let tc = rawMeta?.thumbnailCategory, tc > 1 {
            category = tc
        } else if rawMeta?.thumbnailCategory == 0 && usesExplicitCat1 {
            category = 0
        } else {
            category = 1
        }
        let quarantineKey = "\(category):\(imageID)"
        let alreadyQuarantined = stateLock.withLock { _quarantinedThumbnailKeys.contains(quarantineKey) }
        if alreadyQuarantined {
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }
        let burstID = rawMeta?.effectiveBurstID

        let effectivePriority = try await thumbPool.acquire(priority: priority, key: "lab-tn-\(item.id)")
        defer { thumbPool.release() }
        demandController.beginActivity(priority: effectivePriority)
        defer { demandController.endActivity(priority: effectivePriority) }
        do {
            return try await httpsClient.fetchThumbnail(imageID: imageID, category: category, burstID: burstID)
        } catch let err as LumixLabHTTPError where err.isTimeout {
            _ = stateLock.withLock { _quarantinedThumbnailKeys.insert(quarantineKey) }
            DebugLogger.shared.warn(
                "LabWiFi",
                "缩略图请求超时，已隔离该项避免阻塞相机: id=\(imageID) file=\(item.primaryFilename) type=\(rawMeta?.type ?? -1) size=\(rawMeta?.fileSize ?? -1) rawSize=\(rawMeta?.rawSize ?? -1) thumbCat=\(rawMeta?.thumbnailCategory ?? -1) burstCount=\(rawMeta?.burstCount ?? -1) burstType=\(rawMeta?.burstType ?? -1) burstId=\(rawMeta?.burstID ?? "nil")"
            )
            throw err
        }
    }

    public func loadPreviewData(for item: CameraPhotoItem) async throws -> Data {
        try await loadPreviewData(for: item, priority: .activePreview)
    }

    private func loadPreviewData(for item: CameraPhotoItem, priority: CameraWorkPriority) async throws -> Data {
        let imageID = resolveImageID(for: item)
        let rawMeta = stateLock.withLock { _labItemsByID[item.id] }
        let burstID = rawMeta?.effectiveBurstID
        let key0 = "0:\(imageID)"
        let key1 = "1:\(imageID)"
        let (q0, q1) = stateLock.withLock {
            (_quarantinedThumbnailKeys.contains(key0), _quarantinedThumbnailKeys.contains(key1))
        }
        if q0 && q1 {
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }

        let effectivePriority = try await previewPool.acquire(priority: priority, key: "lab-pv-\(item.id)")
        defer { previewPool.release() }
        demandController.beginActivity(priority: effectivePriority)
        defer { demandController.endActivity(priority: effectivePriority) }

        if !q0 {
            do {
                // Category 0 = high-resolution preview JPEG
                return try await httpsClient.fetchThumbnail(imageID: imageID, category: 0, burstID: burstID)
            } catch is CancellationError {
                throw CancellationError()
            } catch let err as LumixLabHTTPError where err.isLinkFailure {
                throw err
            } catch let err as LumixLabHTTPError where err.isTimeout {
                _ = stateLock.withLock { _quarantinedThumbnailKeys.insert(key0) }
                DebugLogger.shared.warn("LabWiFi", "预览图(cat=0)超时已隔离: id=\(imageID) file=\(item.primaryFilename)")
                throw err
            } catch {
                // Fall through to category 1 if not quarantined
            }
        }
        guard !q1 else {
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }
        do {
            return try await httpsClient.fetchThumbnail(imageID: imageID, category: 1, burstID: burstID)
        } catch let err as LumixLabHTTPError where err.isTimeout {
            _ = stateLock.withLock { _quarantinedThumbnailKeys.insert(key1) }
            DebugLogger.shared.warn("LabWiFi", "预览回退缩略图(cat=1)超时已隔离: id=\(imageID) file=\(item.primaryFilename)")
            throw err
        }
    }

    public func loadThumbnailImage(for item: CameraPhotoItem, highPriority: Bool) async throws -> UIImage {
        let priority: CameraWorkPriority = highPriority ? .visibleThumbnail : .thumbnailPrefetch
        let coalescerKey = "lab-tn-\(item.id)"
        return try await thumbCoalescer.load(
            key: coalescerKey,
            priority: priority,
            onPromote: { [weak self] boosted in
                self?.thumbPool.promote(key: coalescerKey, to: boosted)
            }
        ) { [weak self] in
            guard let self else { throw CameraSourceError.cancelled }
            let data = try await self.loadThumbnailData(for: item, highPriority: highPriority)
            let fallbackOrient = self.stateLock.withLock { self._labItemsByID[item.id]?.orientation }
            let img = await Task.detached(priority: highPriority ? .userInitiated : .utility) {
                guard let decoded = ImageThumbnailCache.decodeImage(
                    from: data,
                    maxPixelSize: ThumbnailTier.listMaxPixelSize,
                    fallbackEXIFOrientation: fallbackOrient
                ) else {
                    return nil as UIImage?
                }
                return Self.trimLetterboxIfNeeded(decoded)
            }.value
            guard let img else { throw CameraSourceError.resourceUnavailable(item.primaryFilename) }
            return img
        }
    }

    public func loadPreviewImage(for item: CameraPhotoItem, priority: CameraWorkPriority) async throws -> UIImage {
        let coalescerKey = "lab-pv-\(item.id)"
        return try await previewCoalescer.load(
            key: coalescerKey,
            priority: priority,
            onPromote: { [weak self] boosted in
                self?.previewPool.promote(key: coalescerKey, to: boosted)
            }
        ) { [weak self] in
            guard let self else { throw CameraSourceError.cancelled }
            let data = try await self.loadPreviewData(for: item, priority: priority)
            let img = await Task.detached(priority: priority >= .activePreview ? .userInitiated : .utility) {
                ImageThumbnailCache.decodeImage(
                    from: data,
                    maxPixelSize: ThumbnailTier.previewMaxPixelSize,
                    bakeOrientation: false
                )
            }.value
            guard let img else { throw CameraSourceError.resourceUnavailable(item.primaryFilename) }
            return img
        }
    }

    public func setPreviewPriorityActive(_ active: Bool) {
        let tokenToEnd: UUID? = stateLock.withLock {
            if active {
                if _legacyPreviewToken == nil {
                    _legacyPreviewToken = demandController.beginDemand(.preview)
                }
                return nil
            } else {
                let t = _legacyPreviewToken
                _legacyPreviewToken = nil
                return t
            }
        }
        if let tokenToEnd {
            demandController.endDemand(tokenToEnd)
        }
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

    public func downloadOriginalFiles(
        for item: CameraPhotoItem,
        preference: ImportFormatPreference,
        onBytesProgress: (@Sendable (Int64) -> Void)?
    ) async throws -> DownloadedPhotoFiles {
        guard httpsClient.isAuthenticated else {
            throw CameraSourceError.notConnected
        }

        let imageID = resolveImageID(for: item)
        let rawMeta = stateLock.withLock { _labItemsByID[item.id] }
        let kind = rawMeta?.mediaType ?? inferMediaType(from: item)

        try await transferPool.acquire(priority: .activeTransfer, key: "lab-dl-\(item.id)")
        defer { transferPool.release() }
        demandController.beginActivity(priority: .activeTransfer)
        defer { demandController.endActivity(priority: .activeTransfer) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LumixFastLabDownloads", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        var jpgURL: URL?
        var jpgName: String?
        var rawURL: URL?
        var rawName: String?
        var videoURL: URL?
        var videoName: String?

        let wantJPG: Bool
        let wantRAW: Bool
        switch preference {
        case .originalAll:
            wantJPG = item.jpgResource != nil
            wantRAW = item.rawResource != nil
        case .jpgOnly:
            wantJPG = item.jpgResource != nil
            wantRAW = (item.jpgResource == nil) && (item.rawResource != nil)
        case .rawOnly:
            wantRAW = item.rawResource != nil
            wantJPG = (item.rawResource == nil) && (item.jpgResource != nil)
        }

        do {
            if wantJPG, let res = item.jpgResource {
                let targetType: LumixLabMediaType = (kind == .heif || kind == .rawPlusHEIF) ? .heif : .jpeg
                let dest = tempDir.appendingPathComponent(res.filename)
                let expected = res.fileSize > 0 ? res.fileSize : nil
                _ = try await httpsClient.downloadImageToFile(
                    imageID: imageID,
                    mediaType: targetType,
                    imageSize: .original,
                    burstID: rawMeta?.effectiveBurstID,
                    expectedSize: expected,
                    destination: dest,
                    onBytesProgress: onBytesProgress
                )
                jpgURL = dest
                jpgName = res.filename
            }

            if wantRAW, let res = item.rawResource {
                let dest = tempDir.appendingPathComponent(res.filename)
                let expected = res.fileSize > 0 ? res.fileSize : nil
                _ = try await httpsClient.downloadImageToFile(
                    imageID: imageID,
                    mediaType: .raw,
                    imageSize: .original,
                    burstID: rawMeta?.effectiveBurstID,
                    expectedSize: expected,
                    destination: dest,
                    onBytesProgress: onBytesProgress
                )
                rawURL = dest
                rawName = res.filename
            }

            if jpgURL == nil && rawURL == nil, let res = item.videoResource {
                let targetType: LumixLabMediaType = (kind == .mp4) ? .mp4 : .mov
                let dest = tempDir.appendingPathComponent(res.filename)
                let expected = res.fileSize > 0 ? res.fileSize : nil
                _ = try await httpsClient.downloadImageToFile(
                    imageID: imageID,
                    mediaType: targetType,
                    imageSize: .original,
                    burstID: rawMeta?.effectiveBurstID,
                    expectedSize: expected,
                    destination: dest,
                    onBytesProgress: onBytesProgress
                )
                videoURL = dest
                videoName = res.filename
            }
        } catch {
            try? FileManager.default.removeItem(at: tempDir)
            throw error
        }

        guard jpgURL != nil || rawURL != nil || videoURL != nil else {
            try? FileManager.default.removeItem(at: tempDir)
            throw CameraSourceError.resourceUnavailable(item.primaryFilename)
        }

        return DownloadedPhotoFiles(
            item: item,
            jpgFileURL: jpgURL,
            jpgOriginalFilename: jpgName,
            rawFileURL: rawURL,
            rawOriginalFilename: rawName,
            videoFileURL: videoURL,
            videoOriginalFilename: videoName,
            areTemporaryFiles: true
        )
    }

    // MARK: - BLE Callback Wiring

    @MainActor
    private func wireBLECallbacks() {
        bleManager.onStateChanged = { [weak self] bleState in
            guard let self else { return }
            let isConnectedWiFi = self.stateLock.withLock { self._state.isConnected || self._isConnectingWiFi }
            // Do not stomp active Wi-Fi workflow UI when BLE merely refreshes telemetry or flickers.
            if isConnectedWiFi {
                if case .ready(let tel) = bleState {
                    self.updateConnectedSlotFlags(from: tel)
                }
                return
            }

            switch bleState {
            case .bluetoothUnavailable(let reason):
                self.updateWorkflow(.bluetoothUnavailable(reason: reason))
                self.updateState(.disconnected(reason: reason))
            case .idle:
                self.updateWorkflow(.unpaired)
                self.updateState(.disconnected(reason: L10n.tr("source.lab.scan_to_pair")))
            case .scanning:
                self.updateWorkflow(.scanning(discovered: self.bleManager.discoveredCameras))
                self.updateState(.discovering)
            case .waitingForCamera(let name):
                self.updateWorkflow(.waitingForPairedCamera(cameraName: name))
                self.updateState(.disconnected(reason: L10n.tr("source.lab.waiting_online", name)))
            case .connecting(let name, let isFirst):
                self.updateWorkflow(.bleConnecting(cameraName: name, isFirstPairing: isFirst))
                self.updateState(.connecting(detail: L10n.tr("source.lab.connecting_ble", name)))
            case .handshaking(let name, let isFirst):
                self.updateWorkflow(.bleHandshaking(cameraName: name, isFirstPairing: isFirst))
                if isFirst {
                    self.updateState(.awaitingCameraApproval(prompt: L10n.tr("source.lab.approve_pairing_on_camera", name)))
                } else {
                    self.updateState(.connecting(detail: L10n.tr("source.lab.handshaking_ble", name)))
                }
            case .ready(let telemetry):
                let hasOnce = self.bleManager.pairedCamera?.hasConnectedWiFiOnce ?? false
                self.updateWorkflow(.bleReady(telemetry: telemetry, hasConnectedWiFiOnce: hasOnce))
                self.updateState(.disconnected(reason: L10n.tr("source.lab.ble_ready_prompt", telemetry.displayName)))
            }
        }

        bleManager.onDiscoveredCamerasChanged = { [weak self] cameras in
            guard let self else { return }
            if case .scanning = self.bleManager.bleState {
                self.updateWorkflow(.scanning(discovered: cameras))
            }
        }

        bleManager.onTelemetryUpdated = { [weak self] telemetry in
            guard let self else { return }
            let isWiFiLive = self.stateLock.withLock { self._state.isConnected || self._isConnectingWiFi }
            if isWiFiLive {
                self.updateConnectedSlotFlags(from: telemetry)
            } else if case .ready = self.bleManager.bleState {
                let hasOnce = self.bleManager.pairedCamera?.hasConnectedWiFiOnce ?? false
                self.updateWorkflow(.bleReady(telemetry: telemetry, hasConnectedWiFiOnce: hasOnce))
            }
        }
    }

    private func installForegroundObserver() {
        _fgObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .awaitingHotspotJoin = self.currentWorkflowState {
                    DebugLogger.shared.info("LabWiFi", "App 回到前台，立即检测相机热点是否已连通")
                    self.probeHotspotNow()
                }
            }
        }
    }

    // MARK: - Dual-Track Hotspot Joining & Gateway Probing

    private func trySystemAutoJoinHotspot(credentials: LumixLabWiFiCredentials) async -> Bool {
        let config = NEHotspotConfiguration(
            ssid: credentials.ssid,
            passphrase: credentials.password,
            isWEP: false
        )
        config.joinOnce = true

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                NEHotspotConfigurationManager.shared.apply(config) { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }
            stateLock.withLock { _appliedHotspotSSID = credentials.ssid }
            DebugLogger.shared.info("Hotspot", "系统 NEHotspotConfiguration 自动加入热点成功: \(credentials.ssid)")
            return true
        } catch {
            let nsErr = error as NSError
            DebugLogger.shared.warn(
                "Hotspot",
                "系统自动加热点不可用，切换为自动监测+引导流程 (domain=\(nsErr.domain) code=\(nsErr.code): \(nsErr.localizedDescription))"
            )
            return false
        }
    }

    private func waitForManualOrAutoHotspotJoin(credentials: LumixLabWiFiCredentials) async throws {
        stopHotspotMonitoring()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                stateLock.withLock {
                    _pendingJoinContinuation = continuation
                    _isFinishingHotspotJoin = false
                }

                // 1. Observe network path changes so switching Wi-Fi triggers an instant probe
                let monitor = NWPathMonitor()
                monitor.pathUpdateHandler = { [weak self] path in
                    guard path.status == .satisfied, let self else { return }
                    Task { [weak self] in
                        guard let self else { return }
                        if let host = await self.detectCameraHost(
                            expectedFingerprint: credentials.certificateFingerprint,
                            attempts: 1,
                            perAttemptTimeout: 1.5
                        ) {
                            await self.finishHotspotJoin(host: host, credentials: credentials)
                        }
                    }
                }
                monitor.start(queue: pathMonitorQueue)
                stateLock.withLock { _pathMonitor = monitor }

                // 2. Periodic TLS-verified :443 probe (handles iOS Auto-Join outdoors & Control Center indoors,
                //    while safely ignoring home routers / corporate gateways whose TLS certificate differs!)
                let task = Task<Void, Never> { [weak self] in
                    guard let self else { return }
                    let deadline = Date().addingTimeInterval(180)
                    while !Task.isCancelled && Date() < deadline {
                        if let host = await self.detectCameraHost(
                            expectedFingerprint: credentials.certificateFingerprint,
                            attempts: 1,
                            perAttemptTimeout: 1.5
                        ) {
                            await self.finishHotspotJoin(host: host, credentials: credentials)
                            return
                        }
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                    }
                    if !Task.isCancelled {
                        self.resolvePendingJoin(with: .failure(CameraSourceError.protocolError(L10n.tr("source.lab.hotspot_join_timeout"))))
                    }
                }
                stateLock.withLock { _hotspotMonitorTask = task }
            }
        } onCancel: {
            self.stopHotspotMonitoring()
            self.resolvePendingJoin(with: .failure(CancellationError()))
        }
    }

    private func finishHotspotJoin(host: String, credentials: LumixLabWiFiCredentials) async {
        // Atomic single-winner claim so concurrent NWPathMonitor / timer / foreground probes never race /auth.
        let claimed = stateLock.withLock { () -> Bool in
            guard _pendingJoinContinuation != nil, !_isFinishingHotspotJoin else { return false }
            _isFinishingHotspotJoin = true
            return true
        }
        guard claimed else { return }
        defer { stateLock.withLock { _isFinishingHotspotJoin = false } }
        stopHotspotMonitoring()

        do {
            try await authenticateAndComplete(host: host, credentials: credentials)
            resolvePendingJoin(with: .success(()))
        } catch {
            resolvePendingJoin(with: .failure(error))
        }
    }

    private func authenticateAndComplete(host: String, credentials: LumixLabWiFiCredentials) async throws {
        updateWorkflow(.authenticatingHTTPS(host: host, ssid: credentials.ssid))
        updateState(.connecting(detail: L10n.tr("source.lab.verifying_cert", credentials.ssid)))

        try httpsClient.configure(host: host, pinnedFingerprint: credentials.certificateFingerprint)
        let friendlyName = await MainActor.run { LumixLabConstants.clientFriendlyName }
        _ = try await httpsClient.authenticate(
            appInfo: LumixLabConstants.appInfoText,
            uuid: clientUUID,
            friendlyName: friendlyName
        )

        let telemetry = await MainActor.run { () -> LumixLabCameraTelemetry in
            bleManager.markWiFiConnectedOnce(ssid: credentials.ssid)
            return bleManager.telemetry ?? LumixLabCameraTelemetry(displayName: credentials.ssid)
        }

        let initialSlot: SDSlot = telemetry.sd1Inserted ? .sd1 : (telemetry.sd2Inserted ? .sd2 : .sd1)
        let status = CameraDeviceStatus(
            linkType: .wifi,
            modelName: telemetry.modelName ?? telemetry.displayName,
            friendlyName: telemetry.displayName,
            firmwareVersion: telemetry.firmwareVersion,
            batteryText: nil,
            currentSlot: initialSlot,
            sd1Inserted: telemetry.sd1Inserted,
            sd2Inserted: telemetry.sd2Inserted,
            totalContentCount: nil,
            endpointDescription: L10n.tr("source.lab.endpoint_desc", host)
        )

        stateLock.withLock {
            _activeHost = host
            _currentSlot = initialSlot
            _confirmedRemoteSlot = nil
            _latestDeviceStatus = status
        }

        startConnectedLinkMonitor()
        updateWorkflow(.connected(status))
        updateState(.connected(status))
        DebugLogger.shared.info("LabWiFi", "LUMIX Lab 蓝牙+Wi-Fi 全链路建连成功 (\(status.friendlyName) @ \(host))")
    }

    private func startConnectedLinkMonitor() {
        stateLock.withLock {
            _pathMonitor?.cancel()
            _pathMonitor = nil
        }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status != .satisfied, let self else { return }
            let connected = self.stateLock.withLock { self._state.isConnected }
            guard connected else { return }
            DebugLogger.shared.warn("LabWiFi", "系统网络路径已断开，相机 Wi-Fi 连接中断")
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.httpsClient.reset()
                self.cancelCatalogStream()
                self.stateLock.withLock { self._confirmedRemoteSlot = nil }
                if let telemetry = self.bleManager.telemetry, self.bleManager.isReady {
                    let hasOnce = self.bleManager.pairedCamera?.hasConnectedWiFiOnce ?? false
                    self.updateWorkflow(.bleReady(telemetry: telemetry, hasConnectedWiFiOnce: hasOnce))
                }
                self.updateState(.disconnected(reason: L10n.tr("source.lab.wifi_lost")))
            }
        }
        monitor.start(queue: pathMonitorQueue)
        stateLock.withLock { _pathMonitor = monitor }
    }

    private func cancelWiFiSetupInternal(releaseAP: Bool) {
        stopHotspotMonitoring()
        resolvePendingJoin(with: .failure(CancellationError()))
        if releaseAP {
            Task { @MainActor [weak self] in
                self?.bleManager.releaseCameraWiFiAP()
            }
        }
    }

    private func stopHotspotMonitoring() {
        let (task, monitor) = stateLock.withLock { () -> (Task<Void, Never>?, NWPathMonitor?) in
            let t = _hotspotMonitorTask
            _hotspotMonitorTask = nil
            let m = _pathMonitor
            _pathMonitor = nil
            return (t, m)
        }
        task?.cancel()
        monitor?.cancel()
    }

    private func resolvePendingJoin(with result: Result<Void, Error>) {
        let cont = stateLock.withLock { () -> CheckedContinuation<Void, Error>? in
            let c = _pendingJoinContinuation
            _pendingJoinContinuation = nil
            return c
        }
        guard let cont else { return }
        switch result {
        case .success:
            cont.resume()
        case .failure(let error):
            cont.resume(throwing: error)
        }
    }

    // MARK: - Background Catalog Streaming

    private func streamRemainingPages(
        initialCursor: Int,
        totalCount: Int,
        seedItems: [CameraPhotoItem],
        seedMap: [String: LumixLabGalleryItem],
        initialLoggedSpecialCount: Int,
        catalogGeneration: UInt64
    ) async {
        defer {
            catalogPhaseGate.open(ifGeneration: catalogGeneration)
        }

        var cursor = initialCursor
        var items = seedItems
        var map = seedMap
        var loggedSpecialCount = initialLoggedSpecialCount
        let defaultPageSize = 24
        var currentStepSize = defaultPageSize
        var consecutiveFailures = 0
        var skippedSlices = 0
        var lastEmitUptime = ProcessInfo.processInfo.systemUptime
        var hasPendingEmit = false

        while cursor > 0 && !Task.isCancelled {
            while !Task.isCancelled && (demandController.isDemandActive(.transfer) || demandController.isDemandActive(.preview)) {
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
            if Task.isCancelled { return }

            let start = max(0, cursor - currentStepSize)
            let limit = cursor - start
            guard limit > 0 else { break }

            do {
                let page = try await httpsClient.fetchGalleryInfo(startIndex: start, limit: limit, highPriority: true)
                try Task.checkCancellation()
                cursor = start
                consecutiveFailures = 0
                currentStepSize = defaultPageSize

                let sorted = Self.sortedNewestFirst(page)
                let newlyAdded = ingestGalleryItems(sorted, into: &map, loggedSpecialCount: &loggedSpecialCount)
                if !newlyAdded.isEmpty {
                    items.append(contentsOf: newlyAdded)
                    hasPendingEmit = true
                    let snapshot = items
                    let mapSnapshot = map
                    stateLock.withLock {
                        _cachedCatalogItems = snapshot
                        _labItemsByID = mapSnapshot
                    }
                }

                let now = ProcessInfo.processInfo.systemUptime
                if hasPendingEmit && (cursor == 0 || now - lastEmitUptime >= 0.09) {
                    hasPendingEmit = false
                    lastEmitUptime = now
                    let snapshot = items
                    onItemsUpdated?(snapshot)
                    onLoadingProgress?(
                        CatalogLoadingProgress(isLoading: cursor > 0, loadedCount: snapshot.count, totalCount: totalCount, message: nil)
                    )
                }
            } catch is CancellationError {
                return
            } catch let err as LumixLabHTTPError where !err.isLinkFailure {
                if err.isTransientCameraBusyOrTransport && consecutiveFailures < 3 {
                    consecutiveFailures += 1
                    DebugLogger.shared.warn("LabWiFi", "后台分页繁忙，等待重试 (\(consecutiveFailures)/3): \(err.localizedDescription)")
                    try? await Task.sleep(nanoseconds: UInt64(consecutiveFailures) * 700_000_000)
                    continue
                } else if !err.isTransientCameraBusyOrTransport && currentStepSize > 6 {
                    currentStepSize = 6
                    continue
                } else if !err.isTransientCameraBusyOrTransport && skippedSlices < 3 {
                    skippedSlices += 1
                    consecutiveFailures = 0
                    currentStepSize = defaultPageSize
                    DebugLogger.shared.warn("LabWiFi", "跳过异常目录片段 [\(start)..<\(cursor)]: \(err.localizedDescription)")
                    cursor = start
                    continue
                } else {
                    DebugLogger.shared.warn("LabWiFi", "后台分页加载中断: \(err.localizedDescription)")
                    break
                }
            } catch {
                DebugLogger.shared.warn("LabWiFi", "后台分页加载中断: \(error.localizedDescription)")
                break
            }
        }
        guard !Task.isCancelled else { return }
        if hasPendingEmit {
            let snapshot = items
            onItemsUpdated?(snapshot)
        }
        if cursor == 0 {
            DebugLogger.shared.info("LabWiFi", "后台完整目录加载完毕，共 \(items.count) 项")
        }
        onLoadingProgress?(.idle)
    }

    private func cancelCatalogStream() {
        let task = stateLock.withLock { () -> Task<Void, Never>? in
            let t = _catalogStreamTask
            _catalogStreamTask = nil
            return t
        }
        task?.cancel()
    }

    private func clearCatalogCache() {
        catalogPhaseGate.openAll()
        stateLock.withLock {
            _confirmedRemoteSlot = nil
            _cachedCatalogItems = []
            _labItemsByID = [:]
            _quarantinedThumbnailKeys.removeAll()
            _cameraUsesExplicitThumbCategory1 = false
            _latestDeviceStatus = nil
        }
    }

    // MARK: - TLS-Verified Camera HTTPS (:443) Probing

    private final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func trySet() -> Bool {
            lock.withLock {
                if done { return false }
                done = true
                return true
            }
        }
    }

    private func detectCameraHost(
        expectedFingerprint: Data,
        attempts: Int,
        perAttemptTimeout: TimeInterval
    ) async -> String? {
        var candidates = [LumixLabConstants.defaultHotspotHost]
        for host in Self.en0GatewayCandidates() where !candidates.contains(host) {
            candidates.append(host)
        }
        for attempt in 0..<attempts {
            if Task.isCancelled { return nil }
            for candidate in candidates {
                if Task.isCancelled { return nil }
                if await Self.canReachCameraHTTPS(
                    host: candidate,
                    expectedFingerprint: expectedFingerprint,
                    timeout: perAttemptTimeout
                ) {
                    return candidate
                }
            }
            if attempt + 1 < attempts {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        return nil
    }

    /// Probes TCP + TLS on `:443` and verifies that the peer's leaf certificate SHA-256 matches
    /// the fingerprint read from the camera over BLE (`CER_FINGER_PRINT`).
    /// This guarantees that home routers or VPN gateways listening on `:443` (e.g. `192.168.1.1`)
    /// are silently ignored while waiting for the user to join the camera hotspot.
    private static func canReachCameraHTTPS(
        host: String,
        expectedFingerprint: Data,
        timeout: TimeInterval
    ) async -> Bool {
        guard expectedFingerprint.count == 32,
              let port = NWEndpoint.Port(rawValue: 443) else {
            return false
        }

        let queue = DispatchQueue(label: "com.lumixfast.lab.probe")
        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(
            tlsOptions.securityProtocolOptions,
            { _, secTrust, completion in
                let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
                guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                      let leaf = chain.first else {
                    completion(false)
                    return
                }
                let der = SecCertificateCopyData(leaf) as Data
                let digest = Data(SHA256.hash(data: der))
                completion(digest == expectedFingerprint)
            },
            queue
        )

        let params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        params.prohibitedInterfaceTypes = [.cellular]
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: params)
        let once = OnceFlag()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if once.trySet() {
                            connection.cancel()
                            continuation.resume(returning: true)
                        }
                    case .failed, .cancelled:
                        if once.trySet() {
                            connection.cancel()
                            continuation.resume(returning: false)
                        }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) {
                    if once.trySet() {
                        connection.cancel()
                        continuation.resume(returning: false)
                    }
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    private static func en0GatewayCandidates() -> [String] {
        var addresses: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return addresses }
        defer { freeifaddrs(first) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let iface = current.pointee
            let name = String(cString: iface.ifa_name)
            if name == "en0", let addr = iface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: hostBuf)
                    let parts = ip.split(separator: ".")
                    if parts.count == 4 {
                        let gw = "\(parts[0]).\(parts[1]).\(parts[2]).1"
                        if !addresses.contains(gw) {
                            addresses.append(gw)
                        }
                    }
                }
            }
            ptr = iface.ifa_next
        }
        return addresses
    }

    // MARK: - Helpers

    private func resolveImageID(for item: CameraPhotoItem) -> String {
        if let raw = stateLock.withLock({ _labItemsByID[item.id]?.imageID }) {
            return raw
        }
        if item.id.hasPrefix("lab:") {
            return String(item.id.dropFirst(4))
        }
        return item.thumbnailResource?.itemIdentifier ?? item.id
    }

    private func inferMediaType(from item: CameraPhotoItem) -> LumixLabMediaType {
        switch item.format {
        case .raw: return .raw
        case .jpg: return .jpeg
        case .rawPlusJpg: return .rawPlusJPEG
        case .video:
            return item.primaryFilename.uppercased().hasSuffix(".MP4") ? .mp4 : .mov
        }
    }

    private func updateDeviceTotalCount(_ total: Int) {
        let updated = stateLock.withLock { () -> CameraDeviceStatus? in
            guard let prev = _latestDeviceStatus else { return nil }
            let next = CameraDeviceStatus(
                linkType: prev.linkType,
                modelName: prev.modelName,
                friendlyName: prev.friendlyName,
                firmwareVersion: prev.firmwareVersion,
                batteryText: prev.batteryText,
                currentSlot: prev.currentSlot,
                sd1Inserted: prev.sd1Inserted,
                sd2Inserted: prev.sd2Inserted,
                totalContentCount: total,
                endpointDescription: prev.endpointDescription
            )
            _latestDeviceStatus = next
            return next
        }
        if let updated {
            updateState(.connected(updated))
        }
    }

    private func updateConnectedSlotFlags(from telemetry: LumixLabCameraTelemetry) {
        let updated = stateLock.withLock { () -> CameraDeviceStatus? in
            guard let prev = _latestDeviceStatus else { return nil }
            let next = CameraDeviceStatus(
                linkType: prev.linkType,
                modelName: telemetry.modelName ?? prev.modelName,
                friendlyName: telemetry.displayName,
                firmwareVersion: telemetry.firmwareVersion ?? prev.firmwareVersion,
                batteryText: prev.batteryText,
                currentSlot: prev.currentSlot,
                sd1Inserted: telemetry.sd1Inserted,
                sd2Inserted: telemetry.sd2Inserted,
                totalContentCount: prev.totalContentCount,
                endpointDescription: prev.endpointDescription
            )
            _latestDeviceStatus = next
            return next
        }
        if let updated, stateLock.withLock({ _state.isConnected }) {
            updateState(.connected(updated))
        }
    }

    private func updateState(_ next: CameraConnectionState) {
        stateLock.withLock { _state = next }
        onStateChange?(next)
    }

    private func updateWorkflow(_ next: LumixLabWorkflowState) {
        stateLock.withLock { _workflowState = next }
        onWorkflowStateChange?(next)
    }

    private func recoveryHint(for error: Error) -> String {
        if let bleErr = error as? LumixLabBLEError {
            switch bleErr {
            case .actionModeRejected, .apActivationTimedOut:
                return L10n.tr("source.lab.hint.shooting_standby")
            case .missingService:
                return L10n.tr("source.lab.hint.legacy_camera")
            default:
                return L10n.tr("source.lab.hint.camera_on_no_official_app")
            }
        }
        if let httpErr = error as? LumixLabHTTPError {
            switch httpErr {
            case .transport, .timedOut:
                return L10n.tr("source.lab.hint.disable_vpn")
            case .certificateMismatch:
                return L10n.tr("source.lab.hint.refresh_tls")
            default:
                return L10n.tr("source.lab.hint.check_hotspot_proxy")
            }
        }
        return L10n.tr("source.lab.hint.default")
    }

    private static func sortedNewestFirst(_ items: [LumixLabGalleryItem]) -> [LumixLabGalleryItem] {
        items.reversed()
    }

    /// Trims baked 4:3 black letterbox bars that Panasonic `media/gallery/thumbnail` adds around 3:2 / 16:9 photos.
    private static func trimLetterboxIfNeeded(_ image: UIImage) -> UIImage {
        guard let cg = image.cgImage else { return image }
        let width = cg.width
        let height = cg.height
        guard width >= 24, height >= 24 else { return image }

        let bpp = 4
        let bpr = width * bpp
        var pixels = [UInt8](repeating: 0, count: height * bpr)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &pixels,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: bpr,
                  space: cs,
                  bitmapInfo: bitmapInfo
              ) else {
            return image
        }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))

        func isDarkRow(_ y: Int) -> Bool {
            let start = y * bpr
            var nonDark = 0
            let limit = max(1, width / 50)
            for x in 0..<width {
                let off = start + x * bpp
                if max(pixels[off], pixels[off + 1], pixels[off + 2]) > 24 {
                    nonDark += 1
                    if nonDark > limit { return false }
                }
            }
            return true
        }

        func isDarkCol(_ x: Int) -> Bool {
            var nonDark = 0
            let limit = max(1, height / 50)
            for y in 0..<height {
                let off = y * bpr + x * bpp
                if max(pixels[off], pixels[off + 1], pixels[off + 2]) > 24 {
                    nonDark += 1
                    if nonDark > limit { return false }
                }
            }
            return true
        }

        let minBar = max(2, min(width, height) / 60)
        let maxV = height * 25 / 100
        var top = 0
        while top < maxV && isDarkRow(top) { top += 1 }
        var bottom = 0
        while bottom < maxV && isDarkRow(height - 1 - bottom) { bottom += 1 }
        let cropTop = (top >= minBar && bottom >= minBar && top < maxV && bottom < maxV && (height - top - bottom) >= height / 2) ? top : 0
        let cropBottom = (cropTop > 0) ? bottom : 0

        let maxH = width * 25 / 100
        var left = 0
        while left < maxH && isDarkCol(left) { left += 1 }
        var right = 0
        while right < maxH && isDarkCol(width - 1 - right) { right += 1 }
        let cropLeft = (left >= minBar && right >= minBar && left < maxH && right < maxH && (width - left - right) >= width / 2) ? left : 0
        let cropRight = (cropLeft > 0) ? right : 0

        guard cropTop > 0 || cropBottom > 0 || cropLeft > 0 || cropRight > 0 else {
            return image
        }
        let rect = CGRect(
            x: cropLeft,
            y: cropTop,
            width: width - cropLeft - cropRight,
            height: height - cropTop - cropBottom
        )
        guard let cropped = cg.cropping(to: rect) else { return image }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: image.imageOrientation)
    }
}
