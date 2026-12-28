import CryptoKit
import Foundation
import XCTest
@testable import SwitchSaveSync

final class PairingAndAutoSkipTests: XCTestCase {
    func testPairingFramePayloadsEncodeDecodeAndMessageTypesMatchSpec() throws {
        XCTAssertEqual(NXSyncMessageType.pairRequest.rawValue, 0x0005)
        XCTAssertEqual(NXSyncMessageType.pairRequestResp.rawValue, 0x0006)
        XCTAssertEqual(NXSyncMessageType.pairStatus.rawValue, 0x0007)
        XCTAssertEqual(NXSyncMessageType.pairStatusResp.rawValue, 0x0008)
        XCTAssertEqual(NXSyncMessageType.pairCancel.rawValue, 0x0009)
        XCTAssertEqual(NXSyncMessageType.pairCancelResp.rawValue, 0x000A)

        let req = PairRequestPayload(
            clientName: "MacBook Pro",
            clientPlatform: "macOS",
            requestID: "0123456789abcdef0123456789abcdef",
            clientPubkeyHex: String(repeating: "1", count: 64)
        )
        let reqDecoded = try JSONDecoder().decode(PairRequestPayload.self, from: JSONEncoder().encode(req))
        XCTAssertEqual(reqDecoded, req)

        let approved = PairStatusResponse(
            status: "approved",
            protocol: 2,
            deviceID: "0123456789abcdef",
            nonceHex: String(repeating: "2", count: 24),
            ciphertextHex: String(repeating: "a", count: 128)
        )
        let appDecoded = try JSONDecoder().decode(PairStatusResponse.self, from: JSONEncoder().encode(approved))
        XCTAssertEqual(appDecoded, approved)
    }

    func testPairingV2ECDHTranscriptAEADRejectsTamperingAndPlaintextFallback() throws {
        let deviceID = "0123456789abcdef"
        let requestID = "0123456789abcdef0123456789abcdef"
        let serverSK = Curve25519.KeyAgreement.PrivateKey()
        let handshake = PairingClientHandshake(clientName: "Klaus Mac", clientPlatform: "macOS", requestID: requestID)

        let resp = PairRequestResponse(
            status: "pending",
            protocol: 2,
            serverPubkeyHex: LinkAuth.lowerHex(from: serverSK.publicKey.rawRepresentation),
            deviceID: deviceID,
            deviceName: "Switch OLED",
            model: "Switch OLED",
            tcpPort: 45872,
            expiresInSec: 90
        )
        let session = try handshake.finalize(with: resp, expectedDeviceID: deviceID)
        XCTAssertEqual(session.pinCode.count, 6)

        // MITM altering client_name changes transcript hash & SAS code
        let mitmHandshake = PairingClientHandshake(
            clientName: "Evil Mac",
            clientPlatform: "macOS",
            requestID: requestID
        )
        let mitmSession = try mitmHandshake.finalize(with: resp, expectedDeviceID: deviceID)
        XCTAssertNotEqual(session.transcriptHash, mitmSession.transcriptHash)

        // Reject mismatched device_id in PAIR_REQUEST_RESP
        var wrongDevResp = resp
        wrongDevResp.deviceID = "fedcba9876543210"
        XCTAssertThrowsError(try handshake.finalize(with: wrongDevResp, expectedDeviceID: deviceID))

        // Reject plaintext / v1 downgrade
        var downgradeResp = resp
        downgradeResp.protocol = 1
        XCTAssertThrowsError(try handshake.finalize(with: downgradeResp, expectedDeviceID: deviceID))

        // Encrypt credentials using server side of X25519 + HKDF-SHA256 + ChaCha20-Poly1305 IETF
        let clientPK = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: try XCTUnwrap(LinkAuth.data(fromHex: handshake.clientPublicKeyHex)))
        let shared = try serverSK.sharedSecretFromKeyAgreement(with: clientPK)
        let serverEncKey = PairingCrypto.deriveEncryptionKey(sharedSecret: shared, transcriptHash: session.transcriptHash)
        XCTAssertEqual(serverEncKey, session.sessionKeyData)
        XCTAssertEqual(PairingCrypto.deriveSASPin(sharedSecret: shared, transcriptHash: session.transcriptHash), session.pinCode)

        let linkKey = LinkKey.generateRandom().hexString
        let creds = VerifiedPairingCredentials(deviceID: deviceID, deviceName: "Switch OLED", model: "Switch OLED", tcpPort: 45872, linkKeyHex: linkKey)
        let pt = try JSONEncoder().encode(creds)
        let nonce = ChaChaPoly.Nonce()
        let sealed = try ChaChaPoly.seal(pt, using: SymmetricKey(data: serverEncKey), nonce: nonce, authenticating: session.transcriptHash)
        let ctAndTag = sealed.ciphertext + sealed.tag

        let approved = PairStatusResponse(
            status: "approved",
            protocol: 2,
            deviceID: deviceID,
            nonceHex: LinkAuth.lowerHex(from: Data(nonce)),
            ciphertextHex: LinkAuth.lowerHex(from: ctAndTag)
        )
        let decrypted = try PairingCrypto.decryptApprovedCredentials(response: approved, session: session)
        XCTAssertEqual(decrypted, creds)

        // Tampered ciphertext rejected
        var badCT = Array(ctAndTag)
        badCT[0] ^= 0x01
        var tampered = approved
        tampered.ciphertextHex = LinkAuth.lowerHex(from: Data(badCT))
        XCTAssertThrowsError(try PairingCrypto.decryptApprovedCredentials(response: tampered, session: session))

        // Outer deviceID mismatch rejected
        var wrongOuter = approved
        wrongOuter.deviceID = "fedcba9876543210"
        XCTAssertThrowsError(try PairingCrypto.decryptApprovedCredentials(response: wrongOuter, session: session))

        // Missing ciphertext rejected (no plaintext fallback!)
        let noCT = PairStatusResponse(status: "approved", protocol: 2, deviceID: deviceID)
        XCTAssertThrowsError(try PairingCrypto.decryptApprovedCredentials(response: noCT, session: session))

        // Label sanitizer strips quotes, backslashes, and controls
        XCTAssertEqual(
            PairingCrypto.sanitizeLabel("  My\"Mac\\Test\nName  ", maxBytes: 64, fallback: "Mac"),
            "MyMacTestName"
        )
    }

    func testRepairingClearsOldTombstoneAndRenameBumpsUpdatedAt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let reg = try SwitchDeviceRegistry(rootDirectory: root)

        let id = "0123456789abcdef"
        let key1 = LinkKey.generateRandom().hexString
        let key2 = LinkKey.generateRandom().hexString
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        try reg.upsertDevice(SwitchDeviceRecord(deviceID: id, deviceName: "Old Switch", model: "Switch OLED", linkKeyHex: key1), now: t0)
        try reg.removeDevice(id: id, now: t0.addingTimeInterval(10))
        XCTAssertNil(reg.device(id: id))
        XCTAssertNotNil(reg.allTombstones()[id])

        // Re-pair even within the same second as deletion must beat tombstone and remove it
        try reg.upsertDevice(SwitchDeviceRecord(deviceID: id, deviceName: "Repaired Switch", model: "Switch OLED", linkKeyHex: key2), now: t0.addingTimeInterval(10))
        let restored = try XCTUnwrap(reg.device(id: id))
        XCTAssertEqual(restored.deviceName, "Repaired Switch")
        XCTAssertEqual(restored.linkKeyHex, key2)
        XCTAssertNil(reg.allTombstones()[id])
        XCTAssertGreaterThan(restored.updatedAt ?? .distantPast, t0.addingTimeInterval(10))

        // Rename bumps updatedAt
        let prevUpdated = try XCTUnwrap(restored.updatedAt)
        let renamed = try reg.renameDevice(id: id, to: "Living Room Switch", now: prevUpdated)
        XCTAssertEqual(renamed.deviceName, "Living Room Switch")
        XCTAssertGreaterThan(renamed.updatedAt ?? .distantPast, prevUpdated)
    }

    func testHotspotProbeTargetsAlwaysIncludeDefaultRange() {
        let targets = LanDiscovery.buildProbeTargets(knownHosts: ["192.168.1.50"], includeHotspotRange: true)
        XCTAssertTrue(targets.contains("192.168.1.50"))
        for octet in 2...14 {
            XCTAssertTrue(targets.contains("172.20.10.\(octet)"))
        }
    }
}
