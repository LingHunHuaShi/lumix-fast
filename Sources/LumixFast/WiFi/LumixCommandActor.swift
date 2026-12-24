import Foundation

/// Serialized actor responsible for ALL `/cam.cgi` control calls and UPnP SOAP Browse requests.
/// Enforces the Panasonic Lumix invariant: NEVER send two `/cam.cgi` requests concurrently.
public actor LumixCommandActor {
    private let session: URLSession
    private let cdsSession: URLSession
    private var sessionID: String?
    private var lastCameraHost: String?

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 1
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 15
        config.waitsForConnectivity = false
        config.httpShouldUsePipelining = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpAdditionalHeaders = ["Connection": "close"]
        self.session = URLSession(configuration: config)

        let cdsConfig = URLSessionConfiguration.ephemeral
        cdsConfig.httpMaximumConnectionsPerHost = 2
        cdsConfig.timeoutIntervalForRequest = 12
        cdsConfig.timeoutIntervalForResource = 20
        cdsConfig.waitsForConnectivity = false
        cdsConfig.httpShouldUsePipelining = false
        cdsConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        cdsConfig.httpAdditionalHeaders = ["Connection": "close"]
        self.cdsSession = URLSession(configuration: cdsConfig)
    }

    public func resetSession() {
        sessionID = nil
    }

    public func currentSessionID() -> String? {
        sessionID
    }

    // MARK: - Step 1: DDD

    public func fetchDDD(dddURL: URL, cameraHost: String) async throws -> LumixDDDInfo {
        lastCameraHost = cameraHost
        var request = URLRequest(url: dddURL)
        request.timeoutInterval = 5
        request.setValue("LUMIX Sync", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw CameraSourceError.protocolError(L10n.tr("error.wifi.ddd_http", code))
        }
        let info = LumixDDDParser.parse(data: data, cameraHost: cameraHost)
        DebugLogger.shared.info(
            "WiFi",
            "DDD: model=\(info.modelNumber) friendly=\(info.friendlyName) fw=\(info.firmwareVersion ?? "?") cap=\(info.camCapability ?? "none") cds=\(info.cdsControlURL.absoluteString)"
        )
        return info
    }

    // MARK: - Step 2: Handshake (Encrypted req_acc_g/req_acc_e + Plain Fallback)

    public func handshake(
        cameraHost: String,
        requiresEncryption: Bool,
        clientUUID: String,
        deviceName: String,
        onAwaitingApproval: @escaping @Sendable () -> Void
    ) async throws -> String {
        sessionID = nil
        if requiresEncryption {
            return try await encryptedHandshake(
                cameraHost: cameraHost,
                clientUUID: clientUUID,
                deviceName: deviceName,
                onAwaitingApproval: onAwaitingApproval
            )
        } else {
            return try await plainHandshake(
                cameraHost: cameraHost,
                clientUUID: clientUUID,
                onAwaitingApproval: onAwaitingApproval
            )
        }
    }

    private func encryptedHandshake(
        cameraHost: String,
        clientUUID: String,
        deviceName: String,
        onAwaitingApproval: @escaping @Sendable () -> Void
    ) async throws -> String {
        let gText = try await sendCamCGIText(
            host: cameraHost,
            query: "mode=accctrl&type=req_acc_g",
            includeSessionHeader: false,
            timeout: 6
        )
        DebugLogger.shared.info("WiFi", "req_acc_g -> \(gText)")

        let gParts = gText.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard gParts.count >= 2, gParts[0].lowercased() == "ok",
              let nonce = UInt32(gParts[1], radix: 16) else {
            // Fallback to plain handshake if camera unexpectedly rejects req_acc_g
            DebugLogger.shared.warn("WiFi", "req_acc_g 格式非常规(\(gText))，尝试降级普通 req_acc")
            return try await plainHandshake(
                cameraHost: cameraHost,
                clientUUID: clientUUID,
                onAwaitingApproval: onAwaitingApproval
            )
        }

        let encUUID = LumixCrypto.encodeXor(clientUUID, nonce: nonce)
        let encName = LumixCrypto.encodeXor(deviceName, nonce: nonce)
        let eQuery = "mode=accctrl&type=req_acc_e&value=\(encUUID)&value2=\(encName)"

        var notifiedApproval = false
        for attempt in 1...45 {
            try Task.checkCancellation()
            let reply = try await sendCamCGIText(
                host: cameraHost,
                query: eQuery,
                includeSessionHeader: false,
                timeout: 6
            )
            DebugLogger.shared.info("WiFi", "req_acc_e #\(attempt) -> \(reply)")

            if reply.hasPrefix("ok,") {
                let parts = reply.split(separator: ",", omittingEmptySubsequences: false)
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                if parts.count >= 5, !parts[4].isEmpty {
                    sessionID = parts[4]
                    DebugLogger.shared.info("WiFi", "加密握手成功, X-SESSION_ID=\(parts[4])")
                    return parts[4]
                }
                DebugLogger.shared.info("WiFi", "加密握手返回 ok（无 SessionID 字段）")
                return ""
            } else if reply.hasPrefix("ok_under_research_no_msg") {
                // Camera auto-approves trusted UUID within ~150-250ms; poll rapidly instead of wasting 1s!
                try await Task.sleep(nanoseconds: 250_000_000)
            } else if reply.hasPrefix("ok_under_research") {
                if !notifiedApproval {
                    notifiedApproval = true
                    onAwaitingApproval()
                }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            } else if reply.lowercased().contains("err_reject") || reply.lowercased().contains("reject") {
                throw CameraSourceError.userRejectedOnCamera
            } else {
                throw CameraSourceError.handshakeFailed(L10n.tr("error.wifi.req_acc_e", reply))
            }
        }
        throw CameraSourceError.handshakeTimedOut
    }

    private func plainHandshake(
        cameraHost: String,
        clientUUID: String,
        onAwaitingApproval: @escaping @Sendable () -> Void
    ) async throws -> String {
        let query = "mode=accctrl&type=req_acc&value=\(clientUUID)"
        var notifiedApproval = false

        for attempt in 1...45 {
            try Task.checkCancellation()
            let reply = try await sendCamCGIText(
                host: cameraHost,
                query: query,
                includeSessionHeader: false,
                timeout: 6
            )
            DebugLogger.shared.info("WiFi", "req_acc #\(attempt) -> \(reply)")

            if reply.hasPrefix("ok,") || reply.lowercased() == "ok" {
                let parts = reply.split(separator: ",", omittingEmptySubsequences: false)
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                if parts.count >= 5, !parts[4].isEmpty {
                    sessionID = parts[4]
                    return parts[4]
                }
                return ""
            } else if reply.hasPrefix("ok_under_research_no_msg") {
                // Camera auto-approves trusted UUID within ~150-250ms; poll rapidly instead of wasting 1s!
                try await Task.sleep(nanoseconds: 250_000_000)
            } else if reply.hasPrefix("ok_under_research") {
                if !notifiedApproval {
                    notifiedApproval = true
                    onAwaitingApproval()
                }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            } else if reply.lowercased().contains("reject") {
                throw CameraSourceError.userRejectedOnCamera
            } else {
                throw CameraSourceError.handshakeFailed(L10n.tr("error.wifi.req_acc", reply))
            }
        }
        throw CameraSourceError.handshakeTimedOut
    }

    // MARK: - Step 3: Post-Handshake & Control Commands

    public func postHandshakeInit(
        cameraHost: String,
        deviceName: String
    ) async throws -> (state: LumixStateInfo, contentInfo: LumixContentInfo) {
        let encodedName = deviceName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "LumixFast"
        _ = try? await sendCamCGIData(host: cameraHost, query: "mode=setsetting&type=device_name&value=\(encodedName)")
        _ = try? await sendCamCGIData(host: cameraHost, query: "mode=setsetting&type=raw_img_send&value=enable")

        let initialState = try await getState(cameraHost: cameraHost)
        DebugLogger.shared.info(
            "WiFi",
            "getstate: batt=\(initialState.displayBattery ?? "?") mode=\(initialState.camMode ?? "?") sd1=\(initialState.sd1Memory ?? "?") sd2=\(initialState.sd2Memory ?? "?") cur=\(initialState.currentSD?.rawValue ?? "?")"
        )

        var currentState = initialState
        let wasInRecMode = (initialState.camMode?.lowercased() != "play")

        // CRITICAL (modern Lumix firmware): MUST ALWAYS send `playmode` on every new X-SESSION_ID,
        // EVEN when `getstate` already reports `mode=play`! Otherwise `:60606/Server0/CDS_control` rejects
        // every SOAP Browse with HTTP 500 UPnPError. When already in play mode this takes only ~8ms.
        try await sendPlayMode(cameraHost: cameraHost)

        if wasInRecMode {
            // CRITICAL (modern Lumix firmware): When switching from rec -> play, `playmode -> ok` returns
            // immediately while the camera is still mounting the playback DB (takes ~1.5-3.5s).
            // Poll `getstate` until `cammode == play` before querying `get_content_info` or CDS Browse!
            for poll in 1...18 {
                try await Task.sleep(nanoseconds: 250_000_000)
                if let st = try? await getState(cameraHost: cameraHost) {
                    currentState = st
                    if st.camMode?.lowercased() == "play" {
                        DebugLogger.shared.info("WiFi", "机身已切换至回放模式 (poll #\(poll), cur=\(st.currentSD?.rawValue ?? "?"))")
                        break
                    }
                    DebugLogger.shared.info("WiFi", "等待机身进入回放模式 #\(poll): cammode=\(st.camMode ?? "?")")
                }
            }
            // Brief settle for CDS/DLNA index
            try await Task.sleep(nanoseconds: 300_000_000)
        }

        var contentInfo = try await getContentInfo(cameraHost: cameraHost)
        // Wait for playback DB indexing (handles `err_db`/`err_busy` AND transient `total=0` right after rec->play)
        let maxContentPolls = wasInRecMode ? 6 : 3
        for attempt in 1...maxContentPolls {
            let notOK = (contentInfo.result.lowercased() != "ok")
            let maybeStillIndexing = (wasInRecMode && contentInfo.totalContentNumber == 0 && attempt <= 4)
            if !notOK && !maybeStillIndexing {
                break
            }
            DebugLogger.shared.info(
                "WiFi",
                "等待 SD 卡媒体索引就绪 #\(attempt) (result=\(contentInfo.result) total=\(contentInfo.totalContentNumber))..."
            )
            try await Task.sleep(nanoseconds: 500_000_000)
            contentInfo = try await getContentInfo(cameraHost: cameraHost)
        }
        DebugLogger.shared.info(
            "WiFi",
            "get_content_info: result=\(contentInfo.result) total=\(contentInfo.totalContentNumber) count=\(contentInfo.contentNumber) pos=\(contentInfo.currentPosition)"
        )

        // Only if the current slot is STILL empty after playmode + DB indexing settle, and the other slot is inserted,
        // try switching to the other slot.
        if contentInfo.totalContentNumber == 0,
           currentState.sd1Inserted && currentState.sd2Inserted,
           let curSlot = currentState.currentSD {
            let otherSlot: SDSlot = (curSlot == .sd2) ? .sd1 : .sd2
            DebugLogger.shared.info("WiFi", "卡槽 \(curSlot.rawValue) 索引后仍为 0 张，尝试切换到 \(otherSlot.rawValue)...")
            if let switched = try? await switchSDSlot(cameraHost: cameraHost, slot: otherSlot) {
                DebugLogger.shared.info(
                    "WiFi",
                    "切换到 \(otherSlot.rawValue) 完成: total=\(switched.1.totalContentNumber)"
                )
                currentState = switched.0
                contentInfo = switched.1
            }
        }

        return (currentState, contentInfo)
    }

    public func sendPlayMode(cameraHost: String) async throws {
        for attempt in 1...5 {
            let playData = try await sendCamCGIData(host: cameraHost, query: "mode=camcmd&value=playmode", timeout: 10)
            let playReply = LumixCamXMLParser.parseDictionary(data: playData)
            let res = playReply["result"] ?? "?"
            DebugLogger.shared.info("WiFi", "playmode #\(attempt) -> \(res)")
            if res.lowercased() == "ok" {
                break
            }
            if res.lowercased() == "err_busy" && attempt < 5 {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            break
        }
    }

    public func getState(cameraHost: String) async throws -> LumixStateInfo {
        let data = try await sendCamCGIData(host: cameraHost, query: "mode=getstate", timeout: 5)
        let state = LumixCamXMLParser.parseState(data: data)
        if !state.isOK {
            throw CameraSourceError.protocolError(L10n.tr("error.wifi.getstate", state.result))
        }
        return state
    }

    public func getContentInfo(cameraHost: String) async throws -> LumixContentInfo {
        let data = try await sendCamCGIData(host: cameraHost, query: "mode=get_content_info", timeout: 6)
        return LumixCamXMLParser.parseContentInfo(data: data)
    }

    public func switchSDSlot(cameraHost: String, slot: SDSlot) async throws -> (LumixStateInfo, LumixContentInfo) {
        DebugLogger.shared.info("WiFi", "切换卡槽 -> \(slot.rawValue)")
        let data = try await sendCamCGIData(
            host: cameraHost,
            query: "mode=setsetting&type=current_sd&value=\(slot.rawValue)",
            timeout: 8
        )
        let dict = LumixCamXMLParser.parseDictionary(data: data)
        guard dict["result"]?.lowercased() == "ok" else {
            throw CameraSourceError.protocolError(L10n.tr("error.wifi.switch_slot", dict["result"] ?? "unknown"))
        }
        // Brief settle before re-entering playmode & waiting for playback DB readiness
        try await Task.sleep(nanoseconds: 500_000_000)
        _ = try? await sendCamCGIData(host: cameraHost, query: "mode=camcmd&value=playmode", timeout: 8)
        var state = try await getState(cameraHost: cameraHost)
        for _ in 1...8 where state.camMode?.lowercased() != "play" {
            try await Task.sleep(nanoseconds: 400_000_000)
            if let st = try? await getState(cameraHost: cameraHost) {
                state = st
            }
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        var info = try await getContentInfo(cameraHost: cameraHost)
        for _ in 1...3 where info.result.lowercased() != "ok" {
            try await Task.sleep(nanoseconds: 400_000_000)
            info = try await getContentInfo(cameraHost: cameraHost)
        }
        return (state, info)
    }

    // MARK: - Step 4: ContentDirectory SOAP Browse (runs on dedicated :60606 cdsSession, never blocks :80 cam.cgi!)

    nonisolated public func browseContentDirectory(
        cdsControlURL: URL,
        objectID: String = "0",
        startingIndex: Int = 0,
        requestedCount: Int = 50
    ) async throws -> LumixBrowsePage {
        let soapAction = "urn:schemas-upnp-org:service:ContentDirectory:1#Browse"
        let body = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
          <s:Body>
            <u:Browse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1" xmlns:pana="urn:schemas-panasonic-com:pana">
              <ObjectID>\(objectID)</ObjectID>
              <BrowseFlag>BrowseDirectChildren</BrowseFlag>
              <Filter>*</Filter>
              <StartingIndex>\(startingIndex)</StartingIndex>
              <RequestedCount>\(requestedCount)</RequestedCount>
              <SortCriteria></SortCriteria>
              <pana:X_FromCP>LumixLink2.0</pana:X_FromCP>
            </u:Browse>
          </s:Body>
        </s:Envelope>
        """

        var request = URLRequest(url: cdsControlURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("Panasonic MIL DLNA CP UPnP/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(soapAction)\"", forHTTPHeaderField: "SOAPACTION")
        request.setValue("close", forHTTPHeaderField: "Connection")
        request.httpBody = Data(body.utf8)

        // CDS/DLNA on Lumix S-series frequently answers HTTP 500 UPnPError (701) for 1-3s right after
        // switching from rec -> play or switching SD slots. Retry before giving up!
        let maxAttempts = (startingIndex == 0) ? 5 : 4
        for attempt in 1...maxAttempts {
            let (data, response) = try await cdsSession.data(for: request)
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                return try LumixBrowseParser.parseSOAPResponse(data)
            }
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            let fullBody = String(data: data.prefix(1024), encoding: .utf8) ?? ""
            if code == 500 && fullBody.contains("UPnPError") {
                let errCode = Self.extractXMLTag("errorCode", from: fullBody) ?? "?"
                if attempt < maxAttempts {
                    DebugLogger.shared.warn("WiFi", "SOAP Browse 返回 UPnPError(\(errCode))，第 \(attempt)/\(maxAttempts) 次重试...")
                    try await Task.sleep(nanoseconds: 500_000_000)
                    continue
                }
                DebugLogger.shared.warn("WiFi", "SOAP Browse 多次重试后仍返回 UPnPError(\(errCode))，按空列表处理")
                return LumixBrowsePage(numberReturned: 0, totalMatches: 0, containers: [], items: [])
            }
            throw CameraSourceError.protocolError("SOAP Browse HTTP \(code): \(fullBody.prefix(240))")
        }
        return LumixBrowsePage(numberReturned: 0, totalMatches: 0, containers: [], items: [])
    }

    nonisolated private static func extractXMLTag(_ tag: String, from xml: String) -> String? {
        guard let startRange = xml.range(of: "<\(tag)>"),
              let endRange = xml.range(of: "</\(tag)>", range: startRange.upperBound..<xml.endIndex) else {
            return nil
        }
        return String(xml[startRange.upperBound..<endRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Low-level /cam.cgi Helper

    private func sendCamCGIText(
        host: String,
        query: String,
        includeSessionHeader: Bool = true,
        timeout: TimeInterval = 8
    ) async throws -> String {
        let data = try await sendCamCGIData(
            host: host,
            query: query,
            includeSessionHeader: includeSessionHeader,
            timeout: timeout
        )
        return (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sendCamCGIData(
        host: String,
        query: String,
        includeSessionHeader: Bool = true,
        timeout: TimeInterval = 8
    ) async throws -> Data {
        guard let url = URL(string: "http://\(host)/cam.cgi?\(query)") else {
            throw CameraSourceError.invalidEndpoint(host)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue("LUMIX Sync", forHTTPHeaderField: "User-Agent")
        if includeSessionHeader, let sid = sessionID, !sid.isEmpty {
            request.setValue(sid, forHTTPHeaderField: "X-SESSION_ID")
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw CameraSourceError.protocolError("cam.cgi(\(query)) HTTP \(code)")
        }
        return data
    }
}
