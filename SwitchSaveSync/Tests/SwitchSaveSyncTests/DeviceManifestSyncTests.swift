import Darwin
import Foundation
import XCTest
@testable import SwitchSaveSync

final class DeviceManifestSyncTests: XCTestCase {
    private var tmpDir: URL!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nx-device-manifest-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    private func makeRoot(_ name: String) throws -> URL {
        let dir = tmpDir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Initial upload: local Mac has a paired Switch (with IP/port/lastSeen) -> uploads `nxsync-devices.json`,
    /// verifies mode `0600` and ensures local runtime fields (`lastHost`/`lastPort`/`lastSeen`/`lastGeneration`) are stripped.
    func testInitialUploadExcludesRuntimeFieldsAndUses0600Permissions() throws {
        let macRoot = try makeRoot("mac")
        let cloudDir = try makeRoot("icloud")
        let t1 = Date(timeIntervalSince1970: 1_800_000_000)

        let reg = try SwitchDeviceRegistry(rootDirectory: macRoot)
        let keyHex = LinkKey.generateRandom().hexString
        try reg.upsertDevice(SwitchDeviceRecord(
            deviceID: "aabbccdd11223344",
            deviceName: "Switch Lite",
            model: "Switch Lite",
            linkKeyHex: keyHex,
            lastHost: "192.168.31.12",
            lastPort: 45872,
            lastSeen: t1,
            lastGeneration: 99,
            preferredUserUID: "00112233445566778899aabbccddeeff",
            preferredUserName: "Klaus",
            updatedAt: t1
        ))

        let res = SwitchDeviceManifestSync.syncWithCloudFolder(cloudDir, registry: reg, downloadTimeout: 0, now: t1)
        guard case .synced(let outcome, let writtenSHA, _) = res else {
            return XCTFail("Expected synced result, got \(res)")
        }
        XCTAssertTrue(outcome.remoteNeedsWrite)
        XCTAssertNotNil(writtenSHA)

        let cloudFile = SwitchSyncedDeviceManifest.cloudFileURL(in: cloudDir)
        XCTAssertEqual(cloudFile.lastPathComponent, "nxsync-devices.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cloudFile.path))

        // Verify 0600 permissions
        var st = stat()
        XCTAssertEqual(stat(cloudFile.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        // Verify cloud file contains no local IP or runtime fields
        let rawText = try String(contentsOf: cloudFile, encoding: .utf8)
        XCTAssertFalse(rawText.contains("192.168.31.12"))
        XCTAssertFalse(rawText.contains("lastHost"))
        XCTAssertFalse(rawText.contains("lastPort"))
        XCTAssertFalse(rawText.contains("lastSeen"))
        XCTAssertFalse(rawText.contains("lastGeneration"))

        let decoded = try SwitchDeviceManifestSync.decodeManifest(Data(contentsOf: cloudFile))
        XCTAssertEqual(decoded.schemaVersion, SwitchSyncedDeviceManifest.currentSchemaVersion)
        XCTAssertEqual(decoded.devices.count, 1)
        XCTAssertEqual(decoded.devices[0].deviceID, "aabbccdd11223344")
        XCTAssertEqual(decoded.devices[0].name, "Switch Lite")
        XCTAssertEqual(decoded.devices[0].linkKeyHex, keyHex)
        XCTAssertEqual(decoded.devices[0].selectedUserID, "00112233445566778899aabbccddeeff")
        XCTAssertEqual(decoded.devices[0].selectedUserName, "Klaus")
    }

    func testMigratesLegacyCloudManifestAndKeepsMergingBothNamesReadOnly() throws {
        let cloud = try makeRoot("legacy-cloud")
        let reg = try SwitchDeviceRegistry(rootDirectory: makeRoot("legacy-local"))
        let legacy = cloud.appendingPathComponent(".nxsync-devices.json")
        let current = cloud.appendingPathComponent("nxsync-devices.json")
        let t1 = Date(timeIntervalSince1970: 1_800_000_000)
        let t2 = t1.addingTimeInterval(60)
        let first = SwitchSyncedDeviceEntry(deviceID: "1111111111111111", name: "Old name",
                                            linkKeyHex: LinkKey.generateRandom().hexString, updatedAt: t1)
        let second = SwitchSyncedDeviceEntry(deviceID: "2222222222222222", name: "Second",
                                             linkKeyHex: LinkKey.generateRandom().hexString, updatedAt: t1)
        let initial = try SwitchDeviceManifestSync.encodeManifest(.init(devices: [first])).data
        try initial.write(to: legacy)

        let migrated = SwitchDeviceManifestSync.syncWithCloudFolder(cloud, registry: reg, downloadTimeout: 0)
        guard case .synced(let imported, let written, let observed) = migrated else { return XCTFail("Migration failed") }
        XCTAssertEqual(imported.addedDeviceIDs, [first.deviceID])
        XCTAssertNotNil(written)
        XCTAssertFalse(SwitchDeviceManifestSync.cloudManifestMayHaveChanged(in: cloud, lastObserved: observed))
        XCTAssertTrue(try Data(contentsOf: legacy) == initial)
        XCTAssertEqual(try SwitchDeviceManifestSync.decodeManifest(Data(contentsOf: current)).devices.map(\.deviceID), [first.deviceID])

        var lateLegacyUpdate = first
        lateLegacyUpdate.updatedAt = t2.addingTimeInterval(60)
        let legacyUpdate = try SwitchDeviceManifestSync.encodeManifest(.init(devices: [lateLegacyUpdate, second])).data
        try legacyUpdate.write(to: legacy)
        XCTAssertTrue(SwitchDeviceManifestSync.cloudManifestMayHaveChanged(in: cloud, lastObserved: observed))
        try SwitchDeviceManifestSync.writeManifestFile(.init(tombstones: [.init(deviceID: first.deviceID, deletedAt: t2)]), to: current)
        let combined = SwitchDeviceManifestSync.syncWithCloudFolder(cloud, registry: reg, downloadTimeout: 0)
        guard case .synced(let merged, let replaced, _) = combined else { return XCTFail("Merge of both files failed") }
        XCTAssertNotNil(replaced)
        XCTAssertEqual(merged.addedDeviceIDs, [second.deviceID])
        XCTAssertEqual(merged.removedDeviceIDs, [first.deviceID])
        XCTAssertTrue(try Data(contentsOf: legacy) == legacyUpdate)
        let canonical = try SwitchDeviceManifestSync.decodeManifest(Data(contentsOf: current))
        XCTAssertEqual(canonical.devices.map(\.deviceID), [second.deviceID])
        XCTAssertEqual(canonical.tombstones.map(\.deviceID), [first.deviceID])

        XCTAssertNil(reg.device(id: first.deviceID)?.deviceID)
        let inode = try FileManager.default.attributesOfItem(atPath: current.path)[.systemFileNumber] as? NSNumber
        let unchanged = SwitchDeviceManifestSync.syncWithCloudFolder(cloud, registry: reg, downloadTimeout: 0)
        XCTAssertNil(reg.device(id: first.deviceID)?.deviceID)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: current.path)[.systemFileNumber] as? NSNumber, inode)
        guard case .synced(let repeated, let rewrite, _) = unchanged else { return XCTFail("Repeated sync failed") }
        XCTAssertFalse(repeated.localChanged)
        XCTAssertFalse(repeated.remoteNeedsWrite)
        XCTAssertNil(rewrite)
    }

    func testCloudManifestUsesNoSyncStagingName() throws {
        let folder = try makeRoot("cloud-staging")
        let destination = SwitchSyncedDeviceManifest.cloudFileURL(in: folder)
        let temporary = SwitchDeviceManifestSync.manifestTemporaryURL(for: destination)
        XCTAssertEqual(temporary.deletingLastPathComponent().path, folder.path)
        XCTAssertTrue(temporary.lastPathComponent.hasPrefix(".nxsync-devices.json.\(getpid())."))
        XCTAssertEqual(temporary.pathExtension, "nosync")
        XCTAssertNotEqual(temporary, SwitchDeviceManifestSync.manifestTemporaryURL(for: destination))
    }

    func testDatalessManifestRequestsDownloadBeforeDecodingOrReplacing() throws {
        final class DownloadRecorder: FileManager, @unchecked Sendable {
            var requested: [URL] = []
            var onDownload: (() throws -> Void)?

            override func startDownloadingUbiquitousItem(at url: URL) throws {
                requested.append(url)
                try onDownload?()
            }
        }

        let fm = DownloadRecorder()
        let cloud = try makeRoot("dataless-cloud")
        let reg = try SwitchDeviceRegistry(rootDirectory: makeRoot("dataless-local"))
        let current = SwitchSyncedDeviceManifest.cloudFileURL(in: cloud)
        try Data().write(to: current)
        let pending = SwitchDeviceManifestSync.syncWithCloudFolder(
            cloud, registry: reg, downloadTimeout: 0, fileManager: fm, downloadStatus: { _ in .notDownloaded }
        )
        guard case .deferredPlaceholder = pending else { return XCTFail("Dataless file was read before download") }
        XCTAssertEqual(fm.requested, [current])
        XCTAssertTrue(try Data(contentsOf: current).isEmpty)
        XCTAssertTrue(reg.allDevices().isEmpty)

        var status = URLUbiquitousItemDownloadingStatus.downloaded
        let entry = SwitchSyncedDeviceEntry(deviceID: "1111111111111111", name: "Downloaded",
                                            linkKeyHex: LinkKey.generateRandom().hexString, updatedAt: Date())
        fm.onDownload = {
            try SwitchDeviceManifestSync.writeManifestFile(.init(devices: [entry]), to: current)
            status = .current
        }
        let completed = SwitchDeviceManifestSync.syncWithCloudFolder(
            cloud, registry: reg, downloadTimeout: 1, fileManager: fm, downloadStatus: { _ in status }
        )
        guard case .synced(let outcome, _, _) = completed else { return XCTFail("Hydrated file could not be imported") }
        XCTAssertEqual(fm.requested, [current, current])
        XCTAssertEqual(outcome.addedDeviceIDs, [entry.deviceID])
    }

    /// New client pull + concurrent device additions merge + each side keeps its own local IP.
    func testPullOnNewDeviceAndConcurrentAddMergePreservingLocalHosts() throws {
        let macRoot = try makeRoot("mac-merge")
        let iosRoot = try makeRoot("ios-merge")
        let cloudDir = try makeRoot("icloud-merge")
        let t1 = Date(timeIntervalSince1970: 1_800_000_100)
        let t2 = Date(timeIntervalSince1970: 1_800_000_200)

        let macReg = try SwitchDeviceRegistry(rootDirectory: macRoot)
        let keyA = LinkKey.generateRandom().hexString
        try macReg.upsertDevice(SwitchDeviceRecord(
            deviceID: "1111111111111111",
            deviceName: "Switch Lite",
            model: "Switch Lite",
            linkKeyHex: keyA,
            lastHost: "192.168.1.50",
            updatedAt: t1
        ))
        _ = SwitchDeviceManifestSync.syncWithCloudFolder(cloudDir, registry: macReg, downloadTimeout: 0, now: t1)

        // Empty iOS registry initial sync -> auto-pulls Switch Lite
        let iosReg = try SwitchDeviceRegistry(rootDirectory: iosRoot)
        let pullRes = SwitchDeviceManifestSync.syncWithCloudFolder(cloudDir, registry: iosReg, downloadTimeout: 0, now: t1)
        guard case .synced(let pullOutcome, _, _) = pullRes else {
            return XCTFail("Expected synced on iOS pull")
        }
        XCTAssertTrue(pullOutcome.localChanged)
        XCTAssertEqual(pullOutcome.addedDeviceIDs, ["1111111111111111"])
        XCTAssertEqual(iosReg.device(id: "1111111111111111")?.linkKeyHex, keyA)

        // iOS discovers Switch Lite on hotspot IP 172.20.10.3 and also adds a second OLED console
        try iosReg.updateFromDiscovery(DiscoveredSwitch(
            deviceID: "1111111111111111",
            deviceName: "Switch Lite",
            model: "Switch Lite",
            host: "172.20.10.3",
            tcpPort: 45872,
            runningTitle: "",
            generation: 5,
            paused: false
        ))
        let keyB = LinkKey.generateRandom().hexString
        try iosReg.upsertDevice(SwitchDeviceRecord(
            deviceID: "2222222222222222",
            deviceName: "Switch OLED",
            model: "Switch OLED",
            linkKeyHex: keyB,
            lastHost: "172.20.10.4",
            updatedAt: t2
        ))
        // Meanwhile Mac adds a third Switch 2 concurrently
        let keyC = LinkKey.generateRandom().hexString
        try macReg.upsertDevice(SwitchDeviceRecord(
            deviceID: "3333333333333333",
            deviceName: "Switch 2",
            model: "Switch",
            linkKeyHex: keyC,
            lastHost: "192.168.1.52",
            updatedAt: t2
        ))

        // iOS syncs, Mac syncs, iOS syncs -> both sides have all 3 devices while keeping their own local IPs
        _ = SwitchDeviceManifestSync.syncWithCloudFolder(cloudDir, registry: iosReg, downloadTimeout: 0, now: t2)
        _ = SwitchDeviceManifestSync.syncWithCloudFolder(cloudDir, registry: macReg, downloadTimeout: 0, now: t2)
        _ = SwitchDeviceManifestSync.syncWithCloudFolder(cloudDir, registry: iosReg, downloadTimeout: 0, now: t2)

        XCTAssertEqual(Set(macReg.allDevices().map(\.deviceID)), ["1111111111111111", "2222222222222222", "3333333333333333"])
        XCTAssertEqual(Set(iosReg.allDevices().map(\.deviceID)), ["1111111111111111", "2222222222222222", "3333333333333333"])
        XCTAssertEqual(macReg.device(id: "1111111111111111")?.lastHost, "192.168.1.50")
        XCTAssertEqual(iosReg.device(id: "1111111111111111")?.lastHost, "172.20.10.3")
    }

    /// Tombstone deletion propagation prevents resurrection, while a later re-pair reactivates the device.
    func testTombstonePropagationPreventsResurrectionAndAllowsNewerRepair() throws {
        let macRoot = try makeRoot("mac-tomb")
        let iosRoot = try makeRoot("ios-tomb")
        let cloudDir = try makeRoot("icloud-tomb")
        let t1 = Date(timeIntervalSince1970: 1_800_001_000)
        let t2 = Date(timeIntervalSince1970: 1_800_001_100)
        let t3 = Date(timeIntervalSince1970: 1_800_001_200)

        let macReg = try SwitchDeviceRegistry(rootDirectory: macRoot)
        let iosReg = try SwitchDeviceRegistry(rootDirectory: iosRoot)
        let key1 = LinkKey.generateRandom().hexString
        try macReg.upsertDevice(SwitchDeviceRecord(
            deviceID: "deadbeef00000001",
            deviceName: "Old Switch",
            model: "Switch",
            linkKeyHex: key1,
            updatedAt: t1
        ))
        _ = SwitchDeviceManifestSync.syncWithCloudFolder(cloudDir, registry: macReg, downloadTimeout: 0, now: t1)
        _ = SwitchDeviceManifestSync.syncWithCloudFolder(cloudDir, registry: iosReg, downloadTimeout: 0, now: t1)
        XCTAssertNotNil(iosReg.device(id: "deadbeef00000001"))

        // Mac deletes the device at t2 and syncs to cloud
        try macReg.removeDevice(id: "deadbeef00000001", now: t2)
        _ = SwitchDeviceManifestSync.syncWithCloudFolder(cloudDir, registry: macReg, downloadTimeout: 0, now: t2)

        // iOS syncs, deletes the device locally, and keeps the tombstone so it is not resurrected
        let res = SwitchDeviceManifestSync.syncWithCloudFolder(cloudDir, registry: iosReg, downloadTimeout: 0, now: t2)
        guard case .synced(let outcome, _, _) = res else {
            return XCTFail("Expected synced on tombstone propagation")
        }
        XCTAssertEqual(outcome.removedDeviceIDs, ["deadbeef00000001"])
        XCTAssertNil(iosReg.device(id: "deadbeef00000001"))
        XCTAssertNotNil(iosReg.allTombstones()["deadbeef00000001"])

        // Replaying an older seed snapshot (t1) on iOS must not resurrect the deleted device
        let staleSeed = tmpDir.appendingPathComponent("stale-seed.json")
        let staleManifest = SwitchSyncedDeviceManifest(devices: [
            SwitchSyncedDeviceEntry(
                deviceID: "deadbeef00000001",
                name: "Old Switch",
                model: "Switch",
                linkKeyHex: key1,
                updatedAt: t1
            )
        ])
        _ = try SwitchDeviceManifestSync.writeManifestFile(staleManifest, to: staleSeed)
        _ = SwitchDeviceManifestSync.importSeedFile(at: staleSeed, into: iosReg, now: t2)
        XCTAssertNil(iosReg.device(id: "deadbeef00000001"))

        // Re-pairing at t3 (newer than tombstone t2) reactivates the device and clears the tombstone
        let key2 = LinkKey.generateRandom().hexString
        try macReg.upsertDevice(SwitchDeviceRecord(
            deviceID: "deadbeef00000001",
            deviceName: "Re-paired Switch",
            model: "Switch",
            linkKeyHex: key2,
            updatedAt: t3
        ))
        _ = SwitchDeviceManifestSync.syncWithCloudFolder(cloudDir, registry: macReg, downloadTimeout: 0, now: t3)
        _ = SwitchDeviceManifestSync.syncWithCloudFolder(cloudDir, registry: iosReg, downloadTimeout: 0, now: t3)
        XCTAssertEqual(iosReg.device(id: "deadbeef00000001")?.deviceName, "Re-paired Switch")
        XCTAssertEqual(iosReg.device(id: "deadbeef00000001")?.linkKeyHex, key2)
        XCTAssertNil(iosReg.allTombstones()["deadbeef00000001"])
    }

    /// `.icloud` placeholder and corrupt JSON protection: never wipe local paired devices or overwrite corrupt cloud files.
    func testICloudPlaceholderAndCorruptJSONProtectLocalRegistry() throws {
        let root = try makeRoot("local-protect")
        let cloudDir = try makeRoot("icloud-protect")
        let t1 = Date(timeIntervalSince1970: 1_800_002_000)

        let reg = try SwitchDeviceRegistry(rootDirectory: root)
        let key = LinkKey.generateRandom().hexString
        try reg.upsertDevice(SwitchDeviceRecord(
            deviceID: "cafebabe00000001",
            deviceName: "My Switch",
            model: "Switch Lite",
            linkKeyHex: key,
            updatedAt: t1
        ))

        // 1) Only .icloud placeholder exists -> deferredPlaceholder, local state intact, no overwrite
        let cloudFile = SwitchSyncedDeviceManifest.cloudFileURL(in: cloudDir)
        let placeholder = DMSyncArchive.iCloudPlaceholderURL(for: cloudFile)
        XCTAssertEqual(placeholder.lastPathComponent, ".nxsync-devices.json.icloud")
        try Data("placeholder".utf8).write(to: placeholder)

        let placeholderRes = SwitchDeviceManifestSync.syncWithCloudFolder(cloudDir, registry: reg, downloadTimeout: 0, now: t1)
        if case .deferredPlaceholder = placeholderRes {
            // ok
        } else {
            XCTFail("Expected deferredPlaceholder, got \(placeholderRes)")
        }
        XCTAssertEqual(reg.allDevices().count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloudFile.path))

        // 2) Remote file exists with corrupt/truncated JSON -> corruptRemote, local state intact, corrupt file untouched
        try? FileManager.default.removeItem(at: placeholder)
        let corruptPayload = Data("{ \"schemaVersion\": 1, \"devices\": [BROKEN".utf8)
        try corruptPayload.write(to: cloudFile)

        let corruptRes = SwitchDeviceManifestSync.syncWithCloudFolder(cloudDir, registry: reg, downloadTimeout: 0, now: t1)
        if case .corruptRemote = corruptRes {
            // ok
        } else {
            XCTFail("Expected corruptRemote, got \(corruptRes)")
        }
        XCTAssertEqual(reg.allDevices().count, 1)
        XCTAssertEqual(try Data(contentsOf: cloudFile), corruptPayload)
    }

    /// iOS seed file is deleted after import, and a corrupt seed never wipes local paired devices.
    func testSeedImportCleansUpOnSuccessAndCorruptSeedPreservesLocal() throws {
        let root = try makeRoot("ios-seed-root")
        let t1 = Date(timeIntervalSince1970: 1_800_003_000)
        let reg = try SwitchDeviceRegistry(rootDirectory: root)

        let key = LinkKey.generateRandom().hexString
        let seedURL = SwitchSyncedDeviceManifest.iosSeedURL(in: root)
        let manifest = SwitchSyncedDeviceManifest(devices: [
            SwitchSyncedDeviceEntry(
                deviceID: "1234567890abcdef",
                name: "Switch Lite",
                model: "Switch Lite",
                linkKeyHex: key,
                selectedUserID: "abcdef0123456789abcdef0123456789",
                selectedUserName: "Klaus",
                updatedAt: t1
            )
        ])
        _ = try SwitchDeviceManifestSync.writeManifestFile(manifest, to: seedURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: seedURL.path))

        let res = SwitchDeviceManifestSync.importSeedFile(at: seedURL, into: reg, now: t1)
        guard case .imported(let outcome) = res else {
            return XCTFail("Expected imported, got \(res)")
        }
        XCTAssertEqual(outcome.addedDeviceIDs, ["1234567890abcdef"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: seedURL.path), "Seed file must be deleted after successful merge")
        XCTAssertEqual(reg.device(id: "1234567890abcdef")?.linkKeyHex, key)
        XCTAssertEqual(reg.device(id: "1234567890abcdef")?.preferredUserName, "Klaus")

        // Write corrupt seed -> returns corrupt and leaves local devices untouched
        try Data("not-json".utf8).write(to: seedURL)
        let corruptRes = SwitchDeviceManifestSync.importSeedFile(at: seedURL, into: reg, now: t1)
        if case .corrupt = corruptRes {
            // ok
        } else {
            XCTFail("Expected corrupt seed result, got \(corruptRes)")
        }
        XCTAssertEqual(reg.allDevices().count, 1)
    }
}
