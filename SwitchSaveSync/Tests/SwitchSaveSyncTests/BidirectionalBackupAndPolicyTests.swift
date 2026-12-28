import Foundation
import XCTest
@testable import SwitchSaveSync

/// Regression tests for single-center iCloud, bidirectional pre-overwrite backups, and `pushOnlyToSwitch` policy.
final class BidirectionalBackupAndPolicyTests: XCTestCase {
    private var root: URL!
    private let titleID = "01008CF01BAAC000"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nx-bidir-backup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func writeSave(_ text: String, in saveDir: URL) throws {
        try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: saveDir.appendingPathComponent("slot1.sav"))
    }

    private func readSave(in saveDir: URL) throws -> String {
        try String(contentsOf: saveDir.appendingPathComponent("slot1.sav"), encoding: .utf8)
    }

    private func writeCloudArchive(_ text: String, to cloudFolder: URL, titleID: String) throws -> String {
        let stage = root.appendingPathComponent("pack-\(UUID().uuidString)/save", isDirectory: true)
        try writeSave(text, in: stage)
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: titleID, slot: 1)
        let packed = try XCTUnwrap(DMSyncArchive.writeAtomically(save: stage, titleID: titleID, device: "Mac", to: cloudFile))
        return try XCTUnwrap(packed.snapshot.hash)
    }

    /// Verifies `pushOnlyToSwitch` policy:
    /// 1) `onlyLocalChanged` -> auto-push to Switch after backing up the old Switch save.
    /// 2) `onlyRemoteChanged` -> return `.skippedRemoteNewer` without modifying cloud.
    /// 3) `bothChanged` -> return `.conflict` without overwriting either side.
    func testPushOnlyToSwitchPolicyPushesOnlyCloudNewerSkipsRemoteNewerAndBlocksConflict() throws {
        let fm = FileManager.default
        let key = LinkKey.generateRandom()
        let deviceID = "aabbccdd11223344"
        let server = try MockSwitchServer(
            deviceID: deviceID, deviceName: "Switch OLED", model: "Switch OLED",
            linkKey: key, savesRoot: root.appendingPathComponent("switch-srv", isDirectory: true)
        )
        server.start()
        defer { server.stop() }

        let reg = try SwitchDeviceRegistry(rootDirectory: root.appendingPathComponent("reg", isDirectory: true))
        try reg.upsertDevice(SwitchDeviceRecord(
            deviceID: deviceID, deviceName: "Switch OLED", model: "Switch OLED",
            linkKeyHex: key.hexString, lastHost: "127.0.0.1", lastPort: server.tcpPort
        ))

        let cloudFolder = root.appendingPathComponent("icloud", isDirectory: true)
        let backupsRoot = root.appendingPathComponent("local/save-backups", isDirectory: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)

        // Establish shared baseline v1
        try writeSave("v1-base", in: server.saveFolder(for: titleID))
        let client = SwitchSyncClient()
        defer { client.disconnect() }
        _ = try client.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: key, clientName: "Mac", expectedDeviceID: deviceID)

        let initOutcome = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot)
        )
        guard case .pulledFromSwitchToCloud = initOutcome else {
            return XCTFail("Expected initial pull, got \(initOutcome)")
        }

        // 1. Cloud advances to v2 -> pushOnlyToSwitch pushes to Switch after backing up Switch v1 to `<save>-backups/<stamp> switch`
        _ = try writeCloudArchive("v2-cloud", to: cloudFolder, titleID: titleID)
        let pushOutcome = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .pushOnlyToSwitch,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot, now: { Date(timeIntervalSince1970: 1_766_700_000) })
        )
        guard case .pushedFromCloudToSwitch = pushOutcome else {
            return XCTFail("Expected push under pushOnlyToSwitch, got \(pushOutcome)")
        }
        XCTAssertEqual(try readSave(in: server.saveFolder(for: titleID)), "v2-cloud")
        let switchBackups = try fm.contentsOfDirectory(atPath: backupsRoot.path).filter { SwitchSaveBackup.isAutoBackupName($0, side: "switch") }
        XCTAssertEqual(switchBackups.count, 1)
        XCTAssertEqual(
            try readSave(in: backupsRoot.appendingPathComponent(switchBackups[0]).appendingPathComponent("save")),
            "v1-base"
        )

        // 2. Switch advances to v3 -> pushOnlyToSwitch skips pull and returns `.skippedRemoteNewer`, keeping cloud at v2-cloud
        try writeSave("v3-switch", in: server.saveFolder(for: titleID))
        let skipRemote = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .pushOnlyToSwitch,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot)
        )
        guard case .skippedRemoteNewer = skipRemote else {
            return XCTFail("Expected skippedRemoteNewer, got \(skipRemote)")
        }
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: titleID, slot: 1)
        let unpackCheck = root.appendingPathComponent("check-cloud", isDirectory: true)
        _ = try XCTUnwrap(DMSyncArchive.readArchive(at: cloudFile, into: unpackCheck))
        XCTAssertEqual(try readSave(in: unpackCheck.appendingPathComponent("save")), "v2-cloud")

        // 3. Cloud also advances to v4-cloud (both changed) -> pushOnlyToSwitch returns `.conflict` leaving both untouched
        _ = try writeCloudArchive("v4-cloud", to: cloudFolder, titleID: titleID)
        let conflictOutcome = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .pushOnlyToSwitch,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot)
        )
        guard case .conflict = conflictOutcome else {
            return XCTFail("Expected conflict, got \(conflictOutcome)")
        }
        XCTAssertEqual(try readSave(in: server.saveFolder(for: titleID)), "v3-switch")
    }

    /// Verifies bidirectional pre-overwrite backup semantics for iCloud:
    /// 1) Backup failure aborts overwrite leaving the old cloud save and existing backups untouched.
    /// 2) Successful backup + publish prunes `cloud` backups to 10 without touching `switch` or `local` backups.
    /// 3) When `backupsRoot == nil`, falls back to scope-isolated `relayBackupsRoot` keeping 10 copies.
    func testPullSwitchToCloudBacksUpOldCloudArchivePrunesOnlyOnSuccessAndAbortsIfBackupFails() throws {
        let fm = FileManager.default
        let key = LinkKey.generateRandom()
        let deviceID = "1122aabb3344ccdd"
        let server = try MockSwitchServer(
            deviceID: deviceID, deviceName: "Switch Lite", model: "Switch Lite",
            linkKey: key, savesRoot: root.appendingPathComponent("srv-cloud-bkp", isDirectory: true)
        )
        server.start()
        defer { server.stop() }

        let reg = try SwitchDeviceRegistry(rootDirectory: root.appendingPathComponent("reg-cloud-bkp", isDirectory: true))
        try reg.upsertDevice(SwitchDeviceRecord(
            deviceID: deviceID, deviceName: "Switch Lite", model: "Switch Lite",
            linkKeyHex: key.hexString, lastHost: "127.0.0.1", lastPort: server.tcpPort
        ))

        let cloudFolder = root.appendingPathComponent("icloud-bkp", isDirectory: true)
        let backupsRoot = root.appendingPathComponent("game/save-backups", isDirectory: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupsRoot, withIntermediateDirectories: true)

        // Seed 10 old cloud backups + 2 switch backups
        for i in 1...10 {
            let name = String(format: "2026-01-%02d 10.00.00 cloud", i)
            try writeSave("old-cloud-\(i)", in: backupsRoot.appendingPathComponent(name).appendingPathComponent("save"))
        }
        for i in 1...2 {
            let name = String(format: "2026-01-%02d 10.00.00 switch", i)
            try writeSave("old-switch-\(i)", in: backupsRoot.appendingPathComponent(name).appendingPathComponent("save"))
        }

        let client = SwitchSyncClient()
        defer { client.disconnect() }
        _ = try client.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: key, clientName: "Mac", expectedDeviceID: deviceID)

        // Shared baseline v1
        try writeSave("v1-shared", in: server.saveFolder(for: titleID))
        let baseHash = try writeCloudArchive("v1-shared", to: cloudFolder, titleID: titleID)
        _ = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot)
        )

        // Switch advances to v2 while cloud backup fails -> abort overwrite, keep cloud at v1 and all 10 old cloud backups
        try writeSave("v2-from-switch", in: server.saveFolder(for: titleID))
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: titleID, slot: 1)
        XCTAssertThrowsError(try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(
                backupsRoot: backupsRoot,
                now: { Date(timeIntervalSince1970: 1_798_201_000) },
                beforeCloudBackupWrite: { _ in throw CocoaError(.fileWriteOutOfSpace) }
            )
        ))
        XCTAssertEqual(DMSyncArchive.inspectHeader(at: cloudFile)?.hash, baseHash, "Failed cloud backup must abort cloud overwrite")
        let cloudAfterFail = try fm.contentsOfDirectory(atPath: backupsRoot.path).filter { SwitchSaveBackup.isAutoBackupName($0, side: "cloud") }
        XCTAssertEqual(cloudAfterFail.count, 10)
        XCTAssertTrue(cloudAfterFail.contains("2026-01-01 10.00.00 cloud"), "Oldest cloud backup must not be pruned when publish fails")

        // Clear fault and sync -> old v1-shared backs up to `<save>-backups/<stamp> cloud` and prunes to 10 after publish (switch 2 intact)
        let okOutcome = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(
                backupsRoot: backupsRoot,
                now: { Date(timeIntervalSince1970: 1_798_202_000) }
            )
        )
        guard case .pulledFromSwitchToCloud = okOutcome else {
            return XCTFail("Expected pull success, got \(okOutcome)")
        }
        let cloudAfterOK = try fm.contentsOfDirectory(atPath: backupsRoot.path).filter { SwitchSaveBackup.isAutoBackupName($0, side: "cloud") }.sorted()
        let switchAfterOK = try fm.contentsOfDirectory(atPath: backupsRoot.path).filter { SwitchSaveBackup.isAutoBackupName($0, side: "switch") }
        XCTAssertEqual(cloudAfterOK.count, 10)
        XCTAssertFalse(cloudAfterOK.contains("2026-01-01 10.00.00 cloud"))
        XCTAssertEqual(switchAfterOK.count, 2, "Pruning cloud backups must never touch switch backups")
        let newestCloudBackup = try XCTUnwrap(cloudAfterOK.last)
        XCTAssertEqual(
            try readSave(in: backupsRoot.appendingPathComponent(newestCloudBackup).appendingPathComponent("save")),
            "v1-shared"
        )

        // backupsRoot == nil -> fall back to full scope-isolated `registry.relayBackupsRoot(scope:)` (CODE-13)
        try writeSave("v3-from-switch", in: server.saveFolder(for: titleID))
        let fallbackOutcome = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: nil, now: { Date(timeIntervalSince1970: 1_798_203_000) })
        )
        guard case .pulledFromSwitchToCloud = fallbackOutcome else {
            return XCTFail("Expected pull success with fallback backup root, got \(fallbackOutcome)")
        }
        let pinnedUID = reg.device(id: deviceID)?.preferredUserUID ?? ""
        let expectedScope = SwitchSyncScope(
            deviceID: deviceID,
            titleID: titleID,
            userUID: pinnedUID,
            slot: 1,
            includeDevice: true,
            cloudFileURL: cloudFile
        )
        let relayBackups = try fm.contentsOfDirectory(atPath: reg.relayBackupsRoot(scope: expectedScope).path)
            .filter { SwitchSaveBackup.isAutoBackupName($0, side: "cloud") }
        XCTAssertEqual(relayBackups.count, 1)

        // CODE-13: when requireExplicitBackupsRoot == true and backupsRoot == nil, reject write explicitly
        try writeSave("v4-must-not-write", in: server.saveFolder(for: titleID))
        let cloudHashBeforeReject = DMSyncArchive.inspectHeader(at: cloudFile)?.hash
        XCTAssertThrowsError(try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: nil, requireExplicitBackupsRoot: true)
        ))
        XCTAssertEqual(DMSyncArchive.inspectHeader(at: cloudFile)?.hash, cloudHashBeforeReject)
    }

    /// Verifies safety constraints before overwriting Switch:
    /// 1) Pull-backup write failure aborts push without skipping backup or pruning old `switch` backups.
    /// 2) Concurrent Switch change during backup pull returns `.conflict` via CAS/hash check.
    /// 3) Successful push prunes only the `switch` quota to the latest 10.
    func testPushCloudToSwitchBacksUpExistingSwitchSaveRespectsCASAndAbortsOnBackupFailure() throws {
        let fm = FileManager.default
        let key = LinkKey.generateRandom()
        let deviceID = "556677889900aabb"
        let server = try MockSwitchServer(
            deviceID: deviceID, deviceName: "Switch Pro", model: "Switch OLED",
            linkKey: key, savesRoot: root.appendingPathComponent("srv-sw-bkp", isDirectory: true)
        )
        server.start()
        defer { server.stop() }

        let reg = try SwitchDeviceRegistry(rootDirectory: root.appendingPathComponent("reg-sw-bkp", isDirectory: true))
        try reg.upsertDevice(SwitchDeviceRecord(
            deviceID: deviceID, deviceName: "Switch Pro", model: "Switch OLED",
            linkKeyHex: key.hexString, lastHost: "127.0.0.1", lastPort: server.tcpPort
        ))

        let cloudFolder = root.appendingPathComponent("icloud-sw-bkp", isDirectory: true)
        let backupsRoot = root.appendingPathComponent("game-sw/save-backups", isDirectory: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupsRoot, withIntermediateDirectories: true)

        for i in 1...10 {
            let name = String(format: "2026-02-%02d 08.00.00 switch", i)
            try writeSave("old-sw-\(i)", in: backupsRoot.appendingPathComponent(name).appendingPathComponent("save"))
        }
        try writeSave("keep-local", in: backupsRoot.appendingPathComponent("2026-02-01 08.00.00 local").appendingPathComponent("save"))

        let client = SwitchSyncClient()
        defer { client.disconnect() }
        _ = try client.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: key, clientName: "Mac", expectedDeviceID: deviceID)

        // Establish shared baseline v1
        try writeSave("switch-v1", in: server.saveFolder(for: titleID))
        _ = try writeCloudArchive("switch-v1", to: cloudFolder, titleID: titleID)
        _ = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot)
        )

        // Cloud advances to v2 while Switch backup write fails -> abort push, keep switch-v1 and all 10 old switch backups
        _ = try writeCloudArchive("cloud-v2", to: cloudFolder, titleID: titleID)
        XCTAssertThrowsError(try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(
                backupsRoot: backupsRoot,
                now: { Date(timeIntervalSince1970: 1_798_205_000) },
                beforeSwitchBackupWrite: { _ in throw CocoaError(.fileWriteNoPermission) }
            )
        ))
        XCTAssertEqual(try readSave(in: server.saveFolder(for: titleID)), "switch-v1", "Backup failure must abort push to Switch")
        let swAfterFail = try fm.contentsOfDirectory(atPath: backupsRoot.path).filter { SwitchSaveBackup.isAutoBackupName($0, side: "switch") }
        XCTAssertEqual(swAfterFail.count, 10)
        XCTAssertTrue(swAfterFail.contains("2026-02-01 08.00.00 switch"))

        // Switch changes between query and backup completion -> return `.conflict` without overwriting
        let saveFolder = server.saveFolder(for: titleID)
        server.onAfterQuery = {
            try? Data("switch-raced-v1.5".utf8).write(to: saveFolder.appendingPathComponent("slot1.sav"))
        }
        let raceOutcome = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot, now: { Date(timeIntervalSince1970: 1_798_206_000) })
        )
        server.onAfterQuery = nil
        server.onBeforePullPack = nil
        guard case .conflict = raceOutcome else {
            return XCTFail("Expected conflict when Switch changed before pre-push backup pull, got \(raceOutcome)")
        }
        XCTAssertEqual(try readSave(in: saveFolder), "switch-raced-v1.5")

        // Restore switch-v1 and push -> backs up switch-v1 as #11 and prunes to 10 after push, leaving local backups untouched
        try writeSave("switch-v1", in: saveFolder)
        let okPush = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot, now: { Date(timeIntervalSince1970: 1_798_207_000) })
        )
        guard case .pushedFromCloudToSwitch = okPush else {
            return XCTFail("Expected pushedFromCloudToSwitch, got \(okPush)")
        }
        XCTAssertEqual(try readSave(in: saveFolder), "cloud-v2")
        let swAfterOK = try fm.contentsOfDirectory(atPath: backupsRoot.path).filter { SwitchSaveBackup.isAutoBackupName($0, side: "switch") }.sorted()
        XCTAssertEqual(swAfterOK.count, 10)
        XCTAssertFalse(swAfterOK.contains("2026-02-01 08.00.00 switch"))
        XCTAssertTrue(fm.fileExists(atPath: backupsRoot.appendingPathComponent("2026-02-01 08.00.00 local").path))
        let newestSW = try XCTUnwrap(swAfterOK.last)
        XCTAssertEqual(
            try readSave(in: backupsRoot.appendingPathComponent(newestSW).appendingPathComponent("save")),
            "switch-v1"
        )
    }
}
