import Foundation
import UIKit

/// Identifies the physical transport used to connect to the Lumix camera or storage media.
public enum CameraLinkType: String, Sendable, CaseIterable {
    case wifi = "Wi-Fi 5GHz"
    case usbPTP = "USB 相机直连"
    case usbStorage = "USB 外置存储"

    public var shortLabel: String {
        switch self {
        case .wifi: return L10n.tr("link.wifi.short")
        case .usbPTP: return L10n.tr("link.usb_ptp.short")
        case .usbStorage: return L10n.tr("link.usb_storage.short")
        }
    }

    public var systemImageName: String {
        switch self {
        case .wifi: return "wifi"
        case .usbPTP: return "cable.connector"
        case .usbStorage: return "externaldrive.connected.to.line.below"
        }
    }
}

/// SD card slot identifier on dual-slot Lumix cameras.
public enum SDSlot: String, Sendable, CaseIterable {
    case sd1 = "sd1"
    case sd2 = "sd2"

    public var displayName: String {
        switch self {
        case .sd1: return L10n.tr("slot.sd1")
        case .sd2: return L10n.tr("slot.sd2")
        }
    }
}

/// Filter options shown in the gallery popup menu (paired with an independent "Unimported only" toggle).
public enum PhotoFilter: Int, Sendable, CaseIterable {
    case all = 0
    case raw = 1
    case jpeg = 2
    case video = 3

    public var title: String {
        switch self {
        case .all: return L10n.tr("filter.all")
        case .raw: return "RAW"
        case .jpeg: return "JPEG"
        case .video: return L10n.tr("filter.video")
        }
    }

    public var systemImage: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .raw: return "camera.aperture"
        case .jpeg: return "photo"
        case .video: return "video"
        }
    }
}

/// Media asset kind represented by a single gallery cell.
public enum PhotoMediaFormat: String, Sendable, Hashable {
    case jpg
    case raw
    case rawPlusJpg
    case video

    public var badgeText: String {
        switch self {
        case .jpg: return "JPEG"
        case .raw: return "RAW"
        case .rawPlusJpg: return "RAW+J"
        case .video: return L10n.tr("filter.video")
        }
    }

    /// Corner format badge shown over grid thumbnails (nil for plain JPEG and video, which uses a duration badge).
    public var gridBadgeText: String? {
        switch self {
        case .raw: return "RAW"
        case .rawPlusJpg: return "RAW+J"
        case .jpg, .video: return nil
        }
    }

    public var hasJPG: Bool {
        self == .jpg || self == .rawPlusJpg
    }

    public var hasRAW: Bool {
        self == .raw || self == .rawPlusJpg
    }
}

/// Shared duration formatting helper for camera and Photos library video items.
public enum MediaDurationFormatter {
    public static func format(seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    /// Normalizes camera strings like `"00:00:15"`, `"00:01:08"`, `"01:02:03"`, or `"15"` to concise `"0:15"` / `"1:08"`.
    public static func normalizeCameraText(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let rawParts = trimmed.split(separator: ":")
        if rawParts.count == 3,
           let h = Int(rawParts[0]),
           let m = Int(rawParts[1]),
           let s = Double(rawParts[2]) {
            let total = Double(h * 3600 + m * 60) + s
            return total > 0 ? format(seconds: total) : nil
        }
        if rawParts.count == 2,
           let m = Int(rawParts[0]),
           let s = Double(rawParts[1]) {
            let total = Double(m * 60) + s
            return total > 0 ? format(seconds: total) : nil
        }
        if let secs = Double(trimmed), secs > 0 {
            return format(seconds: secs)
        }
        return trimmed
    }
}

/// User-selected download format preference when importing RAW+JPG pairs.
public enum ImportFormatPreference: Int, Sendable, CaseIterable {
    case originalAll = 0
    case jpgOnly = 1
    case rawOnly = 2

    private static let defaultsKey = "com.lumixfast.transfer.importFormatPreference"

    public static func loadSaved() -> ImportFormatPreference {
        guard UserDefaults.standard.object(forKey: defaultsKey) != nil else {
            return .originalAll
        }
        let raw = UserDefaults.standard.integer(forKey: defaultsKey)
        return ImportFormatPreference(rawValue: raw) ?? .originalAll
    }

    public func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
    }

    public var title: String {
        switch self {
        case .originalAll: return L10n.tr("format.original_all")
        case .jpgOnly: return L10n.tr("format.jpg_only")
        case .rawOnly: return L10n.tr("format.raw_only")
        }
    }

    public var shortTitle: String {
        switch self {
        case .originalAll: return L10n.tr("format.original_short")
        case .jpgOnly: return L10n.tr("format.jpg_only")
        case .rawOnly: return L10n.tr("format.raw_only")
        }
    }
}

/// Resource descriptor for a single file (JPEG, RW2, thumbnail, preview, or video).
public struct PhotoResource: Sendable, Hashable {
    public let url: URL?
    public let filename: String
    public let fileSize: Int64
    public let mimeType: String?
    public let panasonicProfile: String?
    public let itemIdentifier: String?

    public init(
        url: URL? = nil,
        filename: String,
        fileSize: Int64 = 0,
        mimeType: String? = nil,
        panasonicProfile: String? = nil,
        itemIdentifier: String? = nil
    ) {
        self.url = url
        self.filename = filename
        self.fileSize = fileSize
        self.mimeType = mimeType
        self.panasonicProfile = panasonicProfile
        self.itemIdentifier = itemIdentifier
    }
}

/// Unified photo/media item across Wi-Fi UPnP, USB ImageCaptureCore, and USB External Storage.
public struct CameraPhotoItem: Sendable, Hashable {
    /// Stable ID within the current source session (e.g., UPnP item id, USB path, or IC file UUID).
    public let id: String
    /// Display title (e.g., "102-4249" or "P1024249").
    public let title: String
    /// Primary original filename (e.g., "P1024249.JPG" or "P1024250.RW2").
    public let primaryFilename: String
    /// Capture timestamp parsed from camera metadata (stripped of invalid `+127:127` timezone when applicable).
    public let captureDate: Date?
    /// Media format classification.
    public let format: PhotoMediaFormat
    /// Source transport type.
    public let linkType: CameraLinkType

    /// Original JPEG resource (present for `.jpg` and `.rawPlusJpg`).
    public let jpgResource: PhotoResource?
    /// Original RAW (.RW2) resource (present for `.raw` and `.rawPlusJpg`).
    public let rawResource: PhotoResource?
    /// Small grid thumbnail resource (`DT*.JPG` / `CAM_TN` on Wi-Fi).
    public let thumbnailResource: PhotoResource?
    /// Large preview resource (`DL*.JPG` / `CAM_LRGTN` on Wi-Fi).
    public let previewResource: PhotoResource?
    /// Optional video resource.
    public let videoResource: PhotoResource?
    /// Optional normalized video duration text (e.g., `"0:15"`).
    public let durationText: String?
    /// Stable cross-session fingerprint used to track whether this photo has already been imported.
    /// Uses normalized base filename + original sizes so Wi-Fi and USB share the exact same dedup key!
    public let dedupKey: String

    public init(
        id: String,
        title: String,
        primaryFilename: String,
        captureDate: Date?,
        format: PhotoMediaFormat,
        linkType: CameraLinkType,
        jpgResource: PhotoResource? = nil,
        rawResource: PhotoResource? = nil,
        thumbnailResource: PhotoResource? = nil,
        previewResource: PhotoResource? = nil,
        videoResource: PhotoResource? = nil,
        durationText: String? = nil
    ) {
        self.id = id
        self.title = title
        self.primaryFilename = primaryFilename
        self.captureDate = captureDate
        self.format = format
        self.linkType = linkType
        self.jpgResource = jpgResource
        self.rawResource = rawResource
        self.thumbnailResource = thumbnailResource
        self.previewResource = previewResource
        self.videoResource = videoResource
        self.durationText = durationText
        let baseName = (primaryFilename as NSString).deletingPathExtension.uppercased()
        let jpgSize = jpgResource?.fileSize ?? 0
        let rawSize = rawResource?.fileSize ?? 0
        let vidSize = videoResource?.fileSize ?? 0
        self.dedupKey = "\(baseName)|J:\(jpgSize)|R:\(rawSize)|V:\(vidSize)"
    }

    /// Total size in bytes across original files matching the chosen import preference.
    public func totalBytes(for preference: ImportFormatPreference = .originalAll) -> Int64 {
        switch preference {
        case .originalAll:
            return (jpgResource?.fileSize ?? 0) + (rawResource?.fileSize ?? 0) + (videoResource?.fileSize ?? 0)
        case .jpgOnly:
            return jpgResource?.fileSize ?? rawResource?.fileSize ?? videoResource?.fileSize ?? 0
        case .rawOnly:
            return rawResource?.fileSize ?? jpgResource?.fileSize ?? videoResource?.fileSize ?? 0
        }
    }
}

/// Camera device metadata & real-time telemetry.
public struct CameraDeviceStatus: Sendable, Equatable {
    public let linkType: CameraLinkType
    public let modelName: String
    public let friendlyName: String
    public let firmwareVersion: String?
    public let batteryText: String?
    public let currentSlot: SDSlot?
    public let sd1Inserted: Bool
    public let sd2Inserted: Bool
    public let totalContentCount: Int?
    public let endpointDescription: String

    public init(
        linkType: CameraLinkType,
        modelName: String,
        friendlyName: String,
        firmwareVersion: String? = nil,
        batteryText: String? = nil,
        currentSlot: SDSlot? = nil,
        sd1Inserted: Bool = true,
        sd2Inserted: Bool = false,
        totalContentCount: Int? = nil,
        endpointDescription: String = ""
    ) {
        self.linkType = linkType
        self.modelName = modelName
        self.friendlyName = friendlyName
        self.firmwareVersion = firmwareVersion
        self.batteryText = batteryText
        self.currentSlot = currentSlot
        self.sd1Inserted = sd1Inserted
        self.sd2Inserted = sd2Inserted
        self.totalContentCount = totalContentCount
        self.endpointDescription = endpointDescription
    }
}

/// High-level connection lifecycle state emitted by any `CameraPhotoSource`.
public enum CameraConnectionState: Sendable, Equatable {
    case disconnected(reason: String?)
    case discovering
    case connecting(detail: String)
    case awaitingCameraApproval(prompt: String)
    case connected(CameraDeviceStatus)
    case reconnecting(attempt: Int, reason: String)
    case error(String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var statusSummary: String {
        switch self {
        case .disconnected(let reason):
            return reason ?? L10n.tr("state.disconnected")
        case .discovering:
            return L10n.tr("state.discovering")
        case .connecting(let detail):
            return detail
        case .awaitingCameraApproval(let prompt):
            return prompt
        case .connected(let status):
            var parts = [status.friendlyName]
            if let fw = status.firmwareVersion, !fw.isEmpty {
                parts.append("v\(fw)")
            }
            if let batt = status.batteryText, !batt.isEmpty {
                parts.append(L10n.tr("state.battery", batt))
            }
            return parts.joined(separator: " · ")
        case .reconnecting(let attempt, _):
            return L10n.tr("state.reconnecting", attempt)
        case .error(let message):
            return L10n.tr("state.error", message)
        }
    }
}

/// Downloaded local temporary files ready to be committed into `PHPhotoLibrary`.
public struct DownloadedPhotoFiles: Sendable {
    public let item: CameraPhotoItem
    public let jpgFileURL: URL?
    public let jpgOriginalFilename: String?
    public let rawFileURL: URL?
    public let rawOriginalFilename: String?
    public let videoFileURL: URL?
    public let videoOriginalFilename: String?
    /// If true, importer may move/delete these temporary files after import; if false (e.g. external volume read-only), importer copies them safely.
    public let areTemporaryFiles: Bool

    public init(
        item: CameraPhotoItem,
        jpgFileURL: URL? = nil,
        jpgOriginalFilename: String? = nil,
        rawFileURL: URL? = nil,
        rawOriginalFilename: String? = nil,
        videoFileURL: URL? = nil,
        videoOriginalFilename: String? = nil,
        areTemporaryFiles: Bool = true
    ) {
        self.item = item
        self.jpgFileURL = jpgFileURL
        self.jpgOriginalFilename = jpgOriginalFilename
        self.rawFileURL = rawFileURL
        self.rawOriginalFilename = rawOriginalFilename
        self.videoFileURL = videoFileURL
        self.videoOriginalFilename = videoOriginalFilename
        self.areTemporaryFiles = areTemporaryFiles
    }
}

/// Real-time batch transfer progress reported to the UI.
public struct TransferProgressSnapshot: Sendable {
    public let completedItems: Int
    public let totalItems: Int
    public let bytesTransferred: Int64
    public let totalBytes: Int64
    public let currentSpeedBytesPerSecond: Double
    public let currentFilename: String
    public let failedCount: Int
    public let allItemSizesKnown: Bool

    public init(
        completedItems: Int,
        totalItems: Int,
        bytesTransferred: Int64,
        totalBytes: Int64,
        currentSpeedBytesPerSecond: Double,
        currentFilename: String,
        failedCount: Int,
        allItemSizesKnown: Bool = true
    ) {
        self.completedItems = completedItems
        self.totalItems = totalItems
        self.bytesTransferred = bytesTransferred
        self.totalBytes = totalBytes
        self.currentSpeedBytesPerSecond = currentSpeedBytesPerSecond
        self.currentFilename = currentFilename
        self.failedCount = failedCount
        self.allItemSizesKnown = allItemSizesKnown
    }

    public var fractionCompleted: Double {
        if allItemSizesKnown && totalBytes > 0 {
            return min(1.0, max(0.0, Double(bytesTransferred) / Double(totalBytes)))
        }
        guard totalItems > 0 else { return 0 }
        return min(1.0, max(0.0, Double(completedItems + failedCount) / Double(totalItems)))
    }

    public var formattedSpeed: String {
        let mbps = currentSpeedBytesPerSecond / (1024.0 * 1024.0)
        if mbps >= 100 {
            return String(format: "%.0f MB/s", mbps)
        } else if mbps >= 10 {
            return String(format: "%.1f MB/s", mbps)
        } else {
            return String(format: "%.2f MB/s", mbps)
        }
    }

    public var formattedETAText: String? {
        guard currentSpeedBytesPerSecond > 64 * 1024 else { return nil }
        let remainingBytes: Double
        let done = completedItems + failedCount
        if allItemSizesKnown && totalBytes > bytesTransferred {
            remainingBytes = Double(totalBytes - bytesTransferred)
        } else if done > 0 && totalItems > done && bytesTransferred > 0 {
            let avg = Double(bytesTransferred) / Double(done)
            remainingBytes = avg * Double(totalItems - done)
        } else {
            return nil
        }
        let sec = remainingBytes / currentSpeedBytesPerSecond
        guard sec >= 1.0 && sec < 36000 else { return nil }
        if sec < 60 {
            return "~\(max(1, Int(sec.rounded())))s"
        }
        return "~\(MediaDurationFormatter.format(seconds: sec))"
    }
}

/// Two-tier thumbnail & preview resolution policy:
/// - Tier 1 (`listMaxPixelSize = 360`): Crisp grid thumbnail size tuned for 4-column/8-column gallery density.
///   On Wi-Fi this maps to Lumix cameras' native `DT*.JPG` (`CAM_TN`, 160x120) or Lab thumbnail (up to 320px).
///   On USB this extracts a crisp 360px downsample from the embedded RW2 `0x002E` preview or JPG DCT header.
/// - Tier 2 (`previewMaxPixelSize = 1440`): Larger screen-fit preview strictly for full-screen preview.
///   On Wi-Fi this maps to Lumix cameras' native `DL*.JPG` (`CAM_LRGTN`, ~1600x1066, ~80-150 KB).
///   Full-resolution originals (`DO*.JPG` / `DO*.RW2`) are ONLY fetched when the user taps Import.
public enum ThumbnailTier {
    public static let listMaxPixelSize: Int = 360
    public static let previewMaxPixelSize: Int = 1440
}

/// Non-blocking catalog loading status reported by a `CameraPhotoSource` while fetching the initial
/// batch or streaming remaining older pages in the background.
public struct CatalogLoadingProgress: Sendable, Equatable {
    public let isLoading: Bool
    public let loadedCount: Int
    public let totalCount: Int?
    public let message: String?

    public init(isLoading: Bool, loadedCount: Int = 0, totalCount: Int? = nil, message: String? = nil) {
        self.isLoading = isLoading
        self.loadedCount = loadedCount
        self.totalCount = totalCount
        self.message = message
    }

    public static let idle = CatalogLoadingProgress(isLoading: false, loadedCount: 0, totalCount: nil, message: nil)
}

/// Unified abstraction over Wi-Fi 5GHz, USB PTP (ImageCaptureCore), and USB External Storage.
public protocol CameraPhotoSource: AnyObject, Sendable {
    var linkType: CameraLinkType { get }
    var currentState: CameraConnectionState { get async }
    var onStateChange: (@Sendable (CameraConnectionState) -> Void)? { get set }
    var onItemsUpdated: (@Sendable ([CameraPhotoItem]) -> Void)? { get set }
    var onLoadingProgress: (@Sendable (CatalogLoadingProgress) -> Void)? { get set }

    var optimalTransferConcurrency: Int { get }

    func connect() async throws
    func disconnect() async
    func refreshPhotoList() async throws -> [CameraPhotoItem]
    func switchSDSlot(_ slot: SDSlot) async throws
    func loadThumbnailData(for item: CameraPhotoItem, highPriority: Bool) async throws -> Data
    func loadPreviewData(for item: CameraPhotoItem) async throws -> Data
    func loadThumbnailImage(for item: CameraPhotoItem, highPriority: Bool) async throws -> UIImage
    func loadPreviewImage(for item: CameraPhotoItem) async throws -> UIImage
    func loadPreviewImage(for item: CameraPhotoItem, priority: CameraWorkPriority) async throws -> UIImage
    func setPreviewPriorityActive(_ active: Bool)
    @discardableResult
    func beginDemand(_ kind: CameraDemandKind) -> UUID
    func endDemand(_ token: UUID)
    func downloadOriginalFiles(
        for item: CameraPhotoItem,
        preference: ImportFormatPreference,
        onBytesProgress: (@Sendable (Int64) -> Void)?
    ) async throws -> DownloadedPhotoFiles
}

public extension CameraPhotoSource {
    var optimalTransferConcurrency: Int {
        switch linkType {
        case .wifi: return 2
        case .usbPTP, .usbStorage: return 1
        }
    }

    func loadThumbnailData(for item: CameraPhotoItem) async throws -> Data {
        try await loadThumbnailData(for: item, highPriority: true)
    }

    func loadThumbnailImage(for item: CameraPhotoItem, highPriority: Bool) async throws -> UIImage {
        let data = try await loadThumbnailData(for: item, highPriority: highPriority)
        let img = await Task.detached(priority: highPriority ? .userInitiated : .utility) {
            ImageThumbnailCache.decodeImage(from: data, maxPixelSize: ThumbnailTier.listMaxPixelSize)
        }.value
        guard let img else { throw CameraSourceError.resourceUnavailable(item.primaryFilename) }
        return img
    }

    func loadPreviewImage(for item: CameraPhotoItem) async throws -> UIImage {
        try await loadPreviewImage(for: item, priority: .activePreview)
    }

    func loadPreviewImage(for item: CameraPhotoItem, priority: CameraWorkPriority) async throws -> UIImage {
        let data = try await loadPreviewData(for: item)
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

    func setPreviewPriorityActive(_ active: Bool) {}

    @discardableResult
    func beginDemand(_ kind: CameraDemandKind) -> UUID {
        if kind == .preview || kind == .transfer {
            setPreviewPriorityActive(true)
        }
        return UUID()
    }

    func endDemand(_ token: UUID) {
        setPreviewPriorityActive(false)
    }
}

public enum CameraSourceError: LocalizedError, Sendable {
    case notConnected
    case invalidEndpoint(String)
    case handshakeFailed(String)
    case userRejectedOnCamera
    case handshakeTimedOut
    case protocolError(String)
    case unsupportedOperation(String)
    case resourceUnavailable(String)
    case downloadFailed(String)
    case photoLibraryDenied
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return L10n.tr("error.not_connected")
        case .invalidEndpoint(let host):
            return L10n.tr("error.invalid_endpoint", host)
        case .handshakeFailed(let detail):
            return L10n.tr("error.handshake_failed", detail)
        case .userRejectedOnCamera:
            return L10n.tr("error.user_rejected")
        case .handshakeTimedOut:
            return L10n.tr("error.handshake_timeout")
        case .protocolError(let detail):
            return L10n.tr("error.protocol", detail)
        case .unsupportedOperation(let detail):
            return L10n.tr("error.unsupported", detail)
        case .resourceUnavailable(let name):
            return L10n.tr("error.resource_unavailable", name)
        case .downloadFailed(let detail):
            return L10n.tr("error.download_failed", detail)
        case .photoLibraryDenied:
            return L10n.tr("error.photo_library_denied")
        case .cancelled:
            return L10n.tr("error.cancelled")
        }
    }
}
