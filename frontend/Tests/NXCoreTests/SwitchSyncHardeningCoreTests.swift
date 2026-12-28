import Foundation
import SwitchSaveSync
import XCTest
@testable import NXCore

/// Regressions covering CODE-01 (Bridge manual auth snapshot), CODE-02 (unified cloud check), and CODE-07 (CloudSaveNow deferred prune + transaction).
final class SwitchSyncHardeningCoreTests: XCTestCase {
    private var root: URL!
    private let titleID = "0100ABCDEF123456"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nxcore-hardening-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private final class MockDirectTransport: SwitchSyncClientTransport, @unchecked Sendable {
        var switchArchiveURL: URL?
        var switchHash: String = ""
        var pullCount = 0
        var pushCount = 0

        func discover(knownHosts: [String], timeout: TimeInterval) -> [DiscoveredSwitch] { [] }

        func queryTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool) throws -> (response: QuerySavesResponse, item: SaveStatusItem) {
            let item = SaveStatusItem(
                titleID: titleID, exists: !switchHash.isEmpty, busy: false, hash: switchHash,
                saved: 1_750_000_000, size: 64, files: switchHash.isEmpty ? 0 : 1
            )
            return (QuerySavesResponse(runningTitle: "", generation: 2, items: [item]), item)
        }

        func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, to destinationURL: URL) throws -> (result: DMSyncArchiveResult, done: PullSaveDone) {
            pullCount += 1
            guard let src = switchArchiveURL else { throw SwitchSyncError.notFound("none") }
            try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: destinationURL)
            try FileManager.default.copyItem(at: src, to: destinationURL)
            let verified = try XCTUnwrap(DMSyncArchive.readArchive(at: destinationURL, into: nil))
            return (verified, PullSaveDone(hash: verified.snapshot.hash ?? "", archiveBytes: verified.bytes, generation: 2))
        }

        func pushTitle(device: SwitchDeviceRecord, host: String, titleID: String, archiveURL: URL, expectedHash: String, includeDevice: Bool) throws -> PushSaveOK {
            pushCount += 1
            let verified = try XCTUnwrap(DMSyncArchive.readArchive(at: archiveURL, into: nil))
            let newHash = verified.snapshot.hash ?? ""
            switchHash = newHash
            return PushSaveOK(hash: newHash, generation: 3)
        }

        func relaySyncWithCloud(
            device: SwitchDeviceRecord, host: String, titleID: String, registry: SwitchDeviceRegistry,
            cloudFolder: URL, slot: Int, includeDevice: Bool, resolution: SwitchSyncConflictResolution?,
            expectedSnapshots: SwitchSyncExpectedSnapshots?, authorization: SwitchManualWriteAuthorization?,
            directionPolicy: SwitchSyncDirectionPolicy, backupHooks: SwitchSyncBackupHooks?
        ) throws -> SwitchTitleSyncOutcome {
            .alreadyInStep(hash: switchHash)
        }
    }

    // MARK: - CODE-01: SwitchSyncBridge manual authorization snapshot drift guard (zero writes)

    func testCODE01BridgeDirectPullAndPushRejectStaleAuthorizationWithZeroWrites() throws {
        let fm = FileManager.default
        let reg = try SwitchDeviceRegistry(rootDirectory: root.appendingPathComponent("reg", isDirectory: true))
        let dev = SwitchDeviceRecord(
            deviceID: "1122334455667788", deviceName: "OLED", model: "Switch OLED",
            linkKeyHex: LinkKey.generateRandom().hexString, lastHost: "192.168.1.9"
        )
        try reg.upsertDevice(dev)

        let remoteDir = root.appendingPathComponent("remote/save", isDirectory: true)
        try fm.createDirectory(at: remoteDir, withIntermediateDirectories: true)
        try Data("switch-v1".utf8).write(to: remoteDir.appendingPathComponent("slot.sav"))
        let remoteBundle = root.appendingPathComponent("remote.dmsync")
        let packedRemote = try XCTUnwrap(DMSyncArchive.packSave(save: remoteDir, titleID: titleID, device: "Switch", to: remoteBundle))
        let remoteHash = try XCTUnwrap(packedRemote.snapshot.hash)

        let localSave = root.appendingPathComponent("local/save", isDirectory: true)
        try fm.createDirectory(at: localSave, withIntermediateDirectories: true)
        try Data("mac-v1".utf8).write(to: localSave.appendingPathComponent("slot.sav"))
        let localHash = try XCTUnwrap(CloudSaveCheck.localSave(save: localSave, includeDevice: true)?.hash)

        let transport = MockDirectTransport()
        transport.switchArchiveURL = remoteBundle
        transport.switchHash = remoteHash

        // 1) Wrong device ID -> reject, 0 writes
        let wrongDeviceAuth = SwitchManualWriteAuthorization(
            direction: .switchToLocal,
            deviceID: "9999999999999999",
            titleID: titleID,
            slot: 1,
            includeDevice: true,
            localSavePath: localSave.standardizedFileURL.path,
            expectedSwitchState: .present(hash: remoteHash),
            expectedLocalState: .present(hash: localHash)
        )
        XCTAssertThrowsError(try SwitchSyncBridge.pullSwitchToMacLocal(
            device: dev, host: "192.168.1.9", titleID: titleID, localSave: localSave,
            slot: 1, includeDevice: true, authorization: wrongDeviceAuth,
            registry: reg, transport: transport, isMacGameRunning: { false }
        )) { err in
            if case SwitchBridgeFailure.authorizationStale = err {} else { XCTFail("Expected authorizationStale, got \(err)") }
        }
        XCTAssertEqual(transport.pullCount, 0)
        XCTAssertEqual(try Data(contentsOf: localSave.appendingPathComponent("slot.sav")), Data("mac-v1".utf8))

        // 2) Direction flip (localToSwitch auth passed to pull) -> reject, 0 writes
        let wrongDirAuth = SwitchManualWriteAuthorization(
            direction: .localToSwitch,
            deviceID: dev.deviceID,
            titleID: titleID,
            slot: 1,
            includeDevice: true,
            localSavePath: localSave.standardizedFileURL.path,
            expectedSwitchState: .present(hash: remoteHash),
            expectedLocalState: .present(hash: localHash)
        )
        XCTAssertThrowsError(try SwitchSyncBridge.pullSwitchToMacLocal(
            device: dev, host: "192.168.1.9", titleID: titleID, localSave: localSave,
            slot: 1, includeDevice: true, authorization: wrongDirAuth,
            registry: reg, transport: transport, isMacGameRunning: { false }
        )) { err in
            if case SwitchBridgeFailure.authorizationStale = err {} else { XCTFail("Expected authorizationStale, got \(err)") }
        }
        XCTAssertEqual(transport.pullCount, 0)

        // 3) Local save drift after confirm -> pushMacLocalToSwitch rejects with 0 pushes
        let pushAuth = SwitchManualWriteAuthorization(
            direction: .localToSwitch,
            deviceID: dev.deviceID,
            titleID: titleID,
            slot: 1,
            includeDevice: true,
            localSavePath: localSave.standardizedFileURL.path,
            expectedSwitchState: .present(hash: remoteHash),
            expectedLocalState: .present(hash: localHash)
        )
        try Data("mac-v2-mutated".utf8).write(to: localSave.appendingPathComponent("slot.sav"))
        XCTAssertThrowsError(try SwitchSyncBridge.pushMacLocalToSwitch(
            device: dev, host: "192.168.1.9", titleID: titleID, localSave: localSave,
            slot: 1, includeDevice: true, authorization: pushAuth,
            registry: reg, transport: transport, isMacGameRunning: { false }
        )) { err in
            if case SwitchBridgeFailure.authorizationStale = err {} else { XCTFail("Expected authorizationStale, got \(err)") }
        }
        XCTAssertEqual(transport.pushCount, 0)
        XCTAssertEqual(transport.switchHash, remoteHash)
    }

    // MARK: - CODE-02: Unified cloud check distinguishes all 6 states explicitly

    func testCODE02InspectCloudStateDistinguishesDisabledAbsentPlaceholderCorruptAndValid() throws {
        let fm = FileManager.default
        let cloudRoot = root.appendingPathComponent("cloud-inspect", isDirectory: true)
        let cloudDir = cloudRoot.appendingPathComponent(titleID, isDirectory: true)
        try fm.createDirectory(at: cloudDir, withIntermediateDirectories: true)
        let cloudFile = cloudDir.appendingPathComponent("save.dmsync")

        // 1) disabled
        XCTAssertEqual(SwitchSyncBridge.inspectCloudState(cloudFolder: nil, titleID: titleID, slot: 1), .disabled)

        // 2) absent
        XCTAssertEqual(SwitchSyncBridge.inspectCloudState(cloudFolder: cloudRoot, titleID: titleID, slot: 1), .absent)

        // 3) placeholder (.save.dmsync.icloud)
        let placeholder = DMSyncArchive.iCloudPlaceholderURL(for: cloudFile)
        try Data("placeholder".utf8).write(to: placeholder)
        if case .placeholder = SwitchSyncBridge.inspectCloudState(cloudFolder: cloudRoot, titleID: titleID, slot: 1) {} else {
            XCTFail("Expected .placeholder")
        }
        try fm.removeItem(at: placeholder)

        // 4) corrupt (invalid DMSYNC1 bytes, never falls back to inspectHeader)
        try Data("not-a-valid-dmsync-archive".utf8).write(to: cloudFile)
        if case .corrupt(let rawSHA) = SwitchSyncBridge.inspectCloudState(cloudFolder: cloudRoot, titleID: titleID, slot: 1) {
            XCTAssertFalse((rawSHA ?? "").isEmpty, "Corrupt cloud archive must expose raw SHA-256 for A->B drift detection")
        } else {
            XCTFail("Expected .corrupt")
        }

        // 5) valid
        let srcSave = root.appendingPathComponent("src-valid/save", isDirectory: true)
        try fm.createDirectory(at: srcSave, withIntermediateDirectories: true)
        try Data("healthy".utf8).write(to: srcSave.appendingPathComponent("slot.sav"))
        let packed = try XCTUnwrap(DMSyncArchive.packSave(save: srcSave, titleID: titleID, device: "Mac", to: cloudFile, includeDevice: false))
        if case .valid(let hash, let canon, _, _, _, _) = SwitchSyncBridge.inspectCloudState(cloudFolder: cloudRoot, titleID: titleID, slot: 1) {
            XCTAssertEqual(hash, packed.snapshot.hash)
            XCTAssertEqual(canon, packed.canonicalNativeHash ?? packed.snapshot.hash)
        } else {
            XCTFail("Expected .valid")
        }
    }

    // MARK: - CODE-07: CloudSaveNow never prunes existing 10 cloud backups on failed push, only after success

    func testCODE07CloudSaveNowFailureDoesNotPruneExistingCloudBackupsPrematurely() throws {
        let fm = FileManager.default
        let localSave = root.appendingPathComponent("c07/save", isDirectory: true)
        try fm.createDirectory(at: localSave, withIntermediateDirectories: true)
        try Data("v1".utf8).write(to: localSave.appendingPathComponent("slot.sav"))

        let cloudFile = root.appendingPathComponent("c07-cloud/\(titleID)/save.dmsync")
        try fm.createDirectory(at: cloudFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let v1Packed = try XCTUnwrap(DMSyncArchive.packSave(save: localSave, titleID: titleID, device: "Mac", to: cloudFile, includeDevice: false))
        let v1Hash = try XCTUnwrap(v1Packed.snapshot.hash)
        XCTAssertTrue(CloudSaveCheck.writeBase(save: localSave, hash: v1Hash))

        // Seed 10 existing cloud backups in save-backups
        let backupsRoot = URL(fileURLWithPath: localSave.path + "-backups", isDirectory: true)
        try fm.createDirectory(at: backupsRoot, withIntermediateDirectories: true)
        for i in 1...10 {
            let name = String(format: "2026-01-01 00.00.%02d cloud", i)
            let dir = backupsRoot.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("old-\(i)".utf8).write(to: dir.appendingPathComponent("marker.txt"))
        }

        // Modify local save to v2 (triggers onlyLocalChanged -> pushLocal)
        try Data("v2-local".utf8).write(to: localSave.appendingPathComponent("slot.sav"))
        let plan = CloudSaveNow.SyncPlan(titleID: titleID, gameName: "TestGame", save: localSave, cloudFile: cloudFile, includeDevice: false)

        // 1) Game launches during beforeReplace causing push failure -> keep all 10 existing backups
        var calls = 0
        let failedResult = CloudSaveNow.syncNow(
            plan: plan,
            isRunning: {
                calls += 1
                // Return false on first two top checks, then true inside coordinated beforeReplace to simulate mid-sync game launch
                return calls >= 3
            },
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        XCTAssertEqual(failedResult, .failure(.gameRunning))
        let afterFailBackups = try fm.contentsOfDirectory(atPath: backupsRoot.path).filter { $0.hasSuffix(" cloud") }
        XCTAssertTrue(afterFailBackups.contains("2026-01-01 00.00.01 cloud"), "Failed push must never prematurely prune oldest existing cloud backup")
        XCTAssertGreaterThanOrEqual(afterFailBackups.count, 10)

        // 2) Successful push when idle prunes to 10 while keeping the newest backup
        let okResult = CloudSaveNow.syncNow(
            plan: plan,
            isRunning: { false },
            now: { Date(timeIntervalSince1970: 1_800_000_100) }
        )
        guard case .success(.pushed(let newBackup)) = okResult else {
            return XCTFail("Expected pushed success, got \(okResult)")
        }
        let newBackupURL = try XCTUnwrap(newBackup)
        let afterSuccessBackups = try fm.contentsOfDirectory(atPath: backupsRoot.path).filter { $0.hasSuffix(" cloud") }
        XCTAssertEqual(afterSuccessBackups.count, 10, "Successful publish should prune cloud backups back to 10")
        XCTAssertTrue(afterSuccessBackups.contains(newBackupURL.lastPathComponent), "Newest cloud backup must be protected")
    }
}
