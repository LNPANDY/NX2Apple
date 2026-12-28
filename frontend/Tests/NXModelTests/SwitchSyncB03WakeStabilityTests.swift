import Foundation
import NXCore
import SwitchSaveSync
import XCTest
@testable import NXModel

private final class B03FakeTransport: SwitchSyncClientTransport, @unchecked Sendable {
    private let lock = NSLock()
    var failWithConnectionFailed = false
    var relayCalls: [(titleID: String, host: String)] = []

    func discover(knownHosts: [String], timeout: TimeInterval) -> [DiscoveredSwitch] { [] }

    func queryTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool) throws -> (response: QuerySavesResponse, item: SaveStatusItem) {
        if failWithConnectionFailed { throw SwitchSyncError.connectionFailed("connect timed out") }
        let item = SaveStatusItem(titleID: titleID, exists: true, busy: false, hash: "abc", saved: 100, size: 10, files: 1, error: "")
        return (QuerySavesResponse(runningTitle: "", generation: 1, paused: false, items: [item]), item)
    }

    func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, to destinationURL: URL) throws -> (result: DMSyncArchiveResult, done: PullSaveDone) {
        throw SwitchSyncError.notFound("unused")
    }

    func pushTitle(device: SwitchDeviceRecord, host: String, titleID: String, archiveURL: URL, expectedHash: String, includeDevice: Bool) throws -> PushSaveOK {
        throw SwitchSyncError.notFound("unused")
    }

    func relaySyncWithCloud(
        device: SwitchDeviceRecord,
        host: String,
        titleID: String,
        registry: SwitchDeviceRegistry,
        cloudFolder: URL,
        slot: Int,
        includeDevice: Bool,
        resolution: SwitchSyncConflictResolution?,
        expectedSnapshots: SwitchSyncExpectedSnapshots?,
        authorization: SwitchManualWriteAuthorization?,
        directionPolicy: SwitchSyncDirectionPolicy,
        backupHooks: SwitchSyncBackupHooks?
    ) throws -> SwitchTitleSyncOutcome {
        lock.lock()
        relayCalls.append((titleID, host))
        let fail = failWithConnectionFailed
        lock.unlock()
        if fail { throw SwitchSyncError.connectionFailed("connect timed out") }
        return .alreadyInStep(hash: nil)
    }

    func resolveUserUID(device: SwitchDeviceRecord, host: String, registry: SwitchDeviceRegistry?) throws -> String {
        device.preferredUserUID ?? "10000160185ab0125654a00992e18a91"
    }
}

@MainActor
final class SwitchSyncB03WakeStabilityTests: XCTestCase {
    func testWakeCooldownSuppressesRapidDarkWakeAndCircuitBreaksOnConnectionFailure() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("nx-b03-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let root = tmp.appendingPathComponent("switch-sync", isDirectory: true)
        let reg = try SwitchDeviceRegistry(rootDirectory: root)
        let dev = SwitchDeviceRecord(deviceID: "91711d68b265b52a", deviceName: "Switch Lite", model: "Switch Lite", linkKeyHex: String(repeating: "c", count: 64), lastHost: "192.168.31.12", lastPort: 45872, preferredUserUID: "10000160185ab0125654a00992e18a91")
        try reg.upsertDevice(dev)

        let cloud = tmp.appendingPathComponent("cloud", isDirectory: true)
        let titles = ["01008CF01BAAC000", "01007EF00011E000", "0100F2C0115B6000"]
        for tid in titles {
            let td = cloud.appendingPathComponent(tid, isDirectory: true)
            let src = tmp.appendingPathComponent("src-\(tid)/save", isDirectory: true)
            try FileManager.default.createDirectory(at: td, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
            try Data("save-\(tid)".utf8).write(to: src.appendingPathComponent("slot00.bin"))
            _ = try XCTUnwrap(CloudSaveArchive.packSave(save: src, titleID: tid, to: td.appendingPathComponent("save.dmsync"), includeDevice: false))
        }

        let transport = B03FakeTransport()
        transport.failWithConnectionFailed = true
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: root, transport: transport)
        store.wakeSyncDebounceSeconds = 0.01
        store.wakeSweepCooldownSeconds = 60.0
        store.autoSyncTransientRetryDelays = []
        let allContexts = titles.map {
            SwitchAutoSyncContext(
                titleID: $0,
                localSave: tmp.appendingPathComponent("local/\($0)", isDirectory: true),
                cloudFolder: cloud.appendingPathComponent($0, isDirectory: true),
                slot: 1,
                includeDevice: true,
                isMacGameRunning: { false }
            )
        }
        store.cloudEnabledContextsProvider = { allContexts }
        store.autoSyncContextProvider = { tid in
            allContexts.first(where: { $0.titleID.caseInsensitiveCompare(tid) == .orderedSame })
        }

        let b1 = DiscoveredSwitch(deviceID: dev.deviceID, deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 11, paused: false, discoveredAt: Date())
        store.handleIncomingBeacon(b1, at: Date())
        try await Task.sleep(nanoseconds: 250_000_000)

        // Circuit breaker: only the FIRST title should have been attempted!
        XCTAssertEqual(transport.relayCalls.count, 1)

        // Rapid second dark wake within cooldown on SAME endpoint should be suppressed!
        store.markDeviceOffline(deviceID: dev.deviceID)
        let b2 = DiscoveredSwitch(deviceID: dev.deviceID, deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 12, paused: false, discoveredAt: Date())
        store.handleIncomingBeacon(b2, at: Date())
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(transport.relayCalls.count, 1)

        // Real network/IP change MUST bypass cooldown immediately!
        transport.failWithConnectionFailed = false
        let b3 = DiscoveredSwitch(deviceID: dev.deviceID, deviceName: "Switch Lite", model: "Switch Lite", host: "172.20.10.6", tcpPort: 45872, runningTitle: "", generation: 13, paused: false, discoveredAt: Date())
        store.handleIncomingBeacon(b3, at: Date())
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertGreaterThan(transport.relayCalls.count, 1)

        let diagText = store.diagLog.readCombinedText()
        XCTAssertTrue(diagText.contains("wake_sweep_circuit_broken"), diagText)
        XCTAssertTrue(diagText.contains("wake_sweep_skipped_cooldown"), diagText)
        XCTAssertTrue(diagText.contains("beacon_endpoint_changed"), diagText)
    }

    func testB03DeferredWakeRetryFiresAfterCooldownForGenerationBump() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("nx-b03-defer-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let root = tmp.appendingPathComponent("switch-sync", isDirectory: true)
        let reg = try SwitchDeviceRegistry(rootDirectory: root)
        let dev = SwitchDeviceRecord(deviceID: "91711d68b265b52a", deviceName: "Switch Lite", model: "Switch Lite", linkKeyHex: String(repeating: "d", count: 64), lastHost: "192.168.31.12", lastPort: 45872, preferredUserUID: "10000160185ab0125654a00992e18a91")
        try reg.upsertDevice(dev)

        let cloud = tmp.appendingPathComponent("cloud", isDirectory: true)
        let tid = "01008CF01BAAC000"
        let td = cloud.appendingPathComponent(tid, isDirectory: true)
        let src = tmp.appendingPathComponent("src/save", isDirectory: true)
        try FileManager.default.createDirectory(at: td, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try Data("save-v1".utf8).write(to: src.appendingPathComponent("slot00.bin"))
        _ = try XCTUnwrap(CloudSaveArchive.packSave(save: src, titleID: tid, to: td.appendingPathComponent("save.dmsync"), includeDevice: false))

        let transport = B03FakeTransport()
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: root, transport: transport)
        store.wakeSyncDebounceSeconds = 0.01
        store.wakeSweepCooldownSeconds = 0.35
        store.autoSyncTransientRetryDelays = []
        let ctx = SwitchAutoSyncContext(titleID: tid, localSave: tmp.appendingPathComponent("local/\(tid)", isDirectory: true), cloudFolder: td, slot: 1, includeDevice: true, isMacGameRunning: { false })
        store.cloudEnabledContextsProvider = { [ctx] }
        store.autoSyncContextProvider = { _ in ctx }

        let t0 = Date()
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: dev.deviceID, deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 1, paused: false, discoveredAt: t0), at: t0)
        try await Task.sleep(nanoseconds: 120_000_000)
        let countAfterFirst = transport.relayCalls.count
        XCTAssertEqual(countAfterFirst, 1)

        // Generation bump inside cooldown -> deferred, NOT dropped
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: dev.deviceID, deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 2, paused: false, discoveredAt: t0.addingTimeInterval(0.05)), at: t0.addingTimeInterval(0.05))
        XCTAssertTrue(store.deferredWakeSweepNeededByDevice.contains(dev.deviceID.lowercased()))
        try await Task.sleep(nanoseconds: 650_000_000)
        XCTAssertGreaterThan(transport.relayCalls.count, countAfterFirst)
        XCTAssertTrue(store.diagLog.readCombinedText().contains("wake_deferred_retry_fired"))
    }

    func testB17RefreshPreservesConflictWarningUntilAllDevicesFreshAndSynced() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("nx-b17-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let root = tmp.appendingPathComponent("switch-sync", isDirectory: true)
        let reg = try SwitchDeviceRegistry(rootDirectory: root)
        let devA = SwitchDeviceRecord(deviceID: "aaaa1111bbbb2222", deviceName: "Switch A", model: "OLED", linkKeyHex: String(repeating: "a", count: 64), lastHost: "192.168.1.10", lastPort: 45872, preferredUserUID: "10000160185ab0125654a00992e18a91")
        let devB = SwitchDeviceRecord(deviceID: "cccc3333dddd4444", deviceName: "Switch B", model: "Lite", linkKeyHex: String(repeating: "b", count: 64), lastHost: "192.168.1.11", lastPort: 45872, preferredUserUID: "10000160185ab0125654a00992e18a91")
        try reg.upsertDevice(devA)
        try reg.upsertDevice(devB)

        let tid = "01008CF01BAAC000"
        let localDir = tmp.appendingPathComponent("local/save", isDirectory: true)
        let cloudDir = tmp.appendingPathComponent("cloud/\(tid)", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloudDir, withIntermediateDirectories: true)
        try Data("same".utf8).write(to: localDir.appendingPathComponent("slot00.bin"))
        let cloudFile = cloudDir.appendingPathComponent("save.dmsync")
        let packed = try XCTUnwrap(CloudSaveArchive.packSave(save: localDir, titleID: tid, to: cloudFile, includeDevice: false))
        let h = try XCTUnwrap(packed.save.hash)
        // Verify cloudFile is passed to refreshTitle and cloudFolder is cloud/<tid>
        let _ = cloudFile
        for dev in [devA, devB] {
            let scope = SwitchSyncScope(deviceID: dev.deviceID, titleID: tid, userUID: dev.preferredUserUID ?? "", slot: 1, includeDevice: false, cloudFileURL: cloudFile)
            try reg.updateRelayMetadata(scope: scope) { meta in
                meta.lastSyncedHash = h
                meta.lastSwitchHash = h
                meta.lastCloudHash = h
            }
        }

        final class TwoDevTransport: SwitchSyncClientTransport, @unchecked Sendable {
            var hashByDev: [String: String] = [:]
            var offlineDev: Set<String> = []
            func discover(knownHosts: [String], timeout: TimeInterval) -> [DiscoveredSwitch] { [] }
            func resolveUserUID(device: SwitchDeviceRecord, host: String, registry: SwitchDeviceRegistry?) throws -> String { device.preferredUserUID ?? "" }
            func queryTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool) throws -> (response: QuerySavesResponse, item: SaveStatusItem) {
                let id = device.deviceID.lowercased()
                if offlineDev.contains(id) { throw SwitchSyncError.connectionFailed("offline") }
                let item = SaveStatusItem(titleID: titleID, exists: true, busy: false, hash: hashByDev[id] ?? "", saved: 100, size: 10, files: 1, error: "")
                return (QuerySavesResponse(runningTitle: "", generation: 1, paused: false, items: [item]), item)
            }
            func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, to destinationURL: URL) throws -> (result: DMSyncArchiveResult, done: PullSaveDone) { throw SwitchSyncError.notFound("unused") }
            func pushTitle(device: SwitchDeviceRecord, host: String, titleID: String, archiveURL: URL, expectedHash: String, includeDevice: Bool) throws -> PushSaveOK { throw SwitchSyncError.notFound("unused") }
            func relaySyncWithCloud(device: SwitchDeviceRecord, host: String, titleID: String, registry: SwitchDeviceRegistry, cloudFolder: URL, slot: Int, includeDevice: Bool, resolution: SwitchSyncConflictResolution?, expectedSnapshots: SwitchSyncExpectedSnapshots?, authorization: SwitchManualWriteAuthorization?, directionPolicy: SwitchSyncDirectionPolicy, backupHooks: SwitchSyncBackupHooks?) throws -> SwitchTitleSyncOutcome { .alreadyInStep(hash: nil) }
        }

        let transport = TwoDevTransport()
        transport.hashByDev = [devA.deviceID.lowercased(): h, devB.deviceID.lowercased(): h]
        transport.offlineDev = [devB.deviceID.lowercased()]

        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: root, transport: transport)
        store.onlineByID[devA.deviceID.lowercased()] = DiscoveredSwitch(deviceID: devA.deviceID, deviceName: "Switch A", model: "OLED", host: "192.168.1.10", tcpPort: 45872, runningTitle: "", generation: 1, paused: false, discoveredAt: Date())
        store.onlineByID[devB.deviceID.lowercased()] = DiscoveredSwitch(deviceID: devB.deviceID, deviceName: "Switch B", model: "Lite", host: "192.168.1.11", tcpPort: 45872, runningTitle: "", generation: 1, paused: false, discoveredAt: Date())
        store.lastSyncMessageByTitle[tid] = ("Conflict waiting", false)

        // Device A is fresh+synced, Device B is offline -> warning MUST remain!
        await store.refreshTitle(tid, localSave: localDir, cloudFile: cloudFile, slot: 1, includeDevice: false).value
        XCTAssertNotNil(store.lastSyncMessageByTitle[tid])

        // Device A is fresh+localNewer/switchNewer (not synced), Device B online -> warning MUST remain!
        transport.offlineDev.removeAll()
        transport.hashByDev[devB.deviceID.lowercased()] = "different-hash"
        store.onlineByID[devB.deviceID.lowercased()] = DiscoveredSwitch(deviceID: devB.deviceID, deviceName: "Switch B", model: "Lite", host: "192.168.1.11", tcpPort: 45872, runningTitle: "", generation: 2, paused: false, discoveredAt: Date())
        await store.refreshTitle(tid, localSave: localDir, cloudFile: cloudFile, slot: 1, includeDevice: false).value
        XCTAssertNotNil(store.lastSyncMessageByTitle[tid])

        // Both devices online, fresh and synced -> stale warning MUST be cleared!
        transport.hashByDev[devB.deviceID.lowercased()] = h
        await store.refreshTitle(tid, localSave: localDir, cloudFile: cloudFile, slot: 1, includeDevice: false).value
        let rowsAfter = store.statuses(for: tid).map { "\($0.deviceID.prefix(4)):online=\($0.isOnline),fresh=\($0.isFreshQuery),cache=\($0.isFromOfflineCache),cons=\($0.consistency),err=\($0.errorMessage ?? "nil")" }
        XCTAssertNil(store.lastSyncMessageByTitle[tid], "rows=\(rowsAfter) devs=\(store.devices.count)")
    }

    func testB02VerifyLiveSwitchHashAndRecordAlreadySyncedDoesNotAdvanceCloudBaseline() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("nx-b02-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let root = tmp.appendingPathComponent("reg-b02-live", isDirectory: true)
        let reg = try SwitchDeviceRegistry(rootDirectory: root)
        let dev = SwitchDeviceRecord(
            deviceID: "aaaa1111bbbb2222",
            deviceName: "Switch Lite",
            model: "Lite",
            linkKeyHex: String(repeating: "a", count: 64),
            lastHost: "192.168.1.10",
            lastPort: 45872,
            preferredUserUID: "10000160185ab0125654a00992e18a91"
        )
        try reg.upsertDevice(dev)
        let tid = "01008CF01BAAC000"
        let cloudFile = tmp.appendingPathComponent("cloud/\(tid)/save.dmsync")
        let scope = SwitchSyncScope(deviceID: dev.deviceID, titleID: tid, userUID: dev.preferredUserUID ?? "", slot: 1, includeDevice: false, cloudFileURL: cloudFile)
        try reg.updateRelayMetadata(scope: scope) { meta in
            meta.lastSyncedHash = "4b5135d874407e74c62f5c61580077f9" // old baseline
            meta.lastSwitchHash = "3b1fef017169ee4509cc634ecac463b5"
        }

        final class LiveHashTransport: SwitchSyncClientTransport, @unchecked Sendable {
            var queriedHash = "3b1fef017169ee4509cc634ecac463b5"
            var queryCalls = 0
            var pullCalls = 0
            var pushCalls = 0
            func discover(knownHosts: [String], timeout: TimeInterval) -> [DiscoveredSwitch] { [] }
            func resolveUserUID(device: SwitchDeviceRecord, host: String, registry: SwitchDeviceRegistry?) throws -> String { device.preferredUserUID ?? "" }
            func queryTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool) throws -> (response: QuerySavesResponse, item: SaveStatusItem) {
                queryCalls += 1
                let item = SaveStatusItem(titleID: titleID, exists: true, busy: false, hash: queriedHash, saved: 1_798_358_961, size: 100, files: 19, error: "")
                return (QuerySavesResponse(runningTitle: "", generation: 5, paused: false, items: [item]), item)
            }
            func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, to destinationURL: URL) throws -> (result: DMSyncArchiveResult, done: PullSaveDone) {
                pullCalls += 1
                throw SwitchSyncError.notFound("must not pull")
            }
            func pushTitle(device: SwitchDeviceRecord, host: String, titleID: String, archiveURL: URL, expectedHash: String, includeDevice: Bool) throws -> PushSaveOK {
                pushCalls += 1
                throw SwitchSyncError.notFound("must not push")
            }
            func relaySyncWithCloud(device: SwitchDeviceRecord, host: String, titleID: String, registry: SwitchDeviceRegistry, cloudFolder: URL, slot: Int, includeDevice: Bool, resolution: SwitchSyncConflictResolution?, expectedSnapshots: SwitchSyncExpectedSnapshots?, authorization: SwitchManualWriteAuthorization?, directionPolicy: SwitchSyncDirectionPolicy, backupHooks: SwitchSyncBackupHooks?) throws -> SwitchTitleSyncOutcome { .alreadyInStep(hash: nil) }
        }

        let transport = LiveHashTransport()
        let store = SwitchSyncStore(localizer: Localizer(.zh), rootDirectory: root, transport: transport)
        store.onlineByID[dev.deviceID.lowercased()] = DiscoveredSwitch(
            deviceID: dev.deviceID, deviceName: "Switch Lite", model: "Lite",
            host: "192.168.1.10", tcpPort: 45872, runningTitle: "", generation: 5, paused: false, discoveredAt: Date()
        )
        let match = await store.verifyLiveSwitchHash(
            deviceID: dev.deviceID,
            titleID: tid,
            includeDevice: false,
            expectedHash: "3b1fef017169ee4509cc634ecac463b5"
        )
        guard case .matched(let matchedHash, _, let files, _) = match else {
            return XCTFail("Expected .matched, got \(match)")
        }
        XCTAssertEqual(matchedHash, "3b1fef017169ee4509cc634ecac463b5")
        XCTAssertEqual(files, 19)
        XCTAssertEqual(transport.queryCalls, 1)
        XCTAssertEqual(transport.pullCalls, 0)
        XCTAssertEqual(transport.pushCalls, 0)

        store.recordDirectAlreadySynced(
            deviceID: dev.deviceID,
            deviceName: "Switch Lite",
            titleID: tid,
            hash: matchedHash,
            saved: Date(timeIntervalSince1970: 1_798_358_961),
            files: 19,
            bytes: 100
        )
        XCTAssertEqual(store.lastSuccessToast?.text, "与 Switch Lite 存档已一致，无需重复传输。")
        XCTAssertEqual(reg.loadRelayMetadata(scope: scope)?.lastSyncedHash, "4b5135d874407e74c62f5c61580077f9", "must not advance cloud baseline")

        // When Switch hash changed live -> returns .changed so caller falls back to safety confirmation
        transport.queriedHash = "99999999999999999999999999999999"
        let changed = await store.verifyLiveSwitchHash(
            deviceID: dev.deviceID,
            titleID: tid,
            includeDevice: false,
            expectedHash: "3b1fef017169ee4509cc634ecac463b5"
        )
        guard case .changed(let newHash, _, _, _) = changed else {
            return XCTFail("Expected .changed, got \(changed)")
        }
        XCTAssertEqual(newHash, "99999999999999999999999999999999")
    }
}
