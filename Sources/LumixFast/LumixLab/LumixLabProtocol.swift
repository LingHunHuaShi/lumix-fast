@preconcurrency import CoreBluetooth
import Foundation
import UIKit

// MARK: - Wi-Fi Connection Mode

/// User-selectable wireless connection engine under the Wi-Fi tab.
public enum WiFiConnectionMode: String, Sendable, CaseIterable {
    /// LUMIX Lab BLE auto-wake (`1FE71B85`) + HTTPS `:443` JSON REST API (S5M2/S5M2X/S9/G9II/GH7/S1II/S1IIE/S1RII).
    case bluetoothLab = "bluetooth_lab"
    /// Legacy manual Wi-Fi direct (`192.168.54.1` `/cam.cgi` + UPnP `:60606` + `:50001`, supports older bodies too).
    case manualLegacy = "manual_legacy"

    public var displayTitle: String {
        switch self {
        case .bluetoothLab:
            return L10n.tr("wifi_mode.ble_lab.title")
        case .manualLegacy:
            return L10n.tr("wifi_mode.manual.title")
        }
    }

    public var shortTitle: String {
        switch self {
        case .bluetoothLab:
            return L10n.tr("wifi_mode.ble_lab.short")
        case .manualLegacy:
            return L10n.tr("wifi_mode.manual.short")
        }
    }
}

// MARK: - BLE UUIDs & Constants

/// Verified Panasonic LUMIX Lab BLE UUIDs (computed properties keep strict Swift 6 concurrency clean).
public enum LumixLabBLEUUIDs {
    /// Advertising service UUID used for BLE scanning & filtering (`054AC620-...`).
    public static var advertisingService: CBUUID { CBUUID(string: "054AC620-3214-11E6-AC0D-0002A5D5C51B") }
    /// Primary GATT service UUID exposed after connecting (`1FE71B85-...`).
    public static var gattService: CBUUID { CBUUID(string: "1FE71B85-8344-4E6A-BF1A-AC7ACDB3F8AF") }

    // Handshake & identity
    public static var initialInform: CBUUID { CBUUID(string: "239C7203-922F-43E9-BDF1-6D1FEDF6F43F") }
    public static var appUUID: CBUUID { CBUUID(string: "BFF12E7F-5944-4EB6-A90F-48D8786157EA") }
    public static var appInfo: CBUUID { CBUUID(string: "ED8B1352-5AA7-4155-B7C9-521292DD1932") }
    public static var friendlyName: CBUUID { CBUUID(string: "05A797B6-9C2F-4D18-99A7-FA61A3880BFE") }

    // Wi-Fi AP activation & state notifications
    public static var actionMode: CBUUID { CBUUID(string: "7644371C-1DDC-4B16-832F-F07C322E311B") }
    public static var actionModeResult: CBUUID { CBUUID(string: "6C875728-7636-425E-818A-F1D93A39E075") }
    public static var apState: CBUUID { CBUUID(string: "DCBA3A74-80BC-4919-8EF4-0C9F99CC20DD") }
    public static var wifiSecurityCompatibility: CBUUID { CBUUID(string: "36F99090-E79B-4060-9AC7-89F3F8BF88D5") }

    // Wi-Fi credentials & TLS certificate fingerprint
    public static var wifiSSID: CBUUID { CBUUID(string: "657EDBA2-5BC8-42DD-974F-21871D7DBCD1") }
    public static var wifiPassword: CBUUID { CBUUID(string: "42D509F7-F122-4816-92D1-5E402D9453CB") }
    public static var certificateFingerprint: CBUUID { CBUUID(string: "1BE8A9E3-178B-46C4-B6B3-43D4A5311FC1") }

    // Camera metadata, SD slots & Wi-Fi band
    public static var cameraModelName: CBUUID { CBUUID(string: "C623F9BD-BEAE-443B-B5E6-AF4652B81343") }
    public static var cameraFirmwareVersion: CBUUID { CBUUID(string: "D2A2A363-16A4-43DF-89F4-7817BE9F0CDE") }
    public static var cameraSerialNumber: CBUUID { CBUUID(string: "F665A6CB-AAC8-4C58-9601-3534A72F47C1") }
    public static var sdCardSlotsInfo: CBUUID { CBUUID(string: "D6BBD828-EB91-4B00-ACFC-B2C5821FF0F7") }
    public static var readWiFiFrequencyBand: CBUUID { CBUUID(string: "419010C2-3A85-47D6-9E71-A1EA58CED881") }
    public static var setWiFiFrequencyBand: CBUUID { CBUUID(string: "E1E91DDE-AD9B-4887-9CEE-07A8284BDC16") }

    // Additional notify characteristics observed by LUMIX Lab
    public static var autoTransferStartNotify: CBUUID { CBUUID(string: "52F8C131-DD62-4E34-9283-3086DB261FAD") }
    public static var sdCardRemovedNotify: CBUUID { CBUUID(string: "CA1B02CB-0CDD-42FB-ABA4-A4212E019FFB") }
    public static var cameraOperateNotification: CBUUID { CBUUID(string: "16726C35-52EF-4D00-868D-099549A90D9B") }
    public static var imageTransferNotification: CBUUID { CBUUID(string: "0B29969B-A89A-4636-8E63-575D416663D6") }

    public static var notifyCharacteristicUUIDs: [CBUUID] {
        [
            actionModeResult,
            apState,
            autoTransferStartNotify,
            sdCardRemovedNotify,
            cameraOperateNotification,
            imageTransferNotification
        ]
    }

    public static func displayName(for uuid: CBUUID) -> String {
        switch uuid {
        case initialInform: return "INITIAL_INFORM"
        case appUUID: return "APP_UUID"
        case appInfo: return "APP_INFO"
        case friendlyName: return "FRIENDLY_NAME"
        case actionMode: return "ACTION_MODE"
        case actionModeResult: return "ACTION_MODE_RESULT"
        case apState: return "AP_STATE"
        case wifiSSID: return "WIFI_SSID"
        case wifiPassword: return "WIFI_PASSWORD"
        case certificateFingerprint: return "CER_FINGER_PRINT"
        case cameraModelName: return "CAMERA_MODEL_NAME"
        case cameraFirmwareVersion: return "CAMERA_FM_VERSION"
        case cameraSerialNumber: return "CAMERA_SERIAL_NUMBER"
        case sdCardSlotsInfo: return "SD_CARD_SLOTS_INFO"
        case readWiFiFrequencyBand: return "READ_WIFI_FREQUENCY_BAND"
        case setWiFiFrequencyBand: return "SET_WIFI_FREQUENCY_BAND"
        case autoTransferStartNotify: return "AUTO_TRANSFER_START_NOTIFY"
        case sdCardRemovedNotify: return "SD_CARD_REMOVED_NOTIFY"
        case cameraOperateNotification: return "CAMERA_OPERATE_NOTIFICATION"
        case imageTransferNotification: return "IMAGE_TRANSFER_NOTIFICATION"
        default: return uuid.uuidString
        }
    }
}

public enum LumixLabConstants {
    public static let panasonicCompanyID: UInt16 = 0x003A
    public static let appInfoVersion = "3.1.0"
    public static let appInfoText = "LUMIX LUT Creators APP \(appInfoVersion)"
    public static let defaultHotspotHost = "192.168.54.1"

    /// Device friendly name sent to both BLE `FRIENDLY_NAME` and HTTPS `/auth` `FriendlyName`.
    /// Must stay byte-for-byte identical between both links or the camera rejects `/auth` with `err_critical`.
    @MainActor
    public static var clientFriendlyName: String {
        let model = UIDevice.current.model.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.isEmpty ? "iPhone" : model
    }
}

// MARK: - BLE & Wi-Fi Domain Models

public enum LumixLabFrequencyBand: UInt8, Sendable, CaseIterable, Equatable {
    case band24GHz = 0x01
    case band5GHz = 0x02

    public var displayName: String {
        switch self {
        case .band24GHz: return "2.4GHz"
        case .band5GHz: return "5GHz"
        }
    }
}

public struct LumixLabSDCardSlot: Sendable, Equatable {
    public let name: String
    public let isInserted: Bool

    public init(name: String, isInserted: Bool) {
        self.name = name
        self.isInserted = isInserted
    }
}

public struct LumixLabWiFiCredentials: Sendable, Equatable {
    public let ssid: String
    public let password: String
    /// Leaf TLS certificate SHA-256 digest (32 bytes).
    public let certificateFingerprint: Data

    public init(ssid: String, password: String, certificateFingerprint: Data) {
        self.ssid = ssid
        self.password = password
        self.certificateFingerprint = certificateFingerprint
    }
}

public struct LumixLabDiscoveredCamera: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let name: String
    public let rssi: Int
    public let isPairingMode: Bool
    public let hasLumixService: Bool
    public let hasPanasonicManufacturerData: Bool
    public let addressToken: String?
    public let lastSeen: Date

    public init(
        id: UUID,
        name: String,
        rssi: Int,
        isPairingMode: Bool,
        hasLumixService: Bool,
        hasPanasonicManufacturerData: Bool,
        addressToken: String?,
        lastSeen: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.rssi = rssi
        self.isPairingMode = isPairingMode
        self.hasLumixService = hasLumixService
        self.hasPanasonicManufacturerData = hasPanasonicManufacturerData
        self.addressToken = addressToken
        self.lastSeen = lastSeen
    }
}

public struct LumixLabCameraTelemetry: Sendable, Equatable {
    public var displayName: String
    public var modelName: String?
    public var firmwareVersion: String?
    public var serialNumber: String?
    public var sdCardSlots: [LumixLabSDCardSlot]
    public var frequencyBand: LumixLabFrequencyBand?

    public init(
        displayName: String,
        modelName: String? = nil,
        firmwareVersion: String? = nil,
        serialNumber: String? = nil,
        sdCardSlots: [LumixLabSDCardSlot] = [],
        frequencyBand: LumixLabFrequencyBand? = nil
    ) {
        self.displayName = displayName
        self.modelName = modelName
        self.firmwareVersion = firmwareVersion
        self.serialNumber = serialNumber
        self.sdCardSlots = sdCardSlots
        self.frequencyBand = frequencyBand
    }

    public var sd1Inserted: Bool {
        if let sd1 = sdCardSlots.first(where: { $0.name.uppercased() == "SD1" }) {
            return sd1.isInserted
        }
        return true
    }

    public var sd2Inserted: Bool {
        if let sd2 = sdCardSlots.first(where: { $0.name.uppercased() == "SD2" }) {
            return sd2.isInserted
        }
        return false
    }
}

/// Persisted paired camera profile so reopening the app automatically reconnects over BLE.
public struct LumixLabPairedCamera: Codable, Sendable, Equatable {
    public var peripheralUUID: UUID
    public var addressToken: String?
    public var displayName: String
    public var modelName: String?
    public var firmwareVersion: String?
    public var lastSSID: String?
    /// True once the user has successfully reached the camera's HTTPS service at least once,
    /// meaning iOS likely already saved the camera's static Wi-Fi password.
    public var hasConnectedWiFiOnce: Bool

    public init(
        peripheralUUID: UUID,
        addressToken: String?,
        displayName: String,
        modelName: String? = nil,
        firmwareVersion: String? = nil,
        lastSSID: String? = nil,
        hasConnectedWiFiOnce: Bool = false
    ) {
        self.peripheralUUID = peripheralUUID
        self.addressToken = addressToken
        self.displayName = displayName
        self.modelName = modelName
        self.firmwareVersion = firmwareVersion
        self.lastSSID = lastSSID
        self.hasConnectedWiFiOnce = hasConnectedWiFiOnce
    }
}

/// Granular workflow state driving the embedded step-by-step Liquid Glass guidance card.
public enum LumixLabWorkflowState: Sendable, Equatable {
    case bluetoothUnavailable(reason: String)
    case unpaired
    case scanning(discovered: [LumixLabDiscoveredCamera])
    case bleConnecting(cameraName: String, isFirstPairing: Bool)
    case bleHandshaking(cameraName: String, isFirstPairing: Bool)
    case waitingForPairedCamera(cameraName: String)
    case bleReady(telemetry: LumixLabCameraTelemetry, hasConnectedWiFiOnce: Bool)
    case readingCredentials(cameraName: String)
    case startingCameraAP(cameraName: String, ssid: String)
    case joiningHotspotAuto(ssid: String)
    case awaitingHotspotJoin(credentials: LumixLabWiFiCredentials, isFirstTime: Bool, autoJoinNotice: String?)
    case authenticatingHTTPS(host: String, ssid: String)
    case connected(CameraDeviceStatus)
    case failed(message: String, recoveryHint: String?, canRetryWiFi: Bool)
}

// MARK: - Persistence Store

public enum LumixLabStore {
    private static let pairedCameraKey = "com.lumixfast.lumixlab.pairedCamera"
    private static let clientUUIDKey = "com.lumixfast.lumixlab.clientUUID"
    private static let wifiModeKey = "com.lumixfast.wifi.connectionMode"

    public static func persistentClientUUID() -> UUID {
        let defaults = UserDefaults.standard
        if let raw = defaults.string(forKey: clientUUIDKey), let uuid = UUID(uuidString: raw) {
            return uuid
        }
        let fresh = UUID()
        defaults.set(fresh.uuidString, forKey: clientUUIDKey)
        return fresh
    }

    public static func loadPairedCamera() -> LumixLabPairedCamera? {
        guard let data = UserDefaults.standard.data(forKey: pairedCameraKey) else {
            return nil
        }
        return try? JSONDecoder().decode(LumixLabPairedCamera.self, from: data)
    }

    public static func savePairedCamera(_ camera: LumixLabPairedCamera?) {
        let defaults = UserDefaults.standard
        guard let camera else {
            defaults.removeObject(forKey: pairedCameraKey)
            return
        }
        if let data = try? JSONEncoder().encode(camera) {
            defaults.set(data, forKey: pairedCameraKey)
        }
    }

    public static func loadWiFiConnectionMode() -> WiFiConnectionMode {
        if let raw = UserDefaults.standard.string(forKey: wifiModeKey),
           let mode = WiFiConnectionMode(rawValue: raw) {
            return mode
        }
        return .bluetoothLab
    }

    public static func saveWiFiConnectionMode(_ mode: WiFiConnectionMode) {
        UserDefaults.standard.set(mode.rawValue, forKey: wifiModeKey)
    }
}

// MARK: - Handshake & Advertisement Codec

public enum LumixLabCodecError: LocalizedError, Sendable {
    case invalidKeyLength
    case invalidBlockLength
    case invalidPayloadLength
    case invalidHexFingerprint

    public var errorDescription: String? {
        switch self {
        case .invalidKeyLength:
            return L10n.tr("error.codec.invalid_key_len")
        case .invalidBlockLength:
            return L10n.tr("error.codec.invalid_block_len")
        case .invalidPayloadLength:
            return L10n.tr("error.codec.invalid_payload_len")
        case .invalidHexFingerprint:
            return L10n.tr("error.codec.invalid_fingerprint")
        }
    }
}

public enum LumixLabCodec {
    /// Pads payload as `[len][raw][0x00 to 4B align raw][0xFF to 4B align total]`.
    public static func pad(_ raw: Data) -> Data {
        precondition(raw.count <= 255, "LUMIX Lab BLE payload cannot exceed 255 bytes")
        let zeroPad = raw.count % 4 == 0 ? 0 : (4 - raw.count % 4)
        let bodyLength = 1 + raw.count + zeroPad
        let totalLength = bodyLength % 4 == 0 ? bodyLength : (bodyLength + 4 - bodyLength % 4)

        var padded = Data(repeating: 0xFF, count: totalLength)
        padded[0] = UInt8(raw.count)
        padded.replaceSubrange(1..<(1 + raw.count), with: raw)
        if zeroPad > 0 {
            padded.replaceSubrange((1 + raw.count)..<bodyLength, with: Data(repeating: 0x00, count: zeroPad))
        }
        return padded
    }

    /// 4-byte block reverse + XOR transform (`out[i+0] = padded[i+3] ^ key[0] ...`).
    public static func xorTransform(_ padded: Data, key: Data) throws -> Data {
        guard key.count == 4 else { throw LumixLabCodecError.invalidKeyLength }
        guard padded.count.isMultiple(of: 4) else { throw LumixLabCodecError.invalidBlockLength }

        let paddedBase = padded.startIndex
        let keyBase = key.startIndex
        var output = Data(count: padded.count)
        for offset in stride(from: 0, to: padded.count, by: 4) {
            output[offset]     = padded[paddedBase + offset + 3] ^ key[keyBase]
            output[offset + 1] = padded[paddedBase + offset + 2] ^ key[keyBase + 1]
            output[offset + 2] = padded[paddedBase + offset + 1] ^ key[keyBase + 2]
            output[offset + 3] = padded[paddedBase + offset]     ^ key[keyBase + 3]
        }
        return output
    }

    public static func encode(_ raw: Data, key: Data) throws -> Data {
        try xorTransform(pad(raw), key: key)
    }

    /// Exact inverse of `xorTransform`.
    public static func decode(_ encoded: Data, key: Data) throws -> Data {
        try xorTransform(encoded, key: Data(key.reversed()))
    }

    public static func decodePayload(_ encoded: Data, key: Data) throws -> Data {
        let decrypted = try decode(encoded, key: key)
        guard let lengthByte = decrypted.first else {
            throw LumixLabCodecError.invalidPayloadLength
        }
        let length = Int(lengthByte)
        let base = decrypted.startIndex
        guard 1 + length <= decrypted.count else {
            throw LumixLabCodecError.invalidPayloadLength
        }
        return Data(decrypted[(base + 1)..<(base + 1 + length)])
    }

    /// Decrypts `WIFI_PASSWORD` characteristic bytes using the 4-byte `INITIAL_INFORM` key.
    public static func decodeWiFiPassword(_ encoded: Data, key: Data) throws -> String {
        let payload = try decodePayload(encoded, key: key)
        // Strip NUL terminators and preserve printable ASCII/UTF-8 password characters.
        var clean = Data()
        clean.reserveCapacity(payload.count)
        for b in payload {
            if b == 0x00 { break }
            if b >= 0x20 && b <= 0x7E {
                clean.append(b)
            }
        }
        let rawString = String(data: clean.isEmpty ? payload : clean, encoding: .utf8)
        guard let password = rawString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !password.isEmpty else {
            throw LumixLabCodecError.invalidPayloadLength
        }
        return password
    }

    /// Parses 64-char hex SHA-256 certificate fingerprint (tolerating `:` and whitespace).
    public static func parseCertificateFingerprint(_ text: String) throws -> Data {
        let filtered = text.filter { !$0.isWhitespace && $0 != ":" }
        guard filtered.count == 64, filtered.allSatisfy({ $0.isHexDigit }) else {
            throw LumixLabCodecError.invalidHexFingerprint
        }
        var bytes = Data(capacity: 32)
        var index = filtered.startIndex
        while index < filtered.endIndex {
            let next = filtered.index(index, offsetBy: 2)
            guard let byte = UInt8(filtered[index..<next], radix: 16) else {
                throw LumixLabCodecError.invalidHexFingerprint
            }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    public static func uuidBytes(_ uuid: UUID) -> Data {
        withUnsafeBytes(of: uuid.uuid) { Data($0) }
    }

    public static func encodeAppUUID(_ uuid: UUID, key: Data) throws -> Data {
        try encode(uuidBytes(uuid), key: key)
    }

    public static func encodeFriendlyName(_ name: String, key: Data) throws -> Data {
        try encode(Data(name.utf8), key: key)
    }

    public static func appInfoData(version: String = LumixLabConstants.appInfoVersion) -> Data {
        let text = "LUMIX LUT Creators APP \(version)"
        var payload = Data(text.utf8.prefix(32))
        if payload.count < 32 {
            payload.append(Data(repeating: 0x00, count: 32 - payload.count))
        }
        return payload
    }

    /// Parses Panasonic manufacturer data (`0x003A` LE + 6-byte payload `[state, flag, token0..3]`).
    public static func parsePanasonicManufacturerData(
        _ data: Data?
    ) -> (isPanasonic: Bool, isPairingMode: Bool, stateByte: UInt8?, addressToken: String?) {
        guard let data, data.count >= 2 else {
            return (false, false, nil, nil)
        }
        let base = data.startIndex
        let companyID = UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
        guard companyID == LumixLabConstants.panasonicCompanyID else {
            return (false, false, nil, nil)
        }
        let payload = data.dropFirst(2)
        let stateByte = payload.first
        let isPairingMode = (stateByte == 0x03) || payload.contains(0x03)
        let token: String?
        if payload.count >= 6 {
            let suffix = Data(payload.dropFirst(2).prefix(4))
            token = hexString(suffix)
        } else {
            token = nil
        }
        return (true, isPairingMode, stateByte, token)
    }

    /// Strips the trailing `0x0A + 1-byte status code` Panasonic cameras often append to BLE Local Name.
    public static func cleanAdvertisedName(_ rawName: String?) -> String? {
        guard let rawName, !rawName.isEmpty else { return nil }
        var bytes = Array(rawName.utf8)
        if bytes.count >= 2, bytes[bytes.count - 2] == 0x0A {
            bytes.removeLast(2)
        }
        let decoded = String(bytes: bytes, encoding: .utf8) ?? rawName
        let cleaned = decoded
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Parses `SD_CARD_SLOTS_INFO` strings such as `"SD1,1,SD2,0"` or `"SD1,1,SD2,1"`.
    public static func parseSDCardSlots(_ raw: String) -> [LumixLabSDCardSlot] {
        let tokens = raw
            .split(separator: ",", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard tokens.count.isMultiple(of: 2) else { return [] }
        var slots: [LumixLabSDCardSlot] = []
        for idx in stride(from: 0, to: tokens.count, by: 2) {
            let flag = tokens[idx + 1]
            slots.append(
                LumixLabSDCardSlot(
                    name: tokens[idx].uppercased(),
                    isInserted: flag == "1" || flag.lowercased() == "true"
                )
            )
        }
        return slots
    }

    public static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined()
    }

    /// Parses camera capture timestamps (`DateWithMs` = `yyyyMMddHHmmssSSS`, or `Date` = `yyyy-MM-dd HH:mm:ss` / `yyyyMMddHHmmss`).
    public static func parseCaptureDate(dateWithMs: String?, date: String?) -> Date? {
        if let raw = dateWithMs?.trimmingCharacters(in: .whitespacesAndNewlines),
           raw.count >= 14,
           let parsed = parseCompactTimestamp(raw) {
            return parsed
        }
        if let raw = date?.trimmingCharacters(in: .whitespacesAndNewlines) {
            let digits = raw.filter(\.isNumber)
            if digits.count >= 14, let parsed = parseCompactTimestamp(digits) {
                return parsed
            }
        }
        return nil
    }

    private static func parseCompactTimestamp(_ digits: String) -> Date? {
        let chars = Array(digits)
        guard chars.count >= 14 else { return nil }
        func sliceInt(_ start: Int, _ len: Int) -> Int? {
            guard start + len <= chars.count else { return nil }
            return Int(String(chars[start..<(start + len)]))
        }
        guard let year = sliceInt(0, 4),
              let month = sliceInt(4, 2),
              let day = sliceInt(6, 2),
              let hour = sliceInt(8, 2),
              let minute = sliceInt(10, 2),
              let second = sliceInt(12, 2),
              (1990...2100).contains(year),
              (1...12).contains(month),
              (1...31).contains(day) else {
            return nil
        }
        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.timeZone = TimeZone.current
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        if let ms = sliceInt(14, 3) {
            comps.nanosecond = ms * 1_000_000
        }
        return comps.date
    }
}

// MARK: - HTTPS JSON API Models (LUMIX Lab 3.1.0)

public enum LumixLabMediaType: Int, Codable, Sendable, Equatable {
    case raw = 1
    case jpeg = 2
    case rawPlusJPEG = 3
    case mp4 = 4
    case mov = 5
    case heif = 6
    case rawPlusHEIF = 7

    public var photoFormat: PhotoMediaFormat {
        switch self {
        case .raw: return .raw
        case .jpeg, .heif: return .jpg
        case .rawPlusJPEG, .rawPlusHEIF: return .rawPlusJpg
        case .mp4, .mov: return .video
        }
    }

    public var fileExtension: String {
        switch self {
        case .raw, .rawPlusJPEG, .rawPlusHEIF: return "RW2"
        case .jpeg: return "JPG"
        case .heif: return "HIF"
        case .mp4: return "MP4"
        case .mov: return "MOV"
        }
    }
}

public enum LumixLabImageSize: Int, Codable, Sendable {
    case original = 1
    case compressed = 2
}

public struct LumixLabAuthRequest: Codable, Sendable {
    public let appInfo: String
    public let uuid: String
    public let friendlyName: String

    enum CodingKeys: String, CodingKey {
        case appInfo = "AppInfo"
        case uuid = "Uuid"
        case friendlyName = "FriendlyName"
    }
}

public struct LumixLabResponseHeader: Codable, Sendable, Equatable {
    public let responseCode: Int?
    public let messages: String?

    enum CodingKeys: String, CodingKey {
        case responseCode = "ResponseCode"
        case messages = "Messages"
    }
}

public struct LumixLabAuthData: Codable, Sendable, Equatable {
    public let authToken: String?

    enum CodingKeys: String, CodingKey {
        case authToken = "AuthToken"
    }
}

public struct LumixLabAuthResponse: Codable, Sendable, Equatable {
    public let header: LumixLabResponseHeader?
    public let data: LumixLabAuthData?

    enum CodingKeys: String, CodingKey {
        case header = "Header"
        case data = "Data"
    }
}

public struct LumixLabCurrentSDRequest: Codable, Sendable {
    public let currentSD: String

    enum CodingKeys: String, CodingKey {
        case currentSD = "CurrentSd"
    }
}

public struct LumixLabCurrentSDData: Codable, Sendable, Equatable {
    public let result: Int?

    enum CodingKeys: String, CodingKey {
        case result = "Result"
    }
}

public struct LumixLabCurrentSDResponse: Codable, Sendable, Equatable {
    public let header: LumixLabResponseHeader?
    public let data: LumixLabCurrentSDData?

    enum CodingKeys: String, CodingKey {
        case header = "Header"
        case data = "Data"
    }
}

public struct LumixLabCountRequest: Codable, Sendable {
    public let rating: String?
    public let date: String?

    enum CodingKeys: String, CodingKey {
        case rating = "Rating"
        case date = "Date"
    }
}

public struct LumixLabCountData: Codable, Sendable, Equatable {
    public let count: Int?

    enum CodingKeys: String, CodingKey {
        case count = "Count"
    }
}

public struct LumixLabCountResponse: Codable, Sendable, Equatable {
    public let header: LumixLabResponseHeader?
    public let data: LumixLabCountData?

    enum CodingKeys: String, CodingKey {
        case header = "Header"
        case data = "Data"
    }
}

public struct LumixLabGalleryInfoRequest: Codable, Sendable {
    public let startIndex: Int
    public let limit: Int
    public let rating: String?
    public let date: String?

    enum CodingKeys: String, CodingKey {
        case startIndex = "StartIndex"
        case limit = "Limit"
        case rating = "Rating"
        case date = "Date"
    }
}

public struct LumixLabGalleryItem: Codable, Sendable, Equatable {
    public let imageID: String
    public let fileName: String?
    public let type: Int?
    public let fileSize: Int?
    public let rawSize: Int?
    public let rating: Int?
    public let date: String?
    public let dateWithMs: String?
    public let burstCount: Int?
    public let burstType: Int?
    public let burstID: String?
    public let thumbnailCategory: Int?
    public let orientation: Int?
    public let resolution: String?
    public let photoStyle: String?
    public let realTimeLutName: String?
    public let durationText: String?

    enum CodingKeys: String, CodingKey {
        case imageID = "ImageId"
        case originalFileName = "OriginalFileName"
        case legacyFileName = "FileName"
        case type = "Type"
        case size = "Size"
        case legacyFileSize = "FileSize"
        case rawSize = "RawSize"
        case rating = "Rating"
        case date = "Date"
        case dateWithMs = "DateWithMs"
        case burstCount = "BurstCount"
        case burstType = "BurstType"
        case burstID = "BurstId"
        case thumbnailCategory = "ThumbnailCategory"
        case orientation = "Orientation"
        case resolution = "Resolution"
        case photoStyle = "PhotoStyle"
        case realTimeLutName = "RealTimeLutName"
        case durationText = "Time"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        imageID = try c.decode(String.self, forKey: .imageID)
        fileName = try c.decodeIfPresent(String.self, forKey: .originalFileName)
            ?? c.decodeIfPresent(String.self, forKey: .legacyFileName)
        type = try c.decodeIfPresent(Int.self, forKey: .type)
        fileSize = try c.decodeIfPresent(Int.self, forKey: .size)
            ?? c.decodeIfPresent(Int.self, forKey: .legacyFileSize)
        rawSize = try c.decodeIfPresent(Int.self, forKey: .rawSize)
        rating = try c.decodeIfPresent(Int.self, forKey: .rating)
        date = try c.decodeIfPresent(String.self, forKey: .date)
        dateWithMs = try c.decodeIfPresent(String.self, forKey: .dateWithMs)
        burstCount = try c.decodeIfPresent(Int.self, forKey: .burstCount)
        burstType = try c.decodeIfPresent(Int.self, forKey: .burstType)
        burstID = try c.decodeIfPresent(String.self, forKey: .burstID)
        thumbnailCategory = try c.decodeIfPresent(Int.self, forKey: .thumbnailCategory)
        orientation = try c.decodeIfPresent(Int.self, forKey: .orientation)
        resolution = try c.decodeIfPresent(String.self, forKey: .resolution)
        photoStyle = try c.decodeIfPresent(String.self, forKey: .photoStyle)
        realTimeLutName = try c.decodeIfPresent(String.self, forKey: .realTimeLutName)
        durationText = try c.decodeIfPresent(String.self, forKey: .durationText)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(imageID, forKey: .imageID)
        try c.encodeIfPresent(fileName, forKey: .originalFileName)
        try c.encodeIfPresent(type, forKey: .type)
        try c.encodeIfPresent(fileSize, forKey: .size)
        try c.encodeIfPresent(rawSize, forKey: .rawSize)
        try c.encodeIfPresent(rating, forKey: .rating)
        try c.encodeIfPresent(date, forKey: .date)
        try c.encodeIfPresent(dateWithMs, forKey: .dateWithMs)
        try c.encodeIfPresent(burstCount, forKey: .burstCount)
        try c.encodeIfPresent(burstType, forKey: .burstType)
        try c.encodeIfPresent(burstID, forKey: .burstID)
        try c.encodeIfPresent(thumbnailCategory, forKey: .thumbnailCategory)
        try c.encodeIfPresent(orientation, forKey: .orientation)
        try c.encodeIfPresent(resolution, forKey: .resolution)
        try c.encodeIfPresent(photoStyle, forKey: .photoStyle)
        try c.encodeIfPresent(realTimeLutName, forKey: .realTimeLutName)
        try c.encodeIfPresent(durationText, forKey: .durationText)
    }

    public var mediaType: LumixLabMediaType {
        type.flatMap(LumixLabMediaType.init(rawValue:)) ?? .jpeg
    }

    public var effectiveBurstID: String? {
        let isBurstGroup = ((burstCount ?? 0) > 1) || ((burstType ?? 0) > 0)
        guard isBurstGroup,
              let trimmed = burstID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.contains(where: { $0 != "0" }) else {
            return nil
        }
        return trimmed
    }

    /// Converts a LUMIX Lab gallery JSON record into LumixFast's unified `CameraPhotoItem`.
    public func toCameraPhotoItem() -> CameraPhotoItem {
        let kind = mediaType
        let format = kind.photoFormat
        let rawName = (fileName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
        let baseName: String
        if let rawName {
            let stripped = (rawName as NSString).deletingPathExtension
            baseName = stripped.isEmpty ? rawName : stripped
        } else {
            baseName = "LUMIX_\(imageID)"
        }

        let jpgExt = (kind == .heif || kind == .rawPlusHEIF) ? "HIF" : "JPG"
        let jpgFilename = "\(baseName).\(jpgExt)"
        let rawFilename = "\(baseName).RW2"
        let videoExt = (kind == .mp4) ? "MP4" : "MOV"
        let videoFilename = "\(baseName).\(videoExt)"

        let mainBytes = Int64(max(0, fileSize ?? 0))
        let rawBytes = Int64(max(0, rawSize ?? (kind == .raw ? (fileSize ?? 0) : 0)))

        var jpgRes: PhotoResource?
        var rawRes: PhotoResource?
        var videoRes: PhotoResource?

        switch kind {
        case .jpeg, .heif:
            jpgRes = PhotoResource(
                filename: rawName ?? jpgFilename,
                fileSize: mainBytes,
                mimeType: (kind == .heif) ? "image/heif" : "image/jpeg",
                itemIdentifier: imageID
            )
        case .raw:
            rawRes = PhotoResource(
                filename: rawName ?? rawFilename,
                fileSize: rawBytes,
                mimeType: "image/x-panasonic-rw2",
                itemIdentifier: imageID
            )
        case .rawPlusJPEG, .rawPlusHEIF:
            jpgRes = PhotoResource(
                filename: jpgFilename,
                fileSize: mainBytes,
                mimeType: (kind == .rawPlusHEIF) ? "image/heif" : "image/jpeg",
                itemIdentifier: imageID
            )
            rawRes = PhotoResource(
                filename: rawFilename,
                fileSize: rawBytes,
                mimeType: "image/x-panasonic-rw2",
                itemIdentifier: imageID
            )
        case .mp4, .mov:
            videoRes = PhotoResource(
                filename: rawName ?? videoFilename,
                fileSize: mainBytes,
                mimeType: (kind == .mp4) ? "video/mp4" : "video/quicktime",
                itemIdentifier: imageID
            )
        }

        let primaryFilename: String
        switch format {
        case .jpg, .rawPlusJpg: primaryFilename = jpgRes?.filename ?? jpgFilename
        case .raw: primaryFilename = rawRes?.filename ?? rawFilename
        case .video: primaryFilename = videoRes?.filename ?? videoFilename
        }

        let captureDate = LumixLabCodec.parseCaptureDate(dateWithMs: dateWithMs, date: date)
        let thumbRes = PhotoResource(filename: "TN_\(baseName).JPG", itemIdentifier: imageID)
        let previewRes = PhotoResource(filename: "PV_\(baseName).JPG", itemIdentifier: imageID)

        return CameraPhotoItem(
            id: "lab:\(imageID)",
            title: baseName,
            primaryFilename: primaryFilename,
            captureDate: captureDate,
            format: format,
            linkType: .wifi,
            jpgResource: jpgRes,
            rawResource: rawRes,
            thumbnailResource: thumbRes,
            previewResource: previewRes,
            videoResource: videoRes,
            durationText: MediaDurationFormatter.normalizeCameraText(durationText)
        )
    }
}

public struct LumixLabGalleryData: Codable, Sendable, Equatable {
    public let dataList: [LumixLabGalleryItem]?
    public let totalCount: Int?

    enum CodingKeys: String, CodingKey {
        case dataList = "DataList"
        case totalCount = "TotalCount"
    }
}

public struct LumixLabGalleryResponse: Codable, Sendable, Equatable {
    public let header: LumixLabResponseHeader?
    public let data: LumixLabGalleryData?

    enum CodingKeys: String, CodingKey {
        case header = "Header"
        case data = "Data"
    }
}

public struct LumixLabThumbnailRequest: Codable, Sendable {
    public let imageID: String
    public let thumbnailCategory: Int
    /// Must be `nil` for main gallery grid items (passing `BurstId` on non-burst requests causes the camera to hang!).
    public let burstID: String?

    enum CodingKeys: String, CodingKey {
        case imageID = "ImageId"
        case thumbnailCategory = "ThumbnailCategory"
        case burstID = "BurstId"
    }
}

public struct LumixLabImageRequest: Codable, Sendable {
    public let imageID: String
    public let type: Int
    public let imageSize: Int
    public let burstID: String?

    enum CodingKeys: String, CodingKey {
        case imageID = "ImageId"
        case type = "Type"
        case imageSize = "ImageSize"
        case burstID = "BurstId"
    }
}

public struct LumixLabCommandRequest: Codable, Sendable {
    public let command: String

    enum CodingKeys: String, CodingKey {
        case command = "Command"
    }
}

public struct LumixLabEmptyResponse: Codable, Sendable, Equatable {
    public let header: LumixLabResponseHeader?

    enum CodingKeys: String, CodingKey {
        case header = "Header"
    }
}
