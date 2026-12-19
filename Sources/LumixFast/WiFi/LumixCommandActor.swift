import Foundation

/// Serialized actor responsible for ALL `/cam.cgi` control calls and UPnP SOAP Browse requests.
/// Enforces the Panasonic Lumix invariant: NEVER send two `/cam.cgi` requests concurrently.
public actor LumixCommandActor {
    private let session: URLSession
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
        self.session = URLSession(configuration: config)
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
            throw CameraSourceError.protocolError("DDD 请求返回 HTTP \(code)")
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
            } else if reply.hasPrefix("ok_under_research") {
                if !notifiedApproval {
                    notifiedApproval = true
                    onAwaitingApproval()
                }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            } else if reply.lowercased().contains("err_reject") || reply.lowercased().contains("reject") {
                throw CameraSourceError.userRejectedOnCamera
            } else {
                throw CameraSourceError.handshakeFailed("req_acc_e 返回: \(reply)")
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
            } else if reply.hasPrefix("ok_under_research") {
                if !notifiedApproval {
                    notifiedApproval = true
                    onAwaitingApproval()
                }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            } else if reply.lowercased().contains("reject") {
                throw CameraSourceError.userRejectedOnCamera
            } else {
                throw CameraSourceError.handshakeFailed("req_acc 返回: \(reply)")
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

        if initialState.camMode?.lowercased() != "play" {
            let playData = try await sendCamCGIData(host: cameraHost, query: "mode=camcmd&value=playmode")
            let playReply = LumixCamXMLParser.parseDictionary(data: playData)
            DebugLogger.shared.info("WiFi", "playmode -> \(playReply["result"] ?? "?")")
            try await Task.sleep(nanoseconds: 700_000_000)
        } else {
            // Confirm playmode cleanly as verified in probe_s5m2.ps1
            _ = try? await sendCamCGIData(host: cameraHost, query: "mode=camcmd&value=playmode")
            try await Task.sleep(nanoseconds: 350_000_000)
        }

        var currentState = initialState
        var contentInfo = try await getContentInfo(cameraHost: cameraHost)
        for attempt in 1...3 where contentInfo.result.lowercased() != "ok" {
            DebugLogger.shared.warn("WiFi", "get_content_info 暂未就绪 (\(contentInfo.result))，第 \(attempt) 次重试...")
            try await Task.sleep(nanoseconds: 500_000_000)
            contentInfo = try await getContentInfo(cameraHost: cameraHost)
        }
        DebugLogger.shared.info(
            "WiFi",
            "get_content_info: result=\(contentInfo.result) total=\(contentInfo.totalContentNumber) count=\(contentInfo.contentNumber) pos=\(contentInfo.currentPosition)"
        )

        // If the currently active SD slot is empty (e.g. cur=sd2 with 0 photos) while the other slot is inserted,
        // automatically switch to the other slot so the user immediately sees their photos!
        if contentInfo.totalContentNumber == 0,
           currentState.sd1Inserted && currentState.sd2Inserted,
           let curSlot = currentState.currentSD {
            let otherSlot: SDSlot = (curSlot == .sd2) ? .sd1 : .sd2
            DebugLogger.shared.info("WiFi", "当前卡槽 \(curSlot.rawValue) 照片数为 0，自动尝试切换到 \(otherSlot.rawValue)...")
            if let switched = try? await switchSDSlot(cameraHost: cameraHost, slot: otherSlot) {
                DebugLogger.shared.info(
                    "WiFi",
                    "自动切换到 \(otherSlot.rawValue) 完成: total=\(switched.1.totalContentNumber)"
                )
                currentState = switched.0
                contentInfo = switched.1
            }
        }

        return (currentState, contentInfo)
    }

    public func getState(cameraHost: String) async throws -> LumixStateInfo {
        let data = try await sendCamCGIData(host: cameraHost, query: "mode=getstate", timeout: 5)
        let state = LumixCamXMLParser.parseState(data: data)
        if !state.isOK {
            throw CameraSourceError.protocolError("getstate 返回异常: \(state.result)")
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
            throw CameraSourceError.protocolError("切换卡槽失败: \(dict["result"] ?? "unknown")")
        }
        // Brief settle before re-entering playmode & fetching content info
        try await Task.sleep(nanoseconds: 500_000_000)
        _ = try? await sendCamCGIData(host: cameraHost, query: "mode=camcmd&value=playmode", timeout: 6)
        try await Task.sleep(nanoseconds: 400_000_000)
        let state = try await getState(cameraHost: cameraHost)
        let info = try await getContentInfo(cameraHost: cameraHost)
        return (state, info)
    }

    // MARK: - Step 4: ContentDirectory SOAP Browse

    public func browseContentDirectory(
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
        request.httpBody = Data(body.utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            let snippet = String(data: data.prefix(240), encoding: .utf8) ?? ""
            // Panasonic Lumix returns HTTP 500 SOAP Fault (UPnPError 701) when browsing an empty SD card
            if code == 500 && snippet.contains("UPnPError") {
                DebugLogger.shared.warn("WiFi", "SOAP Browse 返回 UPnPError (通常为空卡槽或索引尚未就绪)，按空列表处理")
                return LumixBrowsePage(numberReturned: 0, totalMatches: 0, containers: [], items: [])
            }
            throw CameraSourceError.protocolError("SOAP Browse HTTP \(code): \(snippet)")
        }

        return try LumixBrowseParser.parseSOAPResponse(data)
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
