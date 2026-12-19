import Foundation

/// Cryptographic helpers and persistent client identity for Panasonic Lumix encrypted Wi-Fi handshake
/// (`X_CamCapability` ending in `1`, e.g. DC-S5M2 firmware 3.74 `00000001`).
public enum LumixCrypto {
    private static let uuidDefaultsKey = "com.lumixfast.clientUUID"
    public static let defaultDeviceName = "LumixFast"
    public static let fallbackNonce: UInt32 = 0x9032279C

    /// Returns a persisted Lumix-compatible client UUID in the exact format:
    /// `4D454930-0100-1000-8001-<12 uppercase hex chars>`.
    public static func persistentClientUUID() -> String {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: uuidDefaultsKey),
           existing.hasPrefix("4D454930-0100-1000-8001-"),
           existing.count == 36 {
            return existing
        }
        var bytes = [UInt8](repeating: 0, count: 6)
        for i in 0..<bytes.count {
            bytes[i] = UInt8.random(in: 0...255)
        }
        let suffix = bytes.map { String(format: "%02X", $0) }.joined()
        let uuid = "4D454930-0100-1000-8001-\(suffix)"
        defaults.set(uuid, forKey: uuidDefaultsKey)
        return uuid
    }

    /// Encodes an ASCII string (client UUID or device name) using the verified Lumix S5M2 XOR algorithm:
    /// 1. Convert to ASCII bytes and pad with `0xFF` to a multiple of 4 bytes.
    /// 2. Read each 4-byte chunk as a big-endian `UInt32`.
    /// 3. XOR with `nonce` (using `0x9032279C` when `nonce == 0`).
    /// 4. Byte-swap the resulting `UInt32` and append as 8 lowercase hex characters.
    public static func encodeXor(_ text: String, nonce: UInt32) -> String {
        let effectiveNonce: UInt32 = (nonce == 0) ? fallbackNonce : nonce
        var bytes = Array(text.utf8)
        let remainder = bytes.count % 4
        if remainder != 0 {
            bytes.append(contentsOf: repeatElement(UInt8(0xFF), count: 4 - remainder))
        }

        var output = String()
        output.reserveCapacity(bytes.count * 2)

        var i = 0
        while i < bytes.count {
            let be: UInt32 =
                (UInt32(bytes[i]) << 24) |
                (UInt32(bytes[i + 1]) << 16) |
                (UInt32(bytes[i + 2]) << 8) |
                UInt32(bytes[i + 3])
            let xored = be ^ effectiveNonce
            let swapped = xored.byteSwapped
            output.append(String(format: "%08x", swapped))
            i += 4
        }
        return output
    }
}
