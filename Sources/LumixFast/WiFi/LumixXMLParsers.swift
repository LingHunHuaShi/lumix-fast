import Foundation

// MARK: - DDD (Device Description Document)

public struct LumixDDDInfo: Sendable {
    public let friendlyName: String
    public let modelNumber: String
    public let firmwareVersion: String?
    public let camCapability: String?
    public let cdsControlURL: URL

    /// True when the camera requires encrypted handshake (`req_acc_g` -> `req_acc_e`).
    public var requiresEncryptedHandshake: Bool {
        guard let cap = camCapability?.trimmingCharacters(in: .whitespacesAndNewlines), !cap.isEmpty else {
            return false
        }
        return cap.hasSuffix("1")
    }
}

public final class LumixDDDParser: NSObject, XMLParserDelegate {
    private let baseURL: URL
    private var currentElement = ""
    private var currentText = ""

    private var friendlyName = ""
    private var modelNumber = ""
    private var firmwareVersion: String?
    private var camCapability: String?

    private var insideService = false
    private var currentServiceType = ""
    private var currentControlURL = ""
    private var foundCDSControlURL: String?

    private init(baseURL: URL) {
        self.baseURL = baseURL
    }

    public static func parse(data: Data, cameraHost: String) -> LumixDDDInfo {
        let baseURL = URL(string: "http://\(cameraHost):60606")!
        let delegate = LumixDDDParser(baseURL: baseURL)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        parser.parse()

        let resolvedControlURL: URL
        if let raw = delegate.foundCDSControlURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let url = URL(string: raw, relativeTo: baseURL)?.absoluteURL {
            resolvedControlURL = url
        } else {
            resolvedControlURL = URL(string: "http://\(cameraHost):60606/Server0/CDS_control")!
        }

        return LumixDDDInfo(
            friendlyName: delegate.friendlyName.isEmpty ? "LUMIX" : delegate.friendlyName,
            modelNumber: delegate.modelNumber.isEmpty ? "LUMIX Camera" : delegate.modelNumber,
            firmwareVersion: delegate.firmwareVersion,
            camCapability: delegate.camCapability,
            cdsControlURL: resolvedControlURL
        )
    }

    public func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = Self.localName(elementName)
        currentElement = local
        currentText = ""
        if local == "service" {
            insideService = true
            currentServiceType = ""
            currentControlURL = ""
        }
    }

    public func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText.append(string)
    }

    public func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = Self.localName(elementName)
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        if insideService {
            if local == "serviceType" {
                currentServiceType = trimmed
            } else if local == "controlURL" {
                currentControlURL = trimmed
            } else if local == "service" {
                if currentServiceType.contains("ContentDirectory"), !currentControlURL.isEmpty {
                    foundCDSControlURL = currentControlURL
                }
                insideService = false
            }
        } else {
            switch local {
            case "friendlyName":
                if friendlyName.isEmpty { friendlyName = trimmed }
            case "modelNumber":
                if modelNumber.isEmpty { modelNumber = trimmed }
            case "X_FirmVersion":
                firmwareVersion = trimmed
            case "X_CamCapability":
                camCapability = trimmed
            default:
                break
            }
        }
        currentText = ""
    }

    private static func localName(_ raw: String) -> String {
        if let idx = raw.lastIndex(of: ":") {
            return String(raw[raw.index(after: idx)...])
        }
        return raw
    }
}

// MARK: - cam.cgi XML Reply / State / ContentInfo

public struct LumixStateInfo: Sendable {
    public let result: String
    public let battery: String?
    public let batteryPercent: Int?
    public let camMode: String?
    public let sd1Memory: String?
    public let sd2Memory: String?
    public let currentSD: SDSlot?
    public let sd1Full: Bool
    public let sd2Full: Bool
    public let temperature: String?

    public var isOK: Bool { result.lowercased() == "ok" }
    public var sd1Inserted: Bool { sd1Memory?.lowercased() == "set" }
    public var sd2Inserted: Bool { sd2Memory?.lowercased() == "set" }

    public var displayBattery: String? {
        if let pct = batteryPercent, pct >= 0 {
            return "\(pct)%"
        }
        return battery
    }
}

public struct LumixContentInfo: Sendable {
    public let result: String
    public let currentPosition: Int
    public let totalContentNumber: Int
    public let contentNumber: Int
}

public final class LumixCamXMLParser: NSObject, XMLParserDelegate {
    private var values: [String: String] = [:]
    private var currentText = ""

    public static func parseDictionary(data: Data) -> [String: String] {
        let delegate = LumixCamXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.values
    }

    public static func parseState(data: Data) -> LumixStateInfo {
        let dict = parseDictionary(data: data)
        let slot: SDSlot?
        switch dict["current_sd"]?.lowercased() {
        case "sd1": slot = .sd1
        case "sd2": slot = .sd2
        default: slot = nil
        }
        return LumixStateInfo(
            result: dict["result"] ?? "",
            battery: dict["batt"],
            batteryPercent: dict["batt_per"].flatMap(Int.init),
            camMode: dict["cammode"],
            sd1Memory: dict["sd_memory"],
            sd2Memory: dict["sd2_memory"],
            currentSD: slot,
            sd1Full: dict["sd_full"]?.lowercased() == "true",
            sd2Full: dict["sd2_full"]?.lowercased() == "true",
            temperature: dict["temperature"]
        )
    }

    public static func parseContentInfo(data: Data) -> LumixContentInfo {
        let dict = parseDictionary(data: data)
        return LumixContentInfo(
            result: dict["result"] ?? "",
            currentPosition: Int(dict["current_position"] ?? "") ?? 0,
            totalContentNumber: Int(dict["total_content_number"] ?? "") ?? 0,
            contentNumber: Int(dict["content_number"] ?? "") ?? 0
        )
    }

    public func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentText = ""
    }

    public func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText.append(string)
    }

    public func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            values[elementName] = trimmed
        }
        currentText = ""
    }
}

// MARK: - SOAP BrowseResponse & DIDL-Lite Parser

public struct LumixBrowseContainer: Sendable {
    public let id: String
    public let title: String
    public let childCount: Int
}

public struct LumixBrowsePage: Sendable {
    public let numberReturned: Int
    public let totalMatches: Int
    public let containers: [LumixBrowseContainer]
    public let items: [CameraPhotoItem]
}

public enum LumixBrowseParser {
    public static func parseSOAPResponse(_ data: Data) throws -> LumixBrowsePage {
        let soapDelegate = SOAPEnvelopeDelegate()
        let soapParser = XMLParser(data: data)
        soapParser.shouldProcessNamespaces = true
        soapParser.delegate = soapDelegate
        guard soapParser.parse() else {
            let reason = soapParser.parserError?.localizedDescription ?? "Unknown SOAP XML error"
            throw CameraSourceError.protocolError(L10n.tr("error.xml.soap_failed", reason))
        }

        let didlString = soapDelegate.resultXML.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !didlString.isEmpty, let didlData = didlString.data(using: .utf8) else {
            return LumixBrowsePage(
                numberReturned: soapDelegate.numberReturned,
                totalMatches: soapDelegate.totalMatches,
                containers: [],
                items: []
            )
        }

        let didlDelegate = DIDLLiteDelegate()
        let didlParser = XMLParser(data: didlData)
        didlParser.shouldProcessNamespaces = true
        didlParser.delegate = didlDelegate
        guard didlParser.parse() else {
            let reason = didlParser.parserError?.localizedDescription ?? "Unknown DIDL XML error"
            throw CameraSourceError.protocolError(L10n.tr("error.xml.didl_failed", reason))
        }

        return LumixBrowsePage(
            numberReturned: soapDelegate.numberReturned,
            totalMatches: soapDelegate.totalMatches,
            containers: didlDelegate.containers,
            items: didlDelegate.items
        )
    }

    /// Parses Panasonic Lumix `dc:date` strings, stripping invalid non-standard timezone offsets
    /// such as `+127:127` (e.g. `2026-10-02T12:05:38+127:127`) and interpreting them in local time.
    /// Zero-regex / zero-DateFormatter fast ASCII path for snappy large-catalog parsing.
    public static func parseLumixDate(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let bytes = Array(text.utf8)
        guard bytes.count >= 19 else { return nil }

        // Fast path: "YYYY-MM-DDTHH:MM:SS..."
        func digit(_ idx: Int) -> Int? {
            let b = bytes[idx]
            guard b >= 48 && b <= 57 else { return nil }
            return Int(b - 48)
        }
        func parse2(_ i: Int) -> Int? {
            guard let a = digit(i), let b = digit(i + 1) else { return nil }
            return a * 10 + b
        }
        func parse4(_ i: Int) -> Int? {
            guard let hi = parse2(i), let lo = parse2(i + 2) else { return nil }
            return hi * 100 + lo
        }

        guard bytes[4] == 45, bytes[7] == 45, // '-'
              (bytes[10] == 84 || bytes[10] == 32), // 'T' or ' '
              bytes[13] == 58, bytes[16] == 58, // ':'
              let year = parse4(0),
              let month = parse2(5),
              let day = parse2(8),
              let hour = parse2(11),
              let minute = parse2(14),
              let second = parse2(17) else {
            return nil
        }

        // Skip optional fractional seconds (e.g. ".123")
        var idx = 19
        if idx < bytes.count && bytes[idx] == 46 { // '.'
            idx += 1
            while idx < bytes.count && bytes[idx] >= 48 && bytes[idx] <= 57 {
                idx += 1
            }
        }

        var resolvedTZ = TimeZone.current
        if idx < bytes.count {
            let marker = bytes[idx]
            if marker == 90 || marker == 122 { // 'Z' or 'z'
                resolvedTZ = TimeZone(secondsFromGMT: 0) ?? .current
            } else if marker == 43 || marker == 45 { // '+' or '-'
                let sign = (marker == 45) ? -1 : 1
                var p = idx + 1
                var tzH = 0
                var hDigits = 0
                while p < bytes.count && bytes[p] >= 48 && bytes[p] <= 57 {
                    tzH = tzH * 10 + Int(bytes[p] - 48)
                    hDigits += 1
                    p += 1
                }
                if hDigits >= 2, p < bytes.count && bytes[p] == 58 { // ':'
                    p += 1
                    var tzM = 0
                    var mDigits = 0
                    while p < bytes.count && bytes[p] >= 48 && bytes[p] <= 57 {
                        tzM = tzM * 10 + Int(bytes[p] - 48)
                        mDigits += 1
                        p += 1
                    }
                    // Valid timezone offset (invalid ones like +127:127 fall back to local wall-clock time)
                    if mDigits == 2 && tzH <= 14 && tzM < 60,
                       let tz = TimeZone(secondsFromGMT: sign * (tzH * 3600 + tzM * 60)) {
                        resolvedTZ = tz
                    }
                }
            }
        }

        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.timeZone = resolvedTZ
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        return comps.date
    }

    /// Extracts `OriginalFileName='P1024250.RW2'` from `protocolInfo` if present (zero-regex fast scan).
    public static func extractOriginalFilename(from protocolInfo: String) -> String? {
        guard let markerRange = protocolInfo.range(of: "OriginalFileName=", options: .caseInsensitive) else {
            return nil
        }
        let remainder = protocolInfo[markerRange.upperBound...]
        guard let first = remainder.first else { return nil }
        let extracted: Substring
        if first == "'" || first == "\"" {
            let afterQuote = remainder.index(after: remainder.startIndex)
            guard let endQuote = remainder[afterQuote...].firstIndex(of: first) else { return nil }
            extracted = remainder[afterQuote..<endQuote]
        } else {
            let endIdx = remainder.firstIndex(where: { $0 == ";" || $0 == "," || $0.isWhitespace }) ?? remainder.endIndex
            extracted = remainder[..<endIdx]
        }
        let trimmed = extracted.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Extracts `PANASONIC.COM_PN=...` token from `protocolInfo` (zero-regex fast scan).
    public static func extractPanasonicProfile(from protocolInfo: String) -> String? {
        guard let markerRange = protocolInfo.range(of: "PANASONIC.COM_PN=", options: .caseInsensitive) else {
            return nil
        }
        let remainder = protocolInfo[markerRange.upperBound...]
        let endIdx = remainder.firstIndex(where: { $0 == ";" || $0 == "," || $0.isWhitespace }) ?? remainder.endIndex
        let token = remainder[..<endIdx].trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token.uppercased()
    }
}

private final class SOAPEnvelopeDelegate: NSObject, XMLParserDelegate {
    var numberReturned = 0
    var totalMatches = 0
    var resultXML = ""
    private var currentText = ""

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentText = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText.append(string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = elementName.components(separatedBy: ":").last ?? elementName
        switch local {
        case "Result":
            resultXML = currentText
        case "NumberReturned":
            numberReturned = Int(currentText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        case "TotalMatches":
            totalMatches = Int(currentText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        default:
            break
        }
        currentText = ""
    }
}

private final class DIDLLiteDelegate: NSObject, XMLParserDelegate {
    var containers: [LumixBrowseContainer] = []
    var items: [CameraPhotoItem] = []

    private var insideContainer = false
    private var containerID = ""
    private var containerChildCount = 0
    private var containerTitle = ""

    private var insideItem = false
    private var itemID = ""
    private var itemTitle = ""
    private var itemDateString: String?
    private var itemResources: [RawRes] = []

    private var currentResProtocolInfo = ""
    private var currentResSize: Int64 = 0
    private var currentResDuration: String?
    private var insideRes = false
    private var currentText = ""

    private struct RawRes {
        let urlString: String
        let protocolInfo: String
        let size: Int64
        let duration: String?
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = elementName.components(separatedBy: ":").last ?? elementName
        currentText = ""

        switch local {
        case "container":
            insideContainer = true
            containerID = attributeDict["id"] ?? ""
            containerChildCount = Int(attributeDict["childCount"] ?? "") ?? 0
            containerTitle = ""
        case "item":
            insideItem = true
            itemID = attributeDict["id"] ?? UUID().uuidString
            itemTitle = ""
            itemDateString = nil
            itemResources = []
        case "res":
            if insideItem {
                insideRes = true
                currentResProtocolInfo = attributeDict["protocolInfo"] ?? ""
                currentResSize = Int64(attributeDict["size"] ?? "") ?? 0
                currentResDuration = attributeDict["duration"]
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText.append(string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = elementName.components(separatedBy: ":").last ?? elementName
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        if insideContainer {
            if local == "title" {
                containerTitle = trimmed
            } else if local == "container" {
                containers.append(
                    LumixBrowseContainer(
                        id: containerID,
                        title: containerTitle.isEmpty ? containerID : containerTitle,
                        childCount: containerChildCount
                    )
                )
                insideContainer = false
            }
        } else if insideItem {
            switch local {
            case "title":
                itemTitle = trimmed
            case "date":
                itemDateString = trimmed
            case "res":
                if insideRes, !trimmed.isEmpty {
                    itemResources.append(
                        RawRes(
                            urlString: trimmed,
                            protocolInfo: currentResProtocolInfo,
                            size: currentResSize,
                            duration: currentResDuration
                        )
                    )
                }
                currentResDuration = nil
                insideRes = false
            case "item":
                if let built = buildPhotoItem() {
                    items.append(built)
                }
                insideItem = false
            default:
                break
            }
        }

        currentText = ""
    }

    private func buildPhotoItem() -> CameraPhotoItem? {
        var jpgRes: PhotoResource?
        var rawRes: PhotoResource?
        var thumbRes: PhotoResource?
        var previewRes: PhotoResource?
        var videoRes: PhotoResource?
        var videoDurationRaw: String?

        for raw in itemResources {
            if let dur = raw.duration, !dur.isEmpty, videoDurationRaw == nil {
                videoDurationRaw = dur
            }
            guard let url = URL(string: raw.urlString) else { continue }
            let profile = LumixBrowseParser.extractPanasonicProfile(from: raw.protocolInfo)
            let originalName = LumixBrowseParser.extractOriginalFilename(from: raw.protocolInfo)
            let urlFilename = url.lastPathComponent
            let resolvedFilename = originalName ?? urlFilename
            let ext = (resolvedFilename as NSString).pathExtension.uppercased()
            let urlPathUpper = url.lastPathComponent.uppercased()
            let protoUpper = raw.protocolInfo.uppercased()

            let resource = PhotoResource(
                url: url,
                filename: resolvedFilename,
                fileSize: raw.size,
                mimeType: extractMimeType(from: raw.protocolInfo),
                panasonicProfile: profile
            )

            // 1. Explicit Panasonic profiles
            if profile == "CAM_TN" || urlPathUpper.hasPrefix("DT") {
                thumbRes = resource
                continue
            }
            if profile == "CAM_LRGTN" || urlPathUpper.hasPrefix("DL") {
                previewRes = resource
                continue
            }
            if profile == "CAM_RAW_JPG" {
                jpgRes = resource
                continue
            }
            if profile == "CAM_RAW" {
                // Note: Pure RAW on Lumix cameras may have URL ending in .RAW, while OriginalFileName is P1024250.RW2!
                let fixedName: String
                if let originalName {
                    fixedName = originalName
                } else if ext == "RAW" {
                    fixedName = (resolvedFilename as NSString).deletingPathExtension + ".RW2"
                } else {
                    fixedName = resolvedFilename
                }
                rawRes = PhotoResource(
                    url: url,
                    filename: fixedName,
                    fileSize: raw.size,
                    mimeType: resource.mimeType,
                    panasonicProfile: profile
                )
                continue
            }

            // 2. Fallback classification for pure JPG, RAW without profile, or Video (MP4/MOV)
            if ext == "RW2" || ext == "RAW" || ext == "DNG" {
                rawRes = resource
            } else if ext == "MP4" || ext == "MOV" || protoUpper.contains("VIDEO/") || (profile?.contains("AVC") == true) {
                videoRes = resource
                if let dur = raw.duration, !dur.isEmpty {
                    videoDurationRaw = dur
                }
            } else if ext == "JPG" || ext == "JPEG" || protoUpper.contains("IMAGE/JPEG") {
                if protoUpper.contains("JPEG_TN") {
                    if thumbRes == nil { thumbRes = resource }
                } else if protoUpper.contains("JPEG_MED") {
                    if previewRes == nil { previewRes = resource }
                } else {
                    // Original full-res JPG (e.g. /DO*.JPG or CAM_ORG / JPEG_LRG)
                    if jpgRes == nil || resource.fileSize > (jpgRes?.fileSize ?? 0) {
                        jpgRes = resource
                    }
                }
            }
        }

        let format: PhotoMediaFormat
        if jpgRes != nil && rawRes != nil {
            format = .rawPlusJpg
        } else if rawRes != nil {
            format = .raw
        } else if jpgRes != nil {
            format = .jpg
        } else if videoRes != nil {
            format = .video
        } else {
            return nil
        }

        let primaryFilename = jpgRes?.filename
            ?? rawRes?.filename
            ?? videoRes?.filename
            ?? (itemTitle.isEmpty ? itemID : itemTitle)

        return CameraPhotoItem(
            id: itemID,
            title: itemTitle.isEmpty ? (primaryFilename as NSString).deletingPathExtension : itemTitle,
            primaryFilename: primaryFilename,
            captureDate: LumixBrowseParser.parseLumixDate(itemDateString),
            format: format,
            linkType: .wifi,
            jpgResource: jpgRes,
            rawResource: rawRes,
            thumbnailResource: thumbRes,
            previewResource: previewRes,
            videoResource: videoRes,
            durationText: (format == .video) ? MediaDurationFormatter.normalizeCameraText(videoDurationRaw) : nil
        )
    }

    private func extractMimeType(from protocolInfo: String) -> String? {
        // http-get:*:image/jpeg:...
        let parts = protocolInfo.split(separator: ":")
        guard parts.count >= 3 else { return nil }
        return String(parts[2]).split(separator: ";").first.map(String.init)
    }
}
