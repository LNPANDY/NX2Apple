import Foundation
import XCTest
@testable import SwitchSaveSync

final class ProtocolAndAuthTests: XCTestCase {
    func testFrameHeaderEncodeDecodeAndRejection() {
        let header = NXSyncFrameHeader(
            type: .pushSaveBegin,
            flags: [.endOfStream],
            seq: 42,
            payloadLength: 1024
        )
        let encoded = header.encode()
        XCTAssertEqual(encoded.count, NXSyncConstants.frameHeaderBytes)
        XCTAssertEqual(String(decoding: encoded.prefix(4), as: UTF8.self), "NXS1")
        XCTAssertEqual(NXSyncFrameHeader.decode(encoded), header)

        // Tampered magic
        var badMagic = encoded
        badMagic[0] = 0x00
        XCTAssertNil(NXSyncFrameHeader.decode(badMagic))

        // Exceeds max payload (> 1 MiB)
        let oversized = NXSyncFrameHeader(
            type: .dataChunk,
            flags: [],
            seq: 1,
            payloadLength: NXSyncConstants.maxFramePayload + 1
        ).encode()
        XCTAssertNil(NXSyncFrameHeader.decode(oversized))

        // Truncated length
        XCTAssertNil(NXSyncFrameHeader.decode(encoded.dropLast()))
    }

    func testTransientConnectErrorsAreRetriedAndAuthFailuresAreNot() {
        XCTAssertTrue(SwitchSyncClient.isTransientConnectError(SwitchSyncError.ioFailed("recv() failed: \(ECONNRESET)")))
        XCTAssertTrue(SwitchSyncClient.isTransientConnectError(SwitchSyncError.ioFailed("Connection closed by peer.")))
        XCTAssertTrue(SwitchSyncClient.isTransientConnectError(SwitchSyncError.connectionFailed("connect() failed: \(ECONNREFUSED)")))
        // Sleep timeout or explicit unreachable host must not be retried as a transient error
        XCTAssertFalse(SwitchSyncClient.isTransientConnectError(SwitchSyncError.connectionFailed("connect(192.168.1.99:45872) timed out: \(ETIMEDOUT)")))
        XCTAssertFalse(SwitchSyncClient.isTransientConnectError(SwitchSyncError.connectionFailed("connect(192.168.1.99:45872) failed: \(EHOSTUNREACH)")))
        XCTAssertFalse(SwitchSyncClient.isTransientConnectError(SwitchSyncError.unauthorized("HMAC authentication failed.")))
        XCTAssertFalse(SwitchSyncClient.isTransientConnectError(SwitchSyncError.serverAuthenticationFailed))
        XCTAssertFalse(SwitchSyncClient.isTransientConnectError(SwitchSyncError.protocolError("Invalid challenge payload.")))
    }

    func testChallengeResponseHMACSHA256MutualVerification() throws {
        let keyHex = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
        let key = try XCTUnwrap(LinkKey(hex: keyHex))
        let wrongKey = LinkKey.generateRandom()
        XCTAssertEqual(key.hexString, keyHex)

        let cNonce = Data(repeating: 0x11, count: 32)
        let sNonce = Data(repeating: 0x22, count: 32)
        let deviceID = "aabbccddeeff0011"

        let cMac = LinkAuth.clientMAC(linkKey: key, clientNonce: cNonce, serverNonce: sNonce, deviceID: deviceID)
        let sMac = LinkAuth.serverMAC(linkKey: key, serverNonce: sNonce, clientNonce: cNonce, deviceID: deviceID)
        XCTAssertEqual(cMac.count, 32)
        XCTAssertEqual(sMac.count, 32)
        XCTAssertNotEqual(cMac, sMac, "C2S and S2C MACs must be strictly domain-separated")

        XCTAssertTrue(LinkAuth.verifyClientMAC(
            hexMAC: LinkAuth.lowerHex(from: cMac),
            linkKey: key,
            clientNonce: cNonce,
            serverNonce: sNonce,
            deviceID: deviceID
        ))
        XCTAssertTrue(LinkAuth.verifyServerMAC(
            hexMAC: LinkAuth.lowerHex(from: sMac),
            linkKey: key,
            serverNonce: sNonce,
            clientNonce: cNonce,
            deviceID: deviceID
        ))

        // Wrong key, tampered deviceID, and swapped nonces must all be rejected
        XCTAssertFalse(LinkAuth.verifyClientMAC(
            hexMAC: LinkAuth.lowerHex(from: cMac),
            linkKey: wrongKey,
            clientNonce: cNonce,
            serverNonce: sNonce,
            deviceID: deviceID
        ))
        XCTAssertFalse(LinkAuth.verifyClientMAC(
            hexMAC: LinkAuth.lowerHex(from: cMac),
            linkKey: key,
            clientNonce: cNonce,
            serverNonce: sNonce,
            deviceID: "0000000000000000"
        ))
        XCTAssertFalse(LinkAuth.verifyServerMAC(
            hexMAC: LinkAuth.lowerHex(from: cMac),
            linkKey: key,
            serverNonce: sNonce,
            clientNonce: cNonce,
            deviceID: deviceID
        ))
    }

    func testHotspotProbeTargetsCoveriOSPersonalHotspotSubnet() {
        let hotspot = LanDiscovery.hotspotProbeHosts()
        XCTAssertEqual(hotspot.count, 13)
        XCTAssertEqual(hotspot.first, "172.20.10.2")
        XCTAssertEqual(hotspot.last, "172.20.10.14")

        let combined = LanDiscovery.buildProbeTargets(
            knownHosts: ["192.168.1.50", "172.20.10.5"],
            includeHotspotRange: true,
            extraHosts: ["192.168.1.50"]
        )
        XCTAssertEqual(combined.first, "192.168.1.50")
        XCTAssertEqual(combined.filter { $0 == "172.20.10.5" }.count, 1)
        XCTAssertEqual(combined.count, 14)
    }
}
