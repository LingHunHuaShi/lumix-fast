import Darwin
import Foundation

public struct DiscoveredLumixCamera: Sendable, Hashable {
    public let host: String
    public let dddURL: URL
    public let source: String
}

/// Discovers Lumix cameras over Wi-Fi using both direct hotspot probing (`192.168.54.1` or user-configured IP)
/// and supplemental SSDP M-SEARCH UDP discovery (`239.255.255.250:1900`).
public enum LumixSSDPDiscovery {
    public static let defaultHotspotIP = "192.168.54.1"

    /// Probes the preferred host first (fastest on 5GHz hotspot), and concurrently runs a short SSDP M-SEARCH
    /// so cameras connected via router/AP mode are also discovered automatically.
    public static func discover(preferredHost: String, timeoutSeconds: Double = 2.0) async -> [DiscoveredLumixCamera] {
        let trimmedHost = preferredHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateHost = trimmedHost.isEmpty ? defaultHotspotIP : trimmedHost

        return await withTaskGroup(of: [DiscoveredLumixCamera].self) { group in
            // 1. Direct DDD probe on preferred IP (typically 192.168.54.1)
            group.addTask {
                if let direct = await probeDirectDDD(host: candidateHost, timeout: min(timeoutSeconds, 1.8)) {
                    return [direct]
                }
                return []
            }

            // 2. Also probe 192.168.54.1 if user typed a different IP
            if candidateHost != defaultHotspotIP {
                group.addTask {
                    if let fallback = await probeDirectDDD(host: defaultHotspotIP, timeout: min(timeoutSeconds, 1.5)) {
                        return [fallback]
                    }
                    return []
                }
            }

            // 3. SSDP M-SEARCH (works on LAN without requiring paid multicast entitlement for simple unicast reply)
            group.addTask {
                await runSSDPSearch(timeoutSeconds: timeoutSeconds)
            }

            var seenHosts = Set<String>()
            var results: [DiscoveredLumixCamera] = []
            for await batch in group {
                for cam in batch where seenHosts.insert(cam.host).inserted {
                    results.append(cam)
                }
            }
            return results
        }
    }

    private static func probeDirectDDD(host: String, timeout: TimeInterval) async -> DiscoveredLumixCamera? {
        guard let url = URL(string: "http://\(host):60606/Lumix/Server0/ddd") else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.setValue("LUMIX Sync", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  !data.isEmpty else {
                return nil
            }
            DebugLogger.shared.info("Discovery", "直连探测到相机 DDD: \(url.absoluteString)")
            return DiscoveredLumixCamera(host: host, dddURL: url, source: "direct")
        } catch {
            return nil
        }
    }

    private static func runSSDPSearch(timeoutSeconds: Double) async -> [DiscoveredLumixCamera] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let found = performBlockingSSDPSearch(timeoutSeconds: timeoutSeconds)
                continuation.resume(returning: found)
            }
        }
    }

    private static func performBlockingSSDPSearch(timeoutSeconds: Double) -> [DiscoveredLumixCamera] {
        let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return [] }
        defer { close(sock) }

        var reuse: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(
            tv_sec: Int(max(1, Int(timeoutSeconds))),
            tv_usec: Int32((timeoutSeconds - floor(timeoutSeconds)) * 1_000_000)
        )
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var destAddr = sockaddr_in()
        destAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destAddr.sin_family = sa_family_t(AF_INET)
        destAddr.sin_port = UInt16(1900).bigEndian
        inet_pton(AF_INET, "239.255.255.250", &destAddr.sin_addr)

        let searchTargets = [
            "urn:schemas-upnp-org:device:MediaServer:1",
            "upnp:rootdevice"
        ]

        for st in searchTargets {
            let payload =
                "M-SEARCH * HTTP/1.1\r\n" +
                "HOST: 239.255.255.250:1900\r\n" +
                "MAN: \"ssdp:discover\"\r\n" +
                "MX: 1\r\n" +
                "ST: \(st)\r\n\r\n"

            let bytes = Array(payload.utf8)
            _ = bytes.withUnsafeBytes { rawBuf in
                withUnsafePointer(to: &destAddr) { addrPtr in
                    addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        sendto(
                            sock,
                            rawBuf.baseAddress,
                            rawBuf.count,
                            0,
                            saPtr,
                            socklen_t(MemoryLayout<sockaddr_in>.size)
                        )
                    }
                }
            }
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var results: [DiscoveredLumixCamera] = []
        var seen = Set<String>()
        var buffer = [UInt8](repeating: 0, count: 4096)

        while Date() < deadline {
            var senderAddr = sockaddr_in()
            var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &senderAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    recvfrom(sock, &buffer, buffer.count, 0, saPtr, &senderLen)
                }
            }
            if count <= 0 {
                break
            }
            if let text = String(bytes: buffer[0..<count], encoding: .utf8) {
                let lower = text.lowercased()
                let looksLikeLumix = lower.contains("lumix") || lower.contains("panasonic") || lower.contains(":60606/")
                guard looksLikeLumix else { continue }

                for line in text.components(separatedBy: "\r\n") {
                    if line.lowercased().hasPrefix("location:") {
                        let urlStr = line.dropFirst("location:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                        if let url = URL(string: urlStr), let host = url.host, seen.insert(host).inserted {
                            DebugLogger.shared.info("Discovery", "SSDP 发现 Lumix 相机: \(host) (\(url.absoluteString))")
                            results.append(DiscoveredLumixCamera(host: host, dddURL: url, source: "ssdp"))
                        }
                    }
                }
            }
        }
        return results
    }
}
