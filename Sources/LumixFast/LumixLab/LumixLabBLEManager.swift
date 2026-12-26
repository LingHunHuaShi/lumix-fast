@preconcurrency import CoreBluetooth
import Foundation

public enum LumixLabBLEError: LocalizedError, Sendable {
    case bluetoothUnavailable(String)
    case notReady
    case missingService
    case missingCharacteristic(String)
    case handshakeFailed(String)
    case requestTimedOut(String)
    case actionModeRejected
    case apActivationTimedOut
    case disconnected

    public var errorDescription: String? {
        switch self {
        case .bluetoothUnavailable(let reason):
            return reason
        case .notReady:
            return L10n.tr("error.ble.not_ready")
        case .missingService:
            return L10n.tr("error.ble.missing_service")
        case .missingCharacteristic(let name):
            return L10n.tr("error.ble.missing_characteristic", name)
        case .handshakeFailed(let detail):
            return L10n.tr("error.ble.handshake_failed", detail)
        case .requestTimedOut(let detail):
            return L10n.tr("error.ble.timeout", detail)
        case .actionModeRejected:
            return L10n.tr("error.ble.action_mode_rejected")
        case .apActivationTimedOut:
            return L10n.tr("error.ble.ap_timeout")
        case .disconnected:
            return L10n.tr("error.ble.disconnected")
        }
    }
}

public enum LumixLabBLEState: Sendable, Equatable {
    case bluetoothUnavailable(String)
    case idle
    case scanning
    case waitingForCamera(String)
    case connecting(String, isFirstPairing: Bool)
    case handshaking(String, isFirstPairing: Bool)
    case ready(LumixLabCameraTelemetry)
}

/// Pure Swift 6 `CoreBluetooth` central manager speaking the Panasonic LUMIX Lab BLE protocol (`1FE71B85`).
///
/// Works cleanly under free Personal Team sideloading and LiveContainer (no SMP bonding, no special
/// entitlements required). Handles RPA address rotation via Panasonic's 4-byte manufacturer `addressToken`,
/// missing CCCDs on notify characteristics, and strict CoreBluetooth write-property selection.
@MainActor
public final class LumixLabBLEManager: NSObject {
    public var onStateChanged: ((LumixLabBLEState) -> Void)?
    public var onDiscoveredCamerasChanged: (([LumixLabDiscoveredCamera]) -> Void)?
    public var onAPStateNotification: ((UInt8) -> Void)?
    public var onActionModeResultNotification: ((UInt8) -> Void)?
    public var onTelemetryUpdated: ((LumixLabCameraTelemetry) -> Void)?
    public var onError: ((String) -> Void)?

    public private(set) var bleState: LumixLabBLEState = .idle
    public private(set) var discoveredCameras: [LumixLabDiscoveredCamera] = []
    public private(set) var pairedCamera: LumixLabPairedCamera?
    public private(set) var telemetry: LumixLabCameraTelemetry?
    public private(set) var lastAPState: UInt8?

    public var isReady: Bool {
        if case .ready = bleState { return true }
        return false
    }

    public var isBluetoothPoweredOn: Bool {
        central?.state == .poweredOn
    }

    // MARK: - Private CoreBluetooth & GATT Queue State

    private enum GATTRequestKind {
        case read(CBCharacteristic)
        case write(CBCharacteristic, Data, CBCharacteristicWriteType)
        case setNotify(CBCharacteristic, Bool)

        var label: String {
            switch self {
            case .read(let c): return "READ \(LumixLabBLEUUIDs.displayName(for: c.uuid))"
            case .write(let c, _, _): return "WRITE \(LumixLabBLEUUIDs.displayName(for: c.uuid))"
            case .setNotify(let c, _): return "NOTIFY \(LumixLabBLEUUIDs.displayName(for: c.uuid))"
            }
        }
    }

    private struct GATTRequest {
        let id: UInt64
        let kind: GATTRequestKind
        let timeout: TimeInterval
        let completion: (Result<Data?, Error>) -> Void
    }

    private let clientUUID: UUID
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var primaryService: CBService?
    private var characteristics: [CBUUID: CBCharacteristic] = [:]
    private var sessionXORKey: Data?

    private var discoveredPeripherals: [UUID: CBPeripheral] = [:]
    private var discoveredByID: [UUID: LumixLabDiscoveredCamera] = [:]
    private var loggedDiscoveryIDs: Set<UUID> = []

    private var wantsManualScan = false
    private var isStandbyScanActive = false
    private var isCurrentPairingFirstTime = false
    private var activeConnectName = L10n.tr("common.lumix_camera")

    private var nextRequestID: UInt64 = 0
    private var pendingRequests: [GATTRequest] = []
    private var activeRequest: GATTRequest?
    private var activeTimeoutTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var handshakeCompletedAt: Date?
    private var consecutiveQuickDisconnects: Int = 0
    private var awaitingReadyConfirmation = false
    private var readyConfirmTask: Task<Void, Never>?

    // Waiters for AP enable flow
    private var apWaitContinuation: CheckedContinuation<Void, Error>?
    private var apWaitTimeoutTask: Task<Void, Never>?
    private var apActionRejected = false

    public init(clientUUID: UUID = LumixLabStore.persistentClientUUID()) {
        self.clientUUID = clientUUID
        self.pairedCamera = LumixLabStore.loadPairedCamera()
        super.init()
    }

    // MARK: - Public Control API

    /// Initializes CoreBluetooth and automatically attempts to reconnect if a camera was previously paired.
    public func startIfNeeded() {
        ensureCentral()
        if let central, central.state == .poweredOn {
            if pairedCamera != nil, !isReady, !wantsManualScan {
                attemptReconnectToPairedCamera()
            } else if pairedCamera == nil, !wantsManualScan {
                setBLEState(.idle)
            }
        }
    }

    /// Starts scanning for nearby LUMIX cameras (both pairing-mode and normal advertisements).
    public func startManualScan() {
        ensureCentral()
        wantsManualScan = true
        stopStandbyScan()
        cancelReconnect()
        discoveredByID.removeAll()
        discoveredPeripherals.removeAll()
        loggedDiscoveryIDs.removeAll()
        publishDiscoveredCameras()

        guard let central else { return }
        guard central.state == .poweredOn else {
            updateUnavailableState(for: central.state)
            return
        }

        beginManualScan(central)
    }

    public func stopManualScan() {
        wantsManualScan = false
        if let central, central.state == .poweredOn, central.isScanning, !isStandbyScanActive {
            central.stopScan()
        }
        if case .scanning = bleState {
            if let paired = pairedCamera {
                setBLEState(.waitingForCamera(paired.displayName))
                attemptReconnectToPairedCamera()
            } else {
                setBLEState(.idle)
            }
        }
    }

    /// Selects a discovered camera from the scan list and starts the LUMIX Lab BLE pairing & handshake.
    public func pairWithDiscoveredCamera(id: UUID) {
        guard let discovered = discoveredByID[id],
              let targetPeripheral = discoveredPeripherals[id] else {
            return
        }

        wantsManualScan = false
        stopStandbyScan()
        cancelReconnect()
        if let central, central.state == .poweredOn, central.isScanning {
            central.stopScan()
        }

        isCurrentPairingFirstTime = true
        consecutiveQuickDisconnects = 0
        activeConnectName = discovered.name

        let newRecord = LumixLabPairedCamera(
            peripheralUUID: discovered.id,
            addressToken: discovered.addressToken,
            displayName: discovered.name,
            hasConnectedWiFiOnce: false
        )
        pairedCamera = newRecord
        LumixLabStore.savePairedCamera(newRecord)

        DebugLogger.shared.info(
            "BLE",
            "开始配对相机 \(discovered.name) (id=\(String(discovered.id.uuidString.prefix(8))) token=\(discovered.addressToken ?? "无") pairingMode=\(discovered.isPairingMode))"
        )

        connectToPeripheral(targetPeripheral, isFirstPairing: true)
    }

    /// Reconnects to the saved paired camera (e.g., when user taps retry or opens app).
    public func reconnectPairedCamera() {
        ensureCentral()
        wantsManualScan = false
        consecutiveQuickDisconnects = 0
        guard let paired = pairedCamera else {
            setBLEState(.idle)
            return
        }
        activeConnectName = paired.displayName
        attemptReconnectToPairedCamera()
    }

    /// Forgets the saved paired camera and disconnects BLE.
    public func unpairCamera() {
        wantsManualScan = false
        stopStandbyScan()
        cancelReconnect()
        cancelAPWaiter(with: LumixLabBLEError.disconnected)
        if let central, central.state == .poweredOn {
            if central.isScanning { central.stopScan() }
            if let peripheral {
                central.cancelPeripheralConnection(peripheral)
            }
        }
        resetPeripheralSession()
        peripheral = nil
        pairedCamera = nil
        LumixLabStore.savePairedCamera(nil)
        discoveredByID.removeAll()
        discoveredPeripherals.removeAll()
        publishDiscoveredCameras()
        setBLEState(.idle)
        DebugLogger.shared.info("BLE", "已解除当前蓝牙相机绑定")
    }

    /// Cancels an in-progress BLE pairing/handshake attempt without forgetting an already-paired camera.
    public func cancelActiveConnection() {
        wantsManualScan = false
        stopStandbyScan()
        cancelReconnect()
        cancelAPWaiter(with: CancellationError())
        if let central, central.state == .poweredOn, let peripheral, !isReady {
            central.cancelPeripheralConnection(peripheral)
        }
        resetPeripheralSession()
        if let paired = pairedCamera {
            setBLEState(.waitingForCamera(paired.displayName))
        } else {
            setBLEState(.idle)
        }
    }

    /// Marks the currently paired camera as having successfully connected over Wi-Fi at least once.
    public func markWiFiConnectedOnce(ssid: String?) {
        guard var paired = pairedCamera else { return }
        var changed = false
        if !paired.hasConnectedWiFiOnce {
            paired.hasConnectedWiFiOnce = true
            changed = true
        }
        if let ssid, !ssid.isEmpty, paired.lastSSID != ssid {
            paired.lastSSID = ssid
            changed = true
        }
        if changed {
            pairedCamera = paired
            LumixLabStore.savePairedCamera(paired)
        }
    }

    /// Reads the camera's hotspot SSID, XOR-encrypted Wi-Fi password, and TLS leaf certificate SHA-256 fingerprint.
    public func readWiFiCredentials() async throws -> LumixLabWiFiCredentials {
        guard isReady else { throw LumixLabBLEError.notReady }
        guard let key = sessionXORKey, key.count == 4 else {
            throw LumixLabBLEError.handshakeFailed(L10n.tr("error.ble.missing_xor_key"))
        }

        let ssidData = try await readValue(for: LumixLabBLEUUIDs.wifiSSID, timeout: 10)
        let ssid = Self.decodeUTF8String(ssidData)
        guard !ssid.isEmpty else {
            throw LumixLabBLEError.handshakeFailed(L10n.tr("error.ble.empty_ssid"))
        }

        let passwordData = try await readValue(for: LumixLabBLEUUIDs.wifiPassword, timeout: 10)
        let password = try LumixLabCodec.decodeWiFiPassword(passwordData, key: key)

        let fpData = try await readValue(for: LumixLabBLEUUIDs.certificateFingerprint, timeout: 10)
        let fpText = Self.decodeUTF8String(fpData)
        let fingerprint = try LumixLabCodec.parseCertificateFingerprint(fpText)

        DebugLogger.shared.info(
            "BLE",
            "已读取相机 Wi-Fi 凭据: SSID=\(ssid), 密码长度=\(password.count), TLS指纹=\(LumixLabCodec.hexString(fingerprint.prefix(6)))..."
        )
        return LumixLabWiFiCredentials(
            ssid: ssid,
            password: password,
            certificateFingerprint: fingerprint
        )
    }

    /// Triggers `ACTION_MODE = 0x01` over BLE to turn on the camera's internal Wi-Fi AP and waits for `AP_STATE = 0x01`.
    public func enableCameraWiFiAP(timeoutSeconds: TimeInterval = 12) async throws {
        guard isReady else { throw LumixLabBLEError.notReady }
        guard let actionChar = characteristics[LumixLabBLEUUIDs.actionMode] else {
            throw LumixLabBLEError.missingCharacteristic("ACTION_MODE")
        }

        cancelAPWaiter(with: CancellationError())
        apActionRejected = false

        // If camera already reports AP_STATE == 0x01, still write ACTION_MODE=0x01 to enter Lab AP workflow
        // (matching LUMIX Lab), while accepting either a fresh AP_STATE=0x01 notify or existing AP_STATE=0x01.
        let alreadyEnabled = (lastAPState == 0x01)
        let writeType = preferredWriteType(for: actionChar, preferWithResponse: false)
        DebugLogger.shared.info("BLE", "发送 ACTION_MODE=0x01 拉起机内 Wi-Fi 热点 (writeType=\(writeType == .withoutResponse ? "WNR" : "WR"))")
        try await writeValue(Data([0x01]), for: actionChar, writeType: writeType, timeout: 8)

        if alreadyEnabled {
            try await Task.sleep(nanoseconds: 500_000_000)
            if apActionRejected {
                throw LumixLabBLEError.actionModeRejected
            }
            DebugLogger.shared.info("BLE", "相机 AP_STATE 已为 0x01，继续连接流程")
            return
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if self.apActionRejected {
                continuation.resume(throwing: LumixLabBLEError.actionModeRejected)
                return
            }
            if self.lastAPState == 0x01 {
                continuation.resume()
                return
            }
            self.apWaitContinuation = continuation
            self.apWaitTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard let self, self.apWaitContinuation != nil else { return }
                DebugLogger.shared.warn("BLE", "等待 AP_STATE=0x01 超时 (\(Int(timeoutSeconds))s)")
                self.cancelAPWaiter(with: LumixLabBLEError.apActivationTimedOut)
            }
        }
    }

    /// Best-effort release of `ACTION_MODE` (`0x00`) when aborting Wi-Fi setup before HTTPS connected.
    public func releaseCameraWiFiAP() {
        cancelAPWaiter(with: CancellationError())
        guard isReady, let actionChar = characteristics[LumixLabBLEUUIDs.actionMode] else { return }
        let writeType = preferredWriteType(for: actionChar, preferWithResponse: false)
        enqueue(.write(actionChar, Data([0x00]), writeType), timeout: 5) { _ in }
        DebugLogger.shared.info("BLE", "已发送 ACTION_MODE=0x00 释放相机热点")
    }

    /// Switches camera Wi-Fi frequency band (2.4GHz / 5GHz) over BLE before activating AP.
    public func setWiFiFrequencyBand(_ band: LumixLabFrequencyBand) async throws {
        guard isReady else { throw LumixLabBLEError.notReady }
        guard let char = characteristics[LumixLabBLEUUIDs.setWiFiFrequencyBand] else {
            throw LumixLabBLEError.missingCharacteristic("SET_WIFI_FREQUENCY_BAND")
        }
        let writeType = preferredWriteType(for: char, preferWithResponse: true)
        try await writeValue(Data([band.rawValue]), for: char, writeType: writeType, timeout: 8)
        if var t = telemetry {
            t.frequencyBand = band
            telemetry = t
            onTelemetryUpdated?(t)
            if case .ready = bleState {
                setBLEState(.ready(t))
            }
        }
        DebugLogger.shared.info("BLE", "已通过蓝牙将相机 Wi-Fi 频段切换为 \(band.displayName)")
    }

    // MARK: - Internal Connection & Handshake Flow

    private func ensureCentral() {
        guard central == nil else { return }
        // Plain CBCentralManager without background restore identifier stays 100% compatible with LiveContainer
        // and free sideloading while still auto-reconnecting immediately when LumixFast opens.
        central = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionShowPowerAlertKey: true]
        )
    }

    private func beginManualScan(_ central: CBCentralManager) {
        setBLEState(.scanning)
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        DebugLogger.shared.info("BLE", "开始扫描附近的 LUMIX 相机...")
    }

    private func attemptReconnectToPairedCamera() {
        guard let central, central.state == .poweredOn else {
            if let central { updateUnavailableState(for: central.state) }
            return
        }
        guard let paired = pairedCamera else {
            setBLEState(.idle)
            return
        }

        cancelReconnect()
        activeConnectName = paired.displayName
        isCurrentPairingFirstTime = false

        if let current = peripheral, current.identifier == paired.peripheralUUID {
            usePeripheral(current, central: central, isFirstPairing: false)
            return
        }

        let retrieved =
            central.retrieveConnectedPeripherals(withServices: [
                LumixLabBLEUUIDs.gattService,
                LumixLabBLEUUIDs.advertisingService
            ]).first(where: { $0.identifier == paired.peripheralUUID }) ??
            central.retrievePeripherals(withIdentifiers: [paired.peripheralUUID]).first

        if let retrieved {
            DebugLogger.shared.info("BLE", "从系统缓存找回已配对相机 \(paired.displayName)，发起自动蓝牙重连")
            usePeripheral(retrieved, central: central, isFirstPairing: false)
        } else {
            setBLEState(.waitingForCamera(paired.displayName))
            startStandbyScan()
        }
    }

    private func connectToPeripheral(
        _ target: CBPeripheral,
        isFirstPairing: Bool,
        enableStandbyScan: Bool = true
    ) {
        guard let central, central.state == .poweredOn else { return }
        if let existing = peripheral, existing.identifier != target.identifier {
            central.cancelPeripheralConnection(existing)
        }
        resetPeripheralSession()
        peripheral = target
        target.delegate = self
        usePeripheral(target, central: central, isFirstPairing: isFirstPairing, enableStandbyScan: enableStandbyScan)
    }

    private func usePeripheral(
        _ target: CBPeripheral,
        central: CBCentralManager,
        isFirstPairing: Bool,
        enableStandbyScan: Bool = true
    ) {
        peripheral = target
        target.delegate = self
        switch target.state {
        case .connected:
            beginServiceDiscovery(for: target)
        case .connecting:
            setBLEState(.connecting(activeConnectName, isFirstPairing: isFirstPairing))
            if !isFirstPairing && enableStandbyScan { startStandbyScan() }
        case .disconnecting:
            setBLEState(.waitingForCamera(activeConnectName))
            scheduleReconnect(after: 1.0)
        case .disconnected:
            setBLEState(isFirstPairing ? .connecting(activeConnectName, isFirstPairing: true) : .waitingForCamera(activeConnectName))
            central.connect(target, options: nil)
            // Also scan by advertising service in case the camera rotated its RPA MAC address after power-cycle.
            if !isFirstPairing && enableStandbyScan {
                startStandbyScan()
            }
        @unknown default:
            scheduleReconnect(after: 2.0)
        }
    }

    private func startStandbyScan() {
        guard let central, central.state == .poweredOn, pairedCamera != nil, !wantsManualScan, !isReady else {
            return
        }
        guard !isStandbyScanActive else { return }
        isStandbyScanActive = true
        central.scanForPeripherals(
            withServices: [LumixLabBLEUUIDs.advertisingService],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        DebugLogger.shared.info("BLE", "开启蓝牙广播监听，等待已绑定相机开机或地址轮换自动认回")
    }

    private func stopStandbyScan() {
        guard isStandbyScanActive else { return }
        isStandbyScanActive = false
        if !wantsManualScan, let central, central.state == .poweredOn, central.isScanning {
            central.stopScan()
        }
    }

    private func scheduleReconnect(after seconds: TimeInterval) {
        cancelReconnect()
        guard pairedCamera != nil, !wantsManualScan else { return }
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self, !self.wantsManualScan, !self.isReady else { return }
            self.attemptReconnectToPairedCamera()
        }
    }

    private func cancelReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
    }

    private func beginServiceDiscovery(for target: CBPeripheral) {
        stopStandbyScan()
        resetPeripheralSession()
        setBLEState(.handshaking(activeConnectName, isFirstPairing: isCurrentPairingFirstTime))
        DebugLogger.shared.info("BLE", "蓝牙已连接，发现 LUMIX Lab GATT 主服务...")
        target.discoverServices([LumixLabBLEUUIDs.gattService])
    }

    private func startHandshakeSequence() {
        // 1. Enable notifications on all present notify characteristics (missing CCCD errors are normal on Lumix bodies).
        for uuid in LumixLabBLEUUIDs.notifyCharacteristicUUIDs {
            if let char = characteristics[uuid] {
                enqueue(.setNotify(char, true), timeout: 4) { result in
                    if case .failure(let err) = result {
                        DebugLogger.shared.debug(
                            "BLE",
                            "开启通知 \(LumixLabBLEUUIDs.displayName(for: uuid)) 返回可忽略错误（无 CCCD 属正常）: \(err.localizedDescription)"
                        )
                    }
                }
            }
        }

        // 2. Read 4-byte INITIAL_INFORM XOR key.
        guard let initialChar = characteristics[LumixLabBLEUUIDs.initialInform] else {
            failHandshake(LumixLabBLEError.missingCharacteristic("INITIAL_INFORM"))
            return
        }

        enqueue(.read(initialChar), timeout: 10) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let err):
                self.failHandshake(err)
            case .success(let data):
                guard let key = data, key.count == 4 else {
                    self.failHandshake(LumixLabBLEError.handshakeFailed(L10n.tr("error.ble.invalid_initial_inform")))
                    return
                }
                self.sessionXORKey = key
                DebugLogger.shared.info("BLE", "已读取 INITIAL_INFORM 4 字节会话密钥，写入客户端身份...")
                self.performIdentityWrites(key: key)
            }
        }
    }

    private func performIdentityWrites(key: Data) {
        guard let appUUIDChar = characteristics[LumixLabBLEUUIDs.appUUID],
              let appInfoChar = characteristics[LumixLabBLEUUIDs.appInfo],
              let friendlyNameChar = characteristics[LumixLabBLEUUIDs.friendlyName] else {
            failHandshake(LumixLabBLEError.missingCharacteristic("APP_UUID / APP_INFO / FRIENDLY_NAME"))
            return
        }

        let encodedUUID: Data
        let encodedName: Data
        do {
            encodedUUID = try LumixLabCodec.encodeAppUUID(clientUUID, key: key)
            encodedName = try LumixLabCodec.encodeFriendlyName(LumixLabConstants.clientFriendlyName, key: key)
        } catch {
            failHandshake(error)
            return
        }

        let writeTimeout: TimeInterval = isCurrentPairingFirstTime ? 35 : 12
        let uuidWriteType = preferredWriteType(for: appUUIDChar, preferWithResponse: true)
        let infoWriteType = preferredWriteType(for: appInfoChar, preferWithResponse: true)
        let nameWriteType = preferredWriteType(for: friendlyNameChar, preferWithResponse: true)

        enqueue(.write(appUUIDChar, encodedUUID, uuidWriteType), timeout: writeTimeout) { [weak self] r1 in
            guard let self else { return }
            if case .failure(let err) = r1 {
                self.failHandshake(err)
                return
            }
            self.enqueue(.write(appInfoChar, LumixLabCodec.appInfoData(), infoWriteType), timeout: writeTimeout) { [weak self] r2 in
                guard let self else { return }
                if case .failure(let err) = r2 {
                    self.failHandshake(err)
                    return
                }
                self.enqueue(.write(friendlyNameChar, encodedName, nameWriteType), timeout: writeTimeout) { [weak self] r3 in
                    guard let self else { return }
                    if case .failure(let err) = r3 {
                        self.failHandshake(err)
                        return
                    }
                    self.finishHandshakeAndReadTelemetry()
                }
            }
        }
    }

    private func finishHandshakeAndReadTelemetry() {
        isCurrentPairingFirstTime = false
        handshakeCompletedAt = Date()
        let initialTelemetry = LumixLabCameraTelemetry(
            displayName: pairedCamera?.displayName ?? activeConnectName,
            modelName: pairedCamera?.modelName,
            firmwareVersion: pairedCamera?.firmwareVersion
        )
        telemetry = initialTelemetry
        awaitingReadyConfirmation = true
        readyConfirmTask?.cancel()
        readyConfirmTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_350_000_000)
            guard !Task.isCancelled, let self else { return }
            self.promoteToReadyIfAwaiting()
        }

        // Best-effort read of model, firmware, SD slots, and Wi-Fi band in the background.
        readOptionalString(LumixLabBLEUUIDs.cameraModelName) { [weak self] val in
            guard let self else { return }
            self.promoteToReadyIfAwaiting()
            guard !val.isEmpty else { return }
            self.updateTelemetry { $0.modelName = val }
            if var p = self.pairedCamera {
                p.modelName = val
                self.pairedCamera = p
                LumixLabStore.savePairedCamera(p)
            }
        }
        readOptionalString(LumixLabBLEUUIDs.cameraFirmwareVersion) { [weak self] val in
            guard let self else { return }
            self.promoteToReadyIfAwaiting()
            guard !val.isEmpty else { return }
            self.updateTelemetry { $0.firmwareVersion = val }
            if var p = self.pairedCamera {
                p.firmwareVersion = val
                self.pairedCamera = p
                LumixLabStore.savePairedCamera(p)
            }
        }
        readOptionalString(LumixLabBLEUUIDs.sdCardSlotsInfo) { [weak self] raw in
            guard let self else { return }
            self.promoteToReadyIfAwaiting()
            guard !raw.isEmpty else { return }
            let slots = LumixLabCodec.parseSDCardSlots(raw)
            DebugLogger.shared.info("BLE", "读取机内卡槽状态: \(raw)")
            if !slots.isEmpty {
                self.updateTelemetry { $0.sdCardSlots = slots }
            }
        }
        if let bandChar = characteristics[LumixLabBLEUUIDs.readWiFiFrequencyBand] {
            enqueue(.read(bandChar), timeout: 6) { [weak self] result in
                guard let self, case .success(let data) = result else { return }
                self.promoteToReadyIfAwaiting()
                guard let first = data?.first,
                      let band = LumixLabFrequencyBand(rawValue: first) else { return }
                DebugLogger.shared.info("BLE", "当前相机 Wi-Fi 频段: \(band.displayName)")
                self.updateTelemetry { $0.frequencyBand = band }
            }
        }
    }

    private func promoteToReadyIfAwaiting() {
        guard awaitingReadyConfirmation else { return }
        awaitingReadyConfirmation = false
        readyConfirmTask?.cancel()
        readyConfirmTask = nil
        consecutiveQuickDisconnects = 0
        let current = telemetry ?? LumixLabCameraTelemetry(displayName: pairedCamera?.displayName ?? activeConnectName)
        telemetry = current
        setBLEState(.ready(current))
        DebugLogger.shared.info("BLE", "LUMIX Lab 蓝牙握手成功，已就绪 (\(current.displayName))")
    }

    private func readOptionalString(_ uuid: CBUUID, apply: @escaping (String) -> Void) {
        guard let char = characteristics[uuid] else { return }
        enqueue(.read(char), timeout: 6) { result in
            if case .success(let data) = result, let data {
                let text = Self.decodeUTF8String(data)
                if !text.isEmpty {
                    apply(text)
                }
            }
        }
    }

    private func updateTelemetry(_ mutate: (inout LumixLabCameraTelemetry) -> Void) {
        var current = telemetry ?? LumixLabCameraTelemetry(displayName: activeConnectName)
        mutate(&current)
        telemetry = current
        onTelemetryUpdated?(current)
        if case .ready = bleState {
            setBLEState(.ready(current))
        }
    }

    private func failHandshake(_ error: Error) {
        DebugLogger.shared.error("BLE", "蓝牙握手失败: \(error.localizedDescription)")
        onError?(error.localizedDescription)
        if let central, central.state == .poweredOn, let peripheral {
            central.cancelPeripheralConnection(peripheral)
        }
        resetPeripheralSession()
        if let paired = pairedCamera {
            setBLEState(.waitingForCamera(paired.displayName))
            scheduleReconnect(after: 3.0)
        } else {
            setBLEState(.idle)
        }
    }

    // MARK: - Serialized GATT Queue

    private func readValue(for uuid: CBUUID, timeout: TimeInterval) async throws -> Data {
        guard let char = characteristics[uuid] else {
            throw LumixLabBLEError.missingCharacteristic(LumixLabBLEUUIDs.displayName(for: uuid))
        }
        return try await withCheckedThrowingContinuation { continuation in
            enqueue(.read(char), timeout: timeout) { result in
                switch result {
                case .success(let data):
                    continuation.resume(returning: data ?? Data())
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func writeValue(
        _ data: Data,
        for characteristic: CBCharacteristic,
        writeType: CBCharacteristicWriteType,
        timeout: TimeInterval
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            enqueue(.write(characteristic, data, writeType), timeout: timeout) { result in
                switch result {
                case .success:
                    continuation.resume()
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func enqueue(
        _ kind: GATTRequestKind,
        timeout: TimeInterval,
        completion: @escaping (Result<Data?, Error>) -> Void
    ) {
        nextRequestID &+= 1
        pendingRequests.append(GATTRequest(id: nextRequestID, kind: kind, timeout: timeout, completion: completion))
        pumpQueue()
    }

    private func pumpQueue() {
        guard activeRequest == nil,
              !pendingRequests.isEmpty,
              let peripheral,
              peripheral.state == .connected else {
            return
        }

        let request = pendingRequests.removeFirst()
        activeRequest = request
        armTimeout(for: request)

        switch request.kind {
        case .read(let char):
            peripheral.readValue(for: char)
        case .write(let char, let data, let type):
            peripheral.writeValue(data, for: char, type: type)
            if type == .withoutResponse {
                completeActiveRequest(.success(nil))
            }
        case .setNotify(let char, let enabled):
            if char.isNotifying == enabled {
                completeActiveRequest(.success(nil))
            } else {
                peripheral.setNotifyValue(enabled, for: char)
            }
        }
    }

    private func armTimeout(for request: GATTRequest) {
        activeTimeoutTask?.cancel()
        let reqID = request.id
        let label = request.kind.label
        let timeout = request.timeout
        activeTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard let self, self.activeRequest?.id == reqID else { return }
            self.completeActiveRequest(.failure(LumixLabBLEError.requestTimedOut(label)))
        }
    }

    private func completeActiveRequest(_ result: Result<Data?, Error>) {
        guard let request = activeRequest else { return }
        activeRequest = nil
        activeTimeoutTask?.cancel()
        activeTimeoutTask = nil
        request.completion(result)
        pumpQueue()
    }

    private func resetPeripheralSession() {
        activeTimeoutTask?.cancel()
        activeTimeoutTask = nil
        readyConfirmTask?.cancel()
        readyConfirmTask = nil
        awaitingReadyConfirmation = false
        handshakeCompletedAt = nil
        let failed = pendingRequests
        pendingRequests.removeAll()
        if let active = activeRequest {
            activeRequest = nil
            active.completion(.failure(LumixLabBLEError.disconnected))
        }
        for req in failed {
            req.completion(.failure(LumixLabBLEError.disconnected))
        }
        primaryService = nil
        characteristics.removeAll()
        sessionXORKey = nil
        lastAPState = nil
    }

    private func cancelAPWaiter(with error: Error) {
        apWaitTimeoutTask?.cancel()
        apWaitTimeoutTask = nil
        if let cont = apWaitContinuation {
            apWaitContinuation = nil
            cont.resume(throwing: error)
        }
    }

    private func fulfillAPWaiter() {
        apWaitTimeoutTask?.cancel()
        apWaitTimeoutTask = nil
        if let cont = apWaitContinuation {
            apWaitContinuation = nil
            cont.resume()
        }
    }

    private func preferredWriteType(
        for characteristic: CBCharacteristic,
        preferWithResponse: Bool
    ) -> CBCharacteristicWriteType {
        let props = characteristic.properties
        if preferWithResponse {
            if props.contains(.write) { return .withResponse }
            if props.contains(.writeWithoutResponse) { return .withoutResponse }
            return .withResponse
        } else {
            if props.contains(.writeWithoutResponse) { return .withoutResponse }
            if props.contains(.write) { return .withResponse }
            return .withoutResponse
        }
    }

    private func setBLEState(_ state: LumixLabBLEState) {
        guard bleState != state else { return }
        bleState = state
        onStateChanged?(state)
    }

    private func updateUnavailableState(for state: CBManagerState) {
        let msg: String
        switch state {
        case .poweredOff:
            msg = L10n.tr("error.ble.powered_off")
        case .unauthorized:
            msg = L10n.tr("error.ble.unauthorized")
        case .unsupported:
            msg = L10n.tr("error.ble.unsupported")
        case .resetting:
            msg = L10n.tr("error.ble.resetting")
        default:
            msg = L10n.tr("error.ble.initializing")
        }
        setBLEState(.bluetoothUnavailable(msg))
    }

    private func publishDiscoveredCameras() {
        let sorted = discoveredByID.values.sorted { lhs, rhs in
            if lhs.isPairingMode != rhs.isPairingMode { return lhs.isPairingMode }
            let lhsStrong = lhs.hasLumixService || lhs.hasPanasonicManufacturerData
            let rhsStrong = rhs.hasLumixService || rhs.hasPanasonicManufacturerData
            if lhsStrong != rhsStrong { return lhsStrong }
            if lhs.rssi != rhs.rssi { return lhs.rssi > rhs.rssi }
            return lhs.name < rhs.name
        }
        discoveredCameras = sorted
        onDiscoveredCamerasChanged?(sorted)
    }

    private static func decodeUTF8String(_ data: Data) -> String {
        let cleaned = data.prefix(while: { $0 != 0x00 })
        return (String(data: cleaned, encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - CBCentralManagerDelegate

extension LumixLabBLEManager: CBCentralManagerDelegate {
    public nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            self.handleCentralStateUpdate(central)
        }
    }

    public nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let serviceUUIDs =
            (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []) +
            (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
        let serviceUUIDStrings = serviceUUIDs.map { $0.uuidString.uppercased() }
        let mfgData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let advLocalName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let rssiInt = RSSI.intValue

        MainActor.assumeIsolated {
            self.handleDidDiscover(
                central,
                peripheral: peripheral,
                serviceUUIDStrings: serviceUUIDStrings,
                mfgData: mfgData,
                advLocalName: advLocalName,
                rssiValue: rssiInt
            )
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            guard self.peripheral?.identifier == peripheral.identifier else { return }
            self.beginServiceDiscovery(for: peripheral)
        }
    }

    public nonisolated func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            guard self.peripheral?.identifier == peripheral.identifier else { return }
            DebugLogger.shared.warn("BLE", "蓝牙连接失败: \(error?.localizedDescription ?? "未知错误")")
            self.resetPeripheralSession()
            if let paired = self.pairedCamera {
                self.setBLEState(.waitingForCamera(paired.displayName))
                self.scheduleReconnect(after: 2.0)
            } else {
                self.setBLEState(.idle)
            }
        }
    }

    public nonisolated func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            guard self.peripheral?.identifier == peripheral.identifier else { return }
            let wasStandbyDrop = self.awaitingReadyConfirmation
                || (self.handshakeCompletedAt.map { Date().timeIntervalSince($0) < 2.5 } ?? false)
            self.consecutiveQuickDisconnects = wasStandbyDrop ? min(self.consecutiveQuickDisconnects + 1, 6) : 0
            let reason = error?.localizedDescription ?? "相机主动断开或关机"
            if wasStandbyDrop && self.consecutiveQuickDisconnects > 1 {
                DebugLogger.shared.debug("BLE", "蓝牙待机快速断开 (\(self.consecutiveQuickDisconnects)): \(reason)")
            } else {
                DebugLogger.shared.info("BLE", "蓝牙已断开 (\(reason))")
            }
            self.cancelAPWaiter(with: LumixLabBLEError.disconnected)
            self.resetPeripheralSession()
            if let paired = self.pairedCamera, !self.wantsManualScan {
                self.setBLEState(.waitingForCamera(paired.displayName))
                let delay = wasStandbyDrop ? min(8.0, 2.0 + Double(self.consecutiveQuickDisconnects) * 1.5) : 2.0
                self.scheduleReconnect(after: delay)
            } else if !self.wantsManualScan {
                self.setBLEState(.idle)
            }
        }
    }

    private func handleCentralStateUpdate(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if wantsManualScan {
                beginManualScan(central)
            } else if pairedCamera != nil {
                attemptReconnectToPairedCamera()
            } else {
                setBLEState(.idle)
            }
        default:
            stopStandbyScan()
            cancelReconnect()
            cancelAPWaiter(with: LumixLabBLEError.bluetoothUnavailable(L10n.tr("error.ble.unavailable")))
            resetPeripheralSession()
            updateUnavailableState(for: central.state)
        }
    }

    private func handleDidDiscover(
        _ central: CBCentralManager,
        peripheral: CBPeripheral,
        serviceUUIDStrings: [String],
        mfgData: Data?,
        advLocalName: String?,
        rssiValue: Int
    ) {
        let advServiceString = LumixLabBLEUUIDs.advertisingService.uuidString.uppercased()
        let hasLumixService = serviceUUIDStrings.contains(advServiceString)
        let panasonic = LumixLabCodec.parsePanasonicManufacturerData(mfgData)
        let rawName = advLocalName ?? peripheral.name
        let cleanedName = LumixLabCodec.cleanAdvertisedName(rawName)

        if wantsManualScan {
            let upper = (cleanedName ?? rawName ?? "").uppercased()
            let looksLikeLumix =
                upper.contains("LUMIX") ||
                upper.hasPrefix("DC-S") ||
                upper.hasPrefix("DC-G") ||
                upper.hasPrefix("S5") ||
                upper.hasPrefix("S9") ||
                upper.hasPrefix("S1") ||
                upper.hasPrefix("G9") ||
                upper.hasPrefix("GH7")
            guard hasLumixService || panasonic.isPanasonic || looksLikeLumix else { return }

            let rssiVal = rssiValue == 127 ? -100 : rssiValue
            let item = LumixLabDiscoveredCamera(
                id: peripheral.identifier,
                name: cleanedName ?? L10n.tr("common.lumix_camera"),
                rssi: rssiVal,
                isPairingMode: panasonic.isPairingMode,
                hasLumixService: hasLumixService,
                hasPanasonicManufacturerData: panasonic.isPanasonic,
                addressToken: panasonic.addressToken,
                lastSeen: Date()
            )
            discoveredPeripherals[peripheral.identifier] = peripheral
            discoveredByID[peripheral.identifier] = item
            publishDiscoveredCameras()

            if loggedDiscoveryIDs.insert(peripheral.identifier).inserted {
                DebugLogger.shared.info(
                    "BLE",
                    "扫描发现相机: \(item.name) RSSI=\(rssiVal) pairing=\(panasonic.isPairingMode) token=\(panasonic.addressToken ?? "无")"
                )
            }
            return
        }

        // Standby reconnect scan: match paired camera by UUID OR 4-byte RPA addressToken.
        guard isStandbyScanActive, var paired = pairedCamera, !isReady else { return }
        let matchedByID = (peripheral.identifier == paired.peripheralUUID)
        let matchedByToken = (paired.addressToken != nil && panasonic.addressToken == paired.addressToken)
        guard matchedByID || matchedByToken else { return }

        if !matchedByID, matchedByToken {
            DebugLogger.shared.info(
                "BLE",
                "通过 addressToken(\(paired.addressToken ?? "")) 认回轮换随机地址后的相机 \(paired.displayName)"
            )
            paired.peripheralUUID = peripheral.identifier
            pairedCamera = paired
            LumixLabStore.savePairedCamera(paired)
        } else if paired.addressToken == nil, let token = panasonic.addressToken {
            paired.addressToken = token
            pairedCamera = paired
            LumixLabStore.savePairedCamera(paired)
        }

        stopStandbyScan()
        if self.peripheral?.identifier == peripheral.identifier,
           (peripheral.state == .connecting || peripheral.state == .connected) {
            return
        }
        connectToPeripheral(peripheral, isFirstPairing: false, enableStandbyScan: false)
    }
}

// MARK: - CBPeripheralDelegate

extension LumixLabBLEManager: CBPeripheralDelegate {
    public nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            guard self.peripheral?.identifier == peripheral.identifier else { return }
            if let error {
                self.failHandshake(error)
                return
            }
            guard let service = peripheral.services?.first(where: { $0.uuid == LumixLabBLEUUIDs.gattService }) else {
                self.failHandshake(LumixLabBLEError.missingService)
                return
            }
            self.primaryService = service
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    public nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            guard self.peripheral?.identifier == peripheral.identifier else { return }
            if let error {
                self.failHandshake(error)
                return
            }
            let list = service.characteristics ?? []
            self.characteristics.removeAll()
            for c in list {
                self.characteristics[c.uuid] = c
            }
            DebugLogger.shared.info("BLE", "已发现 LUMIX Lab 主服务特征 \(list.count) 个，开始握手")
            self.startHandshakeSequence()
        }
    }

    public nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            if let active = self.activeRequest,
               case .setNotify(let c, _) = active.kind,
               c.uuid == characteristic.uuid {
                if let error {
                    self.completeActiveRequest(.failure(error))
                } else {
                    self.completeActiveRequest(.success(nil))
                }
            }
        }
    }

    public nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            if let active = self.activeRequest,
               case .write(let c, _, _) = active.kind,
               c.uuid == characteristic.uuid {
                if let error {
                    self.completeActiveRequest(.failure(error))
                } else {
                    self.completeActiveRequest(.success(nil))
                }
            }
        }
    }

    public nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        MainActor.assumeIsolated {
            if let active = self.activeRequest,
               case .read(let c) = active.kind,
               c.uuid == characteristic.uuid {
                if let error {
                    self.completeActiveRequest(.failure(error))
                } else {
                    self.completeActiveRequest(.success(characteristic.value ?? Data()))
                }
                return
            }

            // Unsolicited notification from camera
            guard error == nil, let value = characteristic.value, let byte = value.first else { return }
            self.handleNotification(uuid: characteristic.uuid, firstByte: byte, fullValue: value)
        }
    }

    private func handleNotification(uuid: CBUUID, firstByte: UInt8, fullValue: Data) {
        promoteToReadyIfAwaiting()
        let name = LumixLabBLEUUIDs.displayName(for: uuid)
        DebugLogger.shared.info("BLE", "收到相机通知 \(name) = 0x\(String(format: "%02X", firstByte)) (\(LumixLabCodec.hexString(fullValue)))")

        if uuid == LumixLabBLEUUIDs.actionModeResult {
            onActionModeResultNotification?(firstByte)
            if firstByte == 0x01 {
                apActionRejected = true
                cancelAPWaiter(with: LumixLabBLEError.actionModeRejected)
            }
        } else if uuid == LumixLabBLEUUIDs.apState {
            lastAPState = firstByte
            onAPStateNotification?(firstByte)
            if firstByte == 0x01 {
                fulfillAPWaiter()
            }
        }
    }
}
