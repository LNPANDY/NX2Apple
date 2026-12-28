import Foundation
import XCTest
@testable import SwitchSaveSync

/// Deterministic SwitchSaveSync regression tests covering the Astra joint review:
/// - CODE-01: manual write authorization snapshots (wrong device, wrong slot, absent->present, corrupt A->B, direction flip write nothing)
/// - CODE-06: unpack disk write failures abort without raw fallback, corrupt originals go to `-rescue`, atomic same-volume publish
/// - CODE-13: numeric suffix sorting for 12 same-second backups (`2 < 10`, pruning removes oldest 2 instead of #10)
/// - PLAN-07: missing cloud or Switch save after a baseline symmetrically prompts recovery/conflict instead of silently resurrecting
final class AuthorizationAndAtomicBackupTests: XCTestCase {
    private var root: URL!
    private let titleID = "01008CF01BAAC000"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nx-auth-backup-\(UUID().uuidString)", isDirectory: true)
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

    private func writeCloudArchive(_ text: String, to cloudFolder: URL, titleID: String, slot: Int = 1) throws -> String {
        let stage = root.appendingPathComponent("pack-\(UUID().uuidString)/save", isDirectory: true)
        try writeSave(text, in: stage)
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: titleID, slot: slot)
        let packed = try XCTUnwrap(DMSyncArchive.writeAtomically(save: stage, titleID: titleID, device: "Mac", to: cloudFile))
        return try XCTUnwrap(packed.snapshot.hash)
    }

    /// CODE-01: wrong device, wrong slot, absent->present, corrupt A->B, and direction flip must all throw authorizationStale with zero writes.
    func testManualWriteAuthorizationRejectsDeviceSlotCorruptDriftAndDirectionFlipWithZeroWrites() throws {
        let fm = FileManager.default
        let key = LinkKey.generateRandom()
        let deviceA = "1111222233334444"
        let deviceB = "5555666677778888"
        let server = try MockSwitchServer(
            deviceID: deviceA, deviceName: "Switch A", model: "Switch OLED",
            linkKey: key, savesRoot: root.appendingPathComponent("srv-a", isDirectory: true)
        )
        server.start()
        defer { server.stop() }

        let reg = try SwitchDeviceRegistry(rootDirectory: root.appendingPathComponent("reg", isDirectory: true))
        try reg.upsertDevice(SwitchDeviceRecord(
            deviceID: deviceA, deviceName: "Switch A", model: "Switch OLED",
            linkKeyHex: key.hexString, lastHost: "127.0.0.1", lastPort: server.tcpPort
        ))

        let cloudFolder = root.appendingPathComponent("icloud", isDirectory: true)
        let backupsRoot = root.appendingPathComponent("backups", isDirectory: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)

        try writeSave("switch-v1", in: server.saveFolder(for: titleID))
        let cloudHashV1 = try writeCloudArchive("cloud-v1", to: cloudFolder, titleID: titleID)
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: titleID, slot: 1)

        let client = SwitchSyncClient()
        defer { client.disconnect() }
        _ = try client.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: key, clientName: "Mac", expectedDeviceID: deviceA)

        let query = try client.querySaves(titleIDs: [titleID], userUID: "", includeDevice: true)
        let switchHashV1 = try XCTUnwrap(query.items.first?.hash)

        // 1. Wrong device (authorized for deviceB, executed on deviceA) -> zero writes
        let wrongDeviceAuth = SwitchManualWriteAuthorization(
            direction: .switchToCloud,
            deviceID: deviceB,
            titleID: titleID,
            slot: 1,
            includeDevice: true,
            cloudFilePath: cloudFile.path,
            expectedSwitchState: .present(hash: switchHashV1),
            expectedCloudState: .present(hash: cloudHashV1)
        )
        XCTAssertThrowsError(try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceA, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, slot: 1, authorization: wrongDeviceAuth,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot)
        )) { err in
            guard case SwitchSyncError.authorizationStale = err else {
                return XCTFail("Expected authorizationStale, got \(err)")
            }
        }
        XCTAssertEqual(DMSyncArchive.inspectHeader(at: cloudFile)?.hash, cloudHashV1)

        // 2. Wrong slot (authorized for slot 2, executed on slot 1) -> zero writes
        let wrongSlotAuth = SwitchManualWriteAuthorization(
            direction: .switchToCloud,
            deviceID: deviceA,
            titleID: titleID,
            slot: 2,
            includeDevice: false,
            cloudFilePath: cloudFile.path,
            expectedSwitchState: .present(hash: switchHashV1),
            expectedCloudState: .present(hash: cloudHashV1)
        )
        XCTAssertThrowsError(try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceA, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, slot: 1, authorization: wrongSlotAuth,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot)
        )) { err in
            guard case SwitchSyncError.authorizationStale = err else {
                return XCTFail("Expected authorizationStale, got \(err)")
            }
        }
        XCTAssertEqual(DMSyncArchive.inspectHeader(at: cloudFile)?.hash, cloudHashV1)

        // 3. Corrupt A -> corrupt B: cloud changed from corrupt A to corrupt B before execution -> refuse write
        try Data("corrupt-payload-AAA".utf8).write(to: cloudFile)
        let corruptAInspection = DMSyncArchive.inspectCloudArchive(in: cloudFolder, cloudFile: cloudFile, expectedTitleID: titleID)
        guard case .corrupt(let corruptAVersion) = corruptAInspection else {
            return XCTFail("Expected corrupt A")
        }
        try Data("corrupt-payload-BBB".utf8).write(to: cloudFile)
        let corruptAAuth = SwitchManualWriteAuthorization(
            direction: .switchToCloud,
            deviceID: deviceA,
            titleID: titleID,
            slot: 1,
            includeDevice: true,
            cloudFilePath: cloudFile.path,
            expectedSwitchState: .present(hash: switchHashV1),
            expectedCloudState: .corrupt(rawFileSHA256: corruptAVersion.rawFileSHA256)
        )
        XCTAssertThrowsError(try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceA, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, slot: 1, authorization: corruptAAuth,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot)
        )) { err in
            guard case SwitchSyncError.authorizationStale = err else {
                return XCTFail("Expected authorizationStale for corrupt A -> corrupt B, got \(err)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: cloudFile), Data("corrupt-payload-BBB".utf8))

        // 4. Absent -> present: authorized as absent cloud, but valid archive appeared before execution -> zero writes
        let cloudHashV2 = try writeCloudArchive("cloud-v2-raced", to: cloudFolder, titleID: titleID)
        let absentCloudAuth = SwitchManualWriteAuthorization(
            direction: .switchToCloud,
            deviceID: deviceA,
            titleID: titleID,
            slot: 1,
            includeDevice: true,
            cloudFilePath: cloudFile.path,
            expectedSwitchState: .present(hash: switchHashV1),
            expectedCloudState: .absent
        )
        XCTAssertThrowsError(try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceA, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, slot: 1, authorization: absentCloudAuth,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot)
        )) { err in
            guard case SwitchSyncError.authorizationStale = err else {
                return XCTFail("Expected authorizationStale when absent became present, got \(err)")
            }
        }
        XCTAssertEqual(DMSyncArchive.inspectHeader(at: cloudFile)?.hash, cloudHashV2)

        // 5. Direction flip guard: authorized cloudToSwitch, but cloud was deleted -> never pull Switch, throw authorizationStale
        try fm.removeItem(at: cloudFile)
        let flipDirectionAuth = SwitchManualWriteAuthorization(
            direction: .cloudToSwitch,
            deviceID: deviceA,
            titleID: titleID,
            slot: 1,
            includeDevice: true,
            cloudFilePath: cloudFile.path,
            expectedSwitchState: .present(hash: switchHashV1),
            expectedCloudState: .present(hash: cloudHashV2)
        )
        XCTAssertThrowsError(try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceA, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, slot: 1, authorization: flipDirectionAuth,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot)
        )) { err in
            guard case SwitchSyncError.authorizationStale = err else {
                return XCTFail("Expected authorizationStale when cloud disappeared, got \(err)")
            }
        }
        XCTAssertFalse(fm.fileExists(atPath: cloudFile.path), "Must not reverse direction and upload Switch to cloud")
        XCTAssertEqual(try readSave(in: server.saveFolder(for: titleID)), "switch-v1")
    }

    /// CODE-06: unpack I/O failure for a verified healthy archive must abort without falling back to raw `save.dmsync`,
    /// corrupt originals save to `-rescue` outside restore lists, and healthy backups publish atomically with no partial staging.
    func testRealExtractionWriteFailureAbortsBackupAndCorruptArchiveUsesRescueDirectory() throws {
        let fm = FileManager.default
        let save = root.appendingPathComponent("src/save", isDirectory: true)
        try writeSave("healthy-payload", in: save)
        let archiveURL = root.appendingPathComponent("healthy.dmsync")
        _ = try XCTUnwrap(DMSyncArchive.packSave(save: save, titleID: titleID, device: "Mac", to: archiveURL))

        let backupsRoot = root.appendingPathComponent("save-backups", isDirectory: true)
        try fm.createDirectory(at: backupsRoot, withIntermediateDirectories: true)

        // 1. Real unpack I/O failure: place a conflicting file in staging so open/mkdir fails
        XCTAssertThrowsError(try SwitchSaveBackup.backupArchive(
            at: archiveURL,
            toBackupsRoot: backupsRoot,
            side: "cloud",
            now: Date(timeIntervalSince1970: 1_798_300_000),
            extractIntoStaging: { src, staging in
                // Place a regular file named "save" in staging so mkdir/open("save/slot1.sav") fails with ENOTDIR/EEXIST
                try Data("blocker".utf8).write(to: staging.appendingPathComponent("save"))
                return try DMSyncArchive.extractVerifiedArchive(at: src, into: staging, fileManager: fm)
            },
            fileManager: fm
        )) { err in
            guard case SwitchSyncError.ioFailed = err else {
                return XCTFail("Expected ioFailed on real extraction write error, got \(err)")
            }
        }
        let entriesAfterFail = try fm.contentsOfDirectory(atPath: backupsRoot.path)
        XCTAssertTrue(entriesAfterFail.isEmpty, "Failed extraction must leave zero visible backup or bare save.dmsync: \(entriesAfterFail)")

        // 2. Corrupt archive -> saved only under `cloud-rescue`, excluded from `isAutoBackupName(..., side: "cloud")` with no save/ payload
        let corruptURL = root.appendingPathComponent("corrupt.dmsync")
        try Data("NOT_A_VALID_DMSYNC".utf8).write(to: corruptURL)
        let rescueDir = try SwitchSaveBackup.backupArchive(
            at: corruptURL,
            toBackupsRoot: backupsRoot,
            side: "cloud",
            now: Date(timeIntervalSince1970: 1_798_300_000),
            allowCorruptRescue: true,
            fileManager: fm
        )
        XCTAssertTrue(SwitchSaveBackup.isAutoBackupName(rescueDir.lastPathComponent, side: "cloud-rescue"))
        XCTAssertFalse(SwitchSaveBackup.isAutoBackupName(rescueDir.lastPathComponent, side: "cloud"))
        XCTAssertFalse(SwitchSaveBackup.backupDirectoryHasSavePayload(rescueDir))
        XCTAssertEqual(SwitchSaveBackup.loadMetadata(in: rescueDir)?.isRescueCopy, true)

        // 3. Healthy archive atomic publish -> complete save/ and metadata with no leftover .backup-stage-*
        let healthyDir = try SwitchSaveBackup.backupArchive(
            at: archiveURL,
            toBackupsRoot: backupsRoot,
            side: "cloud",
            now: Date(timeIntervalSince1970: 1_798_300_000),
            metadata: SwitchBackupMetadata(side: "cloud", deviceID: "aabbccdd11223344", deviceName: "Switch OLED", playerSlot: 1),
            fileManager: fm
        )
        XCTAssertTrue(SwitchSaveBackup.isAutoBackupName(healthyDir.lastPathComponent, side: "cloud"))
        XCTAssertTrue(SwitchSaveBackup.backupDirectoryHasSavePayload(healthyDir))
        XCTAssertEqual(try readSave(in: healthyDir.appendingPathComponent("save")), "healthy-payload")
        XCTAssertEqual(SwitchSaveBackup.loadMetadata(in: healthyDir)?.shortDeviceID, "3344")
        let hiddenLeftovers = try fm.contentsOfDirectory(atPath: backupsRoot.path).filter { $0.hasPrefix(".backup-stage-") }
        XCTAssertTrue(hiddenLeftovers.isEmpty)
    }

    /// CODE-13: Pruning 12 same-second backups to 10 must sort numerically (2 < 10), deleting #1 and #2 and keeping #3...#12.
    func testSameSecondTwelveBackupsSortAndPruneNumerically() throws {
        let fm = FileManager.default
        let backupsRoot = root.appendingPathComponent("same-sec-backups", isDirectory: true)
        let sameDate = Date(timeIntervalSince1970: 1_798_400_000)
        let stamp = SwitchSaveBackup.backupTimestamp(sameDate)

        var createdNames: [String] = []
        for idx in 1...12 {
            let save = root.appendingPathComponent("src-\(idx)/save", isDirectory: true)
            try writeSave("payload-\(idx)", in: save)
            let archive = root.appendingPathComponent("arc-\(idx).dmsync")
            _ = try XCTUnwrap(DMSyncArchive.packSave(save: save, titleID: titleID, device: "Mac", to: archive))
            let dir = try SwitchSaveBackup.backupArchive(
                at: archive,
                toBackupsRoot: backupsRoot,
                side: "cloud",
                now: sameDate,
                prune: false,
                fileManager: fm
            )
            createdNames.append(dir.lastPathComponent)
        }

        XCTAssertEqual(createdNames.first, "\(stamp) cloud")
        XCTAssertEqual(createdNames[1], "\(stamp) cloud 2")
        XCTAssertEqual(createdNames[9], "\(stamp) cloud 10")
        XCTAssertEqual(createdNames[11], "\(stamp) cloud 12")

        // Verify numeric ordering: 2 < 10 < 12
        let sorted = createdNames.reversed().sorted(by: SwitchSaveBackup.compareBackupNames)
        XCTAssertEqual(sorted, createdNames)

        // Prune to 10: must drop oldest 1 and 2 and keep 3...12 (never drop 10 before 2)
        SwitchSaveBackup.pruneBackups(in: backupsRoot, side: "cloud", keep: 10, fileManager: fm)
        let remaining = try fm.contentsOfDirectory(atPath: backupsRoot.path)
            .filter { SwitchSaveBackup.isAutoBackupName($0, side: "cloud") }
            .sorted(by: SwitchSaveBackup.compareBackupNames)
        XCTAssertEqual(remaining.count, 10)
        XCTAssertFalse(remaining.contains("\(stamp) cloud"))
        XCTAssertFalse(remaining.contains("\(stamp) cloud 2"))
        XCTAssertTrue(remaining.contains("\(stamp) cloud 3"))
        XCTAssertTrue(remaining.contains("\(stamp) cloud 10"))
        XCTAssertTrue(remaining.contains("\(stamp) cloud 11"))
        XCTAssertTrue(remaining.contains("\(stamp) cloud 12"))
    }

    /// PLAN-07: Deleting the cloud save after a baseline symmetrically yields `.missingLocalSave` for user confirmation instead of silently resurrecting.
    func testDeletingCloudSaveAfterBaselineRequiresConfirmationAndDoesNotAutoResurrect() throws {
        let a = DMSyncSnapshot(hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        XCTAssertEqual(ThreeWaySync.decide(local: .empty, baseHash: a.hash, remote: a), .missingLocalSave)
        XCTAssertTrue(ThreeWayOutcome.missingLocalSave.requiresUserChoice)
        XCTAssertEqual(ThreeWaySync.decide(local: .empty, baseHash: nil, remote: a), .onlyRemoteChanged)
    }
}
