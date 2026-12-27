import CryptoKit
import Foundation

/// WarpPoint v2 secure pairing session (CryptoKit X25519 + HKDF-SHA256 + ChaCha20-Poly1305 IETF).
/// - The 6-digit SAS code is derived independently by both peers from the full handshake transcript and is never sent over the network.
/// - After confirmation, the device key and metadata are delivered encrypted under ChaCha20-Poly1305 IETF (AAD = transcriptHash) with no plaintext fallback.
/// - Byte-compatible with the vendored Monocypher 4.0.3 implementation on the Switch.
public struct PairingSessionState: Sendable, Equatable {
    public let requestID: String
    public let targetDeviceID: String
    public let clientName: String
    public let clientPlatform: String
    public let transcriptHash: Data
    public let sessionKeyData: Data
    public let pinCode: String

    public init(
        requestID: String,
        targetDeviceID: String,
        clientName: String,
        clientPlatform: String,
        transcriptHash: Data,
        sessionKeyData: Data,
        pinCode: String
    ) {
        self.requestID = requestID
        self.targetDeviceID = targetDeviceID
        self.clientName = clientName
        self.clientPlatform = clientPlatform
        self.transcriptHash = transcriptHash
        self.sessionKeyData = sessionKeyData
        self.pinCode = pinCode
    }
}

/// Decrypted and verified pairing credentials (plaintext fallback is never accepted).
public struct VerifiedPairingCredentials: Codable, Equatable, Sendable {
    public let deviceID: String
    public let deviceName: String
    public let model: String
    public let tcpPort: UInt16
    public let linkKeyHex: String

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case deviceName = "device_name"
        case model
        case tcpPort = "tcp_port"
        case linkKeyHex = "link_key_hex"
    }

    public init(deviceID: String, deviceName: String, model: String, tcpPort: UInt16, linkKeyHex: String) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.model = model
        self.tcpPort = tcpPort
        self.linkKeyHex = linkKeyHex
    }
}

public struct PairingClientHandshake: Sendable {
    public let requestID: String
    public let clientName: String
    public let clientPlatform: String
    private let privateKey: Curve25519.KeyAgreement.PrivateKey

    public init(
        clientName: String,
        clientPlatform: String,
        requestID: String = SwitchSyncClient.generatePairingRequestID(),
        privateKey: Curve25519.KeyAgreement.PrivateKey = Curve25519.KeyAgreement.PrivateKey()
    ) {
        self.requestID = requestID.lowercased()
        self.clientName = PairingCrypto.sanitizeLabel(clientName, maxBytes: 64, fallback: "NX2Apple Device")
        self.clientPlatform = PairingCrypto.sanitizeLabel(clientPlatform, maxBytes: 32, fallback: "Apple")
        self.privateKey = privateKey
    }

    public var clientPublicKeyHex: String {
        LinkAuth.lowerHex(from: privateKey.publicKey.rawRepresentation)
    }

    public func finalize(with response: PairRequestResponse, expectedDeviceID: String) throws -> PairingSessionState {
        guard response.status == "pending" else {
            throw SwitchSyncError.protocolError("Unexpected pairing response status: \(response.status)")
        }
        guard (response.protocol ?? 0) == 2 else {
            throw SwitchSyncError.protocolError("Unsupported pairing protocol version (expected v2 encrypted pairing).")
        }
        guard let serverDeviceID = response.deviceID,
              serverDeviceID.caseInsensitiveCompare(expectedDeviceID) == .orderedSame else {
            throw SwitchSyncError.unauthorized("Connected Switch device_id mismatch.")
        }
        guard let serverPKHex = response.serverPubkeyHex,
              let serverPKData = LinkAuth.data(fromHex: serverPKHex),
              serverPKData.count == 32,
              serverPKData.contains(where: { $0 != 0 }) else {
            throw SwitchSyncError.protocolError("Missing or invalid Switch X25519 public key.")
        }

        let serverPublicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverPKData)
        let sharedSecret = try privateKey.sharedSecretFromKeyAgreement(with: serverPublicKey)
        let sharedBytes = sharedSecret.withUnsafeBytes { Data($0) }
        guard sharedBytes.contains(where: { $0 != 0 }) else {
            throw SwitchSyncError.protocolError("Rejected low-order Switch X25519 public key.")
        }

        let transcriptHash = PairingCrypto.computeTranscriptHash(
            requestID: requestID,
            deviceID: expectedDeviceID,
            clientPublicKey: privateKey.publicKey.rawRepresentation,
            serverPublicKey: serverPKData,
            clientName: clientName,
            clientPlatform: clientPlatform
        )
        let encKey = PairingCrypto.deriveEncryptionKey(sharedSecret: sharedSecret, transcriptHash: transcriptHash)
        let pin = PairingCrypto.deriveSASPin(sharedSecret: sharedSecret, transcriptHash: transcriptHash)

        return PairingSessionState(
            requestID: requestID,
            targetDeviceID: expectedDeviceID.lowercased(),
            clientName: clientName,
            clientPlatform: clientPlatform,
            transcriptHash: transcriptHash,
            sessionKeyData: encKey,
            pinCode: pin
        )
    }
}

public enum PairingCrypto {
    static let transcriptDomain = Data("NXSYNC1-PAIR-V2".utf8)
    static let encInfo = Data("NXSYNC1-PAIR-ENC-V2".utf8)
    static let sasInfo = Data("NXSYNC1-PAIR-SAS-V2".utf8)

    public static func sanitizeLabel(_ raw: String, maxBytes: Int, fallback: String) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(min(raw.utf8.count, maxBytes))
        for b in raw.utf8 {
            if b < 0x20 || b == 0x7f || b == UInt8(ascii: "\"") || b == UInt8(ascii: "\\") {
                continue
            }
            if bytes.count >= maxBytes { break }
            bytes.append(b)
        }
        // Avoid cutting inside a multi-byte UTF-8 character
        while let last = bytes.last, (last & 0xC0) == 0x80 {
            bytes.removeLast()
        }
        if let last = bytes.last, (last & 0x80) != 0 {
            if (last & 0xE0) == 0xC0 || (last & 0xF0) == 0xE0 || (last & 0xF8) == 0xF0 {
                bytes.removeLast()
            }
        }
        while bytes.last == 0x20 { bytes.removeLast() }
        while bytes.first == 0x20 { bytes.removeFirst() }
        guard !bytes.isEmpty, let str = String(bytes: bytes, encoding: .utf8), !str.isEmpty else {
            return fallback
        }
        return str
    }

    public static func computeTranscriptHash(
        requestID: String,
        deviceID: String,
        clientPublicKey: Data,
        serverPublicKey: Data,
        clientName: String,
        clientPlatform: String
    ) -> Data {
        var hasher = SHA256()
        let sep = Data([0])
        hasher.update(data: transcriptDomain)
        hasher.update(data: sep)
        hasher.update(data: Data(requestID.lowercased().utf8))
        hasher.update(data: sep)
        hasher.update(data: Data(deviceID.lowercased().utf8))
        hasher.update(data: sep)
        hasher.update(data: clientPublicKey)
        hasher.update(data: serverPublicKey)
        hasher.update(data: Data(clientName.utf8))
        hasher.update(data: sep)
        hasher.update(data: Data(clientPlatform.utf8))
        return Data(hasher.finalize())
    }

    public static func deriveEncryptionKey(sharedSecret: SharedSecret, transcriptHash: Data) -> Data {
        let ikm = sharedSecret.withUnsafeBytes { SymmetricKey(data: $0) }
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: transcriptHash,
            info: encInfo,
            outputByteCount: 32
        )
        return key.withUnsafeBytes { Data($0) }
    }

    public static func deriveSASPin(sharedSecret: SharedSecret, transcriptHash: Data) -> String {
        let ikm = sharedSecret.withUnsafeBytes { SymmetricKey(data: $0) }
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: transcriptHash,
            info: sasInfo,
            outputByteCount: 4
        )
        let bytes = key.withUnsafeBytes { Array($0) }
        let b0 = UInt32(bytes[0]) << 24
        let b1 = UInt32(bytes[1]) << 16
        let b2 = UInt32(bytes[2]) << 8
        let b3 = UInt32(bytes[3])
        let value = b0 | b1 | b2 | b3
        return String(format: "%06u", value % 1_000_000)
    }

    /// Decrypts with ChaCha20-Poly1305 IETF and strictly validates deviceID, AAD, and link_key format (no plaintext fallback).
    public static func decryptApprovedCredentials(
        response: PairStatusResponse,
        session: PairingSessionState
    ) throws -> VerifiedPairingCredentials {
        guard response.status == "approved" else {
            throw SwitchSyncError.protocolError("Pairing status is not approved.")
        }
        guard (response.protocol ?? 0) == 2 else {
            throw SwitchSyncError.protocolError("Unsupported pairing approval protocol (expected v2 AEAD).")
        }
        guard let outerID = response.deviceID,
              outerID.caseInsensitiveCompare(session.targetDeviceID) == .orderedSame else {
            throw SwitchSyncError.unauthorized("Connected Switch device_id mismatch.")
        }
        guard let nonceHex = response.nonceHex,
              let nonceBytes = LinkAuth.data(fromHex: nonceHex),
              nonceBytes.count == 12,
              let ctHex = response.ciphertextHex,
              let ctAndTag = LinkAuth.data(fromHex: ctHex),
              ctAndTag.count > 16 else {
            throw SwitchSyncError.protocolError("Missing or invalid encrypted pairing payload.")
        }

        let ciphertext = ctAndTag.dropLast(16)
        let tag = ctAndTag.suffix(16)
        let nonce = try ChaChaPoly.Nonce(data: nonceBytes)
        let sealedBox = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        let plaintext = try ChaChaPoly.open(
            sealedBox,
            using: SymmetricKey(data: session.sessionKeyData),
            authenticating: session.transcriptHash
        )
        let creds = try JSONDecoder().decode(VerifiedPairingCredentials.self, from: plaintext)
        guard creds.deviceID.caseInsensitiveCompare(session.targetDeviceID) == .orderedSame else {
            throw SwitchSyncError.unauthorized("Connected Switch device_id mismatch.")
        }
        guard LinkKey(hex: creds.linkKeyHex) != nil else {
            throw SwitchSyncError.protocolError("Decrypted pairing link key is invalid.")
        }
        return creds
    }
}
