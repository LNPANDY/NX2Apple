import Darwin
import Foundation
import SwitchSaveSync
import XCTest
@testable import NXCore

final class SwitchDeviceSeedSyncTests: XCTestCase {
    private var tmpDir: URL!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nx-seed-sync-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    /// Skips with zero devicectl calls when Mac has no Switch registry or an empty registry.
    func testSkipsWithoutCommandWhenRegistryMissingOrEmpty() throws {
        var calls: [[String]] = []
        let missingRoot = tmpDir.appendingPathComponent("missing-root", isDirectory: true)
        let status1 = SwitchDeviceSeedSync.syncToDeviceIfPresent(
            xcrun: "/usr/bin/xcrun",
            device: "00008150-TEST",
            bundleID: "org.nxnative.shell.TEST",
            switchSyncRoot: missingRoot,
            runCommand: { cmd in
                calls.append(cmd)
                return 0
            }
        )
        XCTAssertEqual(status1, .skippedEmpty)
        XCTAssertTrue(calls.isEmpty)

        // Create empty registry.json
        let emptyRoot = tmpDir.appendingPathComponent("empty-root", isDirectory: true)
        _ = try SwitchDeviceRegistry(rootDirectory: emptyRoot)
        let status2 = SwitchDeviceSeedSync.syncToDeviceIfPresent(
            xcrun: "/usr/bin/xcrun",
            device: "00008150-TEST",
            bundleID: "org.nxnative.shell.TEST",
            switchSyncRoot: emptyRoot,
            runCommand: { cmd in
                calls.append(cmd)
                return 0
            }
        )
        XCTAssertEqual(status2, .skippedEmpty)
        XCTAssertTrue(calls.isEmpty)
    }

    /// When paired Switches exist: writes a 0600 redacted manifest (no local IP), copies to `Documents/.nxsync-seed.json`, and deletes the temp file.
    func testPushesSanitized0600SeedAndDeletesTempFileAfterwards() throws {
        let root = tmpDir.appendingPathComponent("populated-root", isDirectory: true)
        let reg = try SwitchDeviceRegistry(rootDirectory: root)
        let keyHex = LinkKey.generateRandom().hexString
        let now = Date(timeIntervalSince1970: 1_800_010_000)

        try reg.upsertDevice(SwitchDeviceRecord(
            deviceID: "aabb1122ccdd3344",
            deviceName: "Switch Lite",
            model: "Switch Lite",
            linkKeyHex: keyHex,
            lastHost: "192.168.31.12",
            lastPort: 45872,
            lastSeen: now,
            lastGeneration: 17,
            preferredUserUID: "00112233445566778899aabbccddeeff",
            updatedAt: now
        ))

        var capturedSourcePath: String?
        var capturedCmd: [String] = []
        var capturedPayload: String?
        var capturedMode: mode_t = 0
        var logs: [String] = []

        let status = SwitchDeviceSeedSync.syncToDeviceIfPresent(
            xcrun: "/usr/bin/xcrun",
            device: "00008150-TEST",
            bundleID: "org.nxnative.shell.TEST",
            switchSyncRoot: root,
            runCommand: { cmd in
                capturedCmd = cmd
                if let idx = cmd.firstIndex(of: "--source"), idx + 1 < cmd.count {
                    let src = cmd[idx + 1]
                    capturedSourcePath = src
                    capturedPayload = try? String(contentsOfFile: src, encoding: .utf8)
                    var st = stat()
                    if stat(src, &st) == 0 {
                        capturedMode = st.st_mode & 0o777
                    }
                }
                return 0
            },
            log: { logs.append($0) }
        )

        XCTAssertEqual(status, .synced(deviceCount: 1, tombstoneCount: 0))
        XCTAssertEqual(capturedMode, 0o600, "Temp seed file must use 0600 permissions")
        XCTAssertTrue(capturedCmd.contains("devicectl"))
        XCTAssertTrue(capturedCmd.contains("Documents/.nxsync-seed.json"))
        XCTAssertTrue(capturedCmd.contains("appDataContainer"))
        XCTAssertTrue(capturedCmd.contains("org.nxnative.shell.TEST"))
        XCTAssertFalse(capturedCmd.contains("--remove-existing-content"), "Must never pass --remove-existing-content")

        let payload = try XCTUnwrap(capturedPayload)
        XCTAssertFalse(payload.contains("192.168.31.12"), "Seed manifest must never leak local LAN IP")
        XCTAssertFalse(payload.contains("lastHost"))
        let decoded = try SwitchDeviceManifestSync.decodeManifest(Data(payload.utf8))
        XCTAssertEqual(decoded.devices.count, 1)
        XCTAssertEqual(decoded.devices[0].deviceID, "aabb1122ccdd3344")
        XCTAssertEqual(decoded.devices[0].linkKeyHex, keyHex)

        // Temp file must be removed after command completes
        let tempPath = try XCTUnwrap(capturedSourcePath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempPath), "Temp seed file must be deleted after copy")
        // Logs must never contain plaintext keys
        let joinedLogs = logs.joined()
        XCTAssertFalse(joinedLogs.contains(keyHex))
    }

    /// Copy failures (e.g. locked device) log a redacted warning, return `.failed`, never throw or leak keys, and still delete the temp file.
    func testCopyFailureLogsRedactedWarningAndDeletesTempFile() throws {
        let root = tmpDir.appendingPathComponent("fail-root", isDirectory: true)
        let reg = try SwitchDeviceRegistry(rootDirectory: root)
        let keyHex = LinkKey.generateRandom().hexString
        try reg.upsertDevice(SwitchDeviceRecord(
            deviceID: "ffeeddcc11223344",
            deviceName: "Switch OLED",
            model: "Switch OLED",
            linkKeyHex: keyHex
        ))

        var capturedSourcePath: String?
        var logs: [String] = []
        let status = SwitchDeviceSeedSync.syncToDeviceIfPresent(
            xcrun: "/usr/bin/xcrun",
            device: "00008150-LOCKED",
            bundleID: "org.nxnative.shell.TEST",
            switchSyncRoot: root,
            runCommand: { cmd in
                if let idx = cmd.firstIndex(of: "--source"), idx + 1 < cmd.count {
                    capturedSourcePath = cmd[idx + 1]
                }
                return 1
            },
            log: { logs.append($0) }
        )

        XCTAssertEqual(status, .failed(reason: "exit 1"))
        let tempPath = try XCTUnwrap(capturedSourcePath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempPath))
        XCTAssertFalse(logs.joined().contains(keyHex), "Failure log must never leak link key")
    }
}
