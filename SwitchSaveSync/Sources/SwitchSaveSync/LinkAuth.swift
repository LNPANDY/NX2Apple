import CryptoKit
import Foundation
import Security

/// Pre-shared 32-byte link key (Method B) matching `sdmc:/config/nxsync/link.key` on the Switch.
public struct LinkKey: Equatable, Sendable {
    public static let byteCount = 32
    public let rawBytes: Data

    public init?(rawBytes: Data) {
        guard rawBytes.count == Self.byteCount else { return nil }
        self.rawBytes = rawBytes
    }

    public init?(hex: String) {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let decoded = LinkAuth.data(fromHex: trimmed), decoded.count == Self.byteCount else {
            return nil
        }
        self.rawBytes = decoded
    }

    public var hexString: String {
        LinkAuth.lowerHex(from: rawBytes)
    }

    public static func generateRandom() -> LinkKey {
        LinkKey(rawBytes: LinkAuth.randomBytes(count: byteCount))!
    }
}

/// Mutual HMAC-SHA256 challenge-response authentication matching `switch-sync/sysmodule/source/net_server.cpp` byte for byte.
public enum LinkAuth {
    public static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let rc = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if rc != errSecSuccess {
            for i in 0..<count {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        return Data(bytes)
    }

    public static func lowerHex(from data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    public static func data(fromHex hex: String) -> Data? {
        guard hex.count % 2 == 0 else { return nil }
        // CR-27: Reject signed inputs accepted by Swift `UInt8(..., radix: 16)` (such as "+1") by allowing only ASCII hex digits.
        let asciiBytes = Array(hex.utf8)
        guard asciiBytes.count == hex.count else { return nil }
        func nibble(_ b: UInt8) -> UInt8? {
            switch b {
            case 48...57: return b - 48        // '0'...'9'
            case 65...70: return b - 65 + 10   // 'A'...'F'
            case 97...102: return b - 97 + 10  // 'a'...'f'
            default: return nil
            }
        }
        var out = Data()
        out.reserveCapacity(asciiBytes.count / 2)
        var i = 0
        while i < asciiBytes.count {
            guard let hi = nibble(asciiBytes[i]), let lo = nibble(asciiBytes[i + 1]) else {
                return nil
            }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    /// Constant-time byte comparison.
    public static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= (a ^ b)
        }
        return diff == 0
    }

    public static func clientMAC(
        linkKey: LinkKey,
        clientNonce: Data,
        serverNonce: Data,
        deviceID: String
    ) -> Data {
        computeMAC(
            key: linkKey,
            prefix: NXSyncConstants.authPrefixC2S,
            firstNonce: clientNonce,
            secondNonce: serverNonce,
            deviceID: deviceID
        )
    }

    public static func serverMAC(
        linkKey: LinkKey,
        serverNonce: Data,
        clientNonce: Data,
        deviceID: String
    ) -> Data {
        computeMAC(
            key: linkKey,
            prefix: NXSyncConstants.authPrefixS2C,
            firstNonce: serverNonce,
            secondNonce: clientNonce,
            deviceID: deviceID
        )
    }

    public static func verifyClientMAC(
        hexMAC: String,
        linkKey: LinkKey,
        clientNonce: Data,
        serverNonce: Data,
        deviceID: String
    ) -> Bool {
        guard let candidate = data(fromHex: hexMAC), candidate.count == 32 else { return false }
        let expected = clientMAC(
            linkKey: linkKey,
            clientNonce: clientNonce,
            serverNonce: serverNonce,
            deviceID: deviceID
        )
        return constantTimeEqual(candidate, expected)
    }

    public static func verifyServerMAC(
        hexMAC: String,
        linkKey: LinkKey,
        serverNonce: Data,
        clientNonce: Data,
        deviceID: String
    ) -> Bool {
        guard let candidate = data(fromHex: hexMAC), candidate.count == 32 else { return false }
        let expected = serverMAC(
            linkKey: linkKey,
            serverNonce: serverNonce,
            clientNonce: clientNonce,
            deviceID: deviceID
        )
        return constantTimeEqual(candidate, expected)
    }

    private static func computeMAC(
        key: LinkKey,
        prefix: String,
        firstNonce: Data,
        secondNonce: Data,
        deviceID: String
    ) -> Data {
        var msg = Data()
        msg.append(contentsOf: prefix.utf8)
        msg.append(firstNonce)
        msg.append(secondNonce)
        msg.append(contentsOf: deviceID.utf8)
        let symKey = SymmetricKey(data: key.rawBytes)
        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: symKey)
        return Data(mac)
    }
}
