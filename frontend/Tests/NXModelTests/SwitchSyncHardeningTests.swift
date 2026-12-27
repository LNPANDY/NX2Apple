import Foundation
import SwitchSaveSync
import XCTest
@testable import NXCore
@testable import NXModel

/// Regressions covering CODE-02, CODE-03, CODE-04, CODE-05, CODE-09, CODE-11, CODE-12, and PLAN-02.
@MainActor
final class SwitchSyncHardeningTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nxmodel-hardening-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private final class ScriptedTransport: SwitchSyncClientTransport, @unchecked Sendable {
        private let lock = NSLock()
        var statusByKey: [String: SaveStatusItem] = [:]
        var resolvedUserUID: String?
        var errorByKey: [String: Error] = [:]
        var queryBarrierByKey: [String: (entered: DispatchSemaphore, release: DispatchSemaphore)] = [:]
        var queryCallCountByKey: [String: Int] = [:]
        var pullCallCount: Int = 0
        var relayCalls: [(deviceID: String, titleID: String, policy: SwitchSyncDirectionPolicy, resolution: SwitchSyncConflictResolution?)] = []
        var relayHandler: (@Sendable (_ device: SwitchDeviceRecord, _ titleID: String, _ policy: SwitchSyncDirectionPolicy, _ cloudFolder: URL) throws -> SwitchTitleSyncOutcome)?

        func key(_ devID: String, _ titleID: String) -> String { "\(devID.lowercased()):\(titleID.uppercased())" }

        func discover(knownHosts: [String], timeout: TimeInterval) -> [DiscoveredSwitch] { [] }

        func resolveUserUID(device: SwitchDeviceRecord, host: String, registry: SwitchDeviceRegistry?) throws -> String {
            lock.withLock { resolvedUserUID } ?? device.preferredUserUID ?? ""
        }

        func queryTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool) throws -> (response: QuerySavesResponse, item: SaveStatusItem) {
            let k = key(device.deviceID, titleID)
            lock.lock()
            queryCallCountByKey[k, default: 0] += 1
            let barrier = queryBarrierByKey.removeValue(forKey: k)
            lock.unlock()
            if let barrier {
                barrier.entered.signal()
                _ = barrier.release.wait(timeout: .now() + 5.0)
            }
            lock.lock()
            let err = errorByKey[k]
            let item = statusByKey[k]
            lock.unlock()
            if let err { throw err }
            if let item {
                return (QuerySavesResponse(runningTitle: item.busy ? titleID : "", generation: 5, paused: false, items: [item]), item)
            }
            throw SwitchSyncError.connectionFailed("Offline")
        }

        func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, to destinationURL: URL) throws -> (result: DMSyncArchiveResult, done: PullSaveDone) {
            lock.lock()
            pullCallCount += 1
            lock.unlock()
            throw SwitchSyncError.notFound("Unused")
        }

        func pushTitle(device: SwitchDeviceRecord, host: String, titleID: String, archiveURL: URL, expectedHash: String, includeDevice: Bool) throws -> PushSaveOK {
            throw SwitchSyncError.notFound("Unused")
        }

        func relaySyncWithCloud(
            device: SwitchDeviceRecord, host: String, titleID: String, registry: SwitchDeviceRegistry,
            cloudFolder: URL, slot: Int, includeDevice: Bool, resolution: SwitchSyncConflictResolution?,
            expectedSnapshots: SwitchSyncExpectedSnapshots?, authorization: SwitchManualWriteAuthorization?,
            directionPolicy: SwitchSyncDirectionPolicy, backupHooks: SwitchSyncBackupHooks?
        ) throws -> SwitchTitleSyncOutcome {
            lock.lock()
            relayCalls.append((device.deviceID.lowercased(), titleID.uppercased(), directionPolicy, resolution))
            let handler = relayHandler
            lock.unlock()
            if let handler {
                return try handler(device, titleID, directionPolicy, cloudFolder)
            }
            return .alreadyInStep(hash: nil)
        }
    }

    private func writeCloudArchive(tag: String, titleID: String, to cloudFile: URL) throws -> String {
        let fm = FileManager.default
        let stage = root.appendingPathComponent("pack-\(UUID().uuidString)/save", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        try Data(tag.utf8).write(to: stage.appendingPathComponent("slot.sav"))
        try fm.createDirectory(at: cloudFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let packed = try XCTUnwrap(DMSyncArchive.packSave(save: stage, titleID: titleID, device: "TestMac", to: cloudFile, includeDevice: false))
        return try XCTUnwrap(packed.snapshot.hash)
    }

    // MARK: - CODE-02: Display and execution share baseline (no inspectHeader/localHash fallback or borrowing lastSyncedHash when cloud is off)

    func testCODE02DisplayNeverFallsBackToHeaderOrLocalHashAndCloudOffDoesNotBorrowRelayBase() async throws {
        let fm = FileManager.default
        let transport = ScriptedTransport()
        let devID = "aaaa111122223333"
        let tid = "0100C0DE02000000"
        let regDir = root.appendingPathComponent("reg-c02", isDirectory: true)
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: regDir, transport: transport)
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: devID, deviceName: "OLED", model: "Switch OLED", linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.20"))

        let localSave = root.appendingPathComponent("c02-local/save", isDirectory: true)
        try fm.createDirectory(at: localSave, withIntermediateDirectories: true)
        try Data("mac-v1".utf8).write(to: localSave.appendingPathComponent("slot.sav"))
        let localHash = try XCTUnwrap(CloudSaveCheck.localSave(save: localSave, includeDevice: false)?.hash)

        // 1) Corrupt cloud file -> cloudState == .corrupt, cloudHash == nil (never falls back to localHash)
        let corruptCloud = root.appendingPathComponent("c02-cloud/\(tid)/save.dmsync")
        try fm.createDirectory(at: corruptCloud.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("corrupted-bytes".utf8).write(to: corruptCloud)
        transport.statusByKey[transport.key(devID, tid)] = SaveStatusItem(
            titleID: tid, exists: true, busy: false, hash: localHash, saved: 1_750_000_000, size: 10, files: 1
        )
        await store.refreshTitle(tid, localSave: localSave, cloudFile: corruptCloud, slot: 1, includeDevice: false).value
        let corruptRow = try XCTUnwrap(store.statuses(for: tid).first)
        if case .corrupt = corruptRow.cloudState {} else { XCTFail("Expected .corrupt, got \(corruptRow.cloudState)") }
        XCTAssertNil(corruptRow.cloudHash, "Corrupt cloud file must never fall back to localHash or header hash")

        // 2) Cloud off ignores leftover relay baseline lastSyncedHash == localHash
        let reg = try SwitchDeviceRegistry(rootDirectory: regDir)
        let directScope = SwitchSyncScope(deviceID: devID, titleID: tid, slot: 1, includeDevice: false, cloudFileURL: nil)
        try reg.saveRelayMetadata(RelayTitleMetadata(
            deviceID: devID, titleID: tid, scopeKey: directScope.scopeKey,
            lastSyncedHash: localHash, lastLocalSyncedHash: nil
        ), scope: directScope)
        let swDiffHash = "ffffffffffffffffffffffffffffffff"
        transport.statusByKey[transport.key(devID, tid)] = SaveStatusItem(
            titleID: tid, exists: true, busy: false, hash: swDiffHash, saved: 1_750_000_000, size: 10, files: 1
        )
        await store.refreshTitle(tid, localSave: localSave, cloudFile: nil, slot: 1, includeDevice: false).value
        let cloudOffRow = try XCTUnwrap(store.statuses(for: tid).first)
        XCTAssertEqual(cloudOffRow.cloudState, .disabled)
        XCTAssertFalse(cloudOffRow.hasBase, "Cloud-off direct mode must not borrow lastSyncedHash when lastLocalSyncedHash is nil")
        XCTAssertEqual(cloudOffRow.consistency, .conflict, "Without direct baseline, different Mac & Switch saves classify as conflict/different")
    }

    // MARK: - CODE-03: Dual-Switch echo suppression (A pulls -> B receives 1 push, A does not loop) + rescan when cloud moves V1->V2

    func testCODE03DualSwitchPropagationDoesNotLoopAAndRescansWhenCloudChangesV1ToV2() async throws {
        let fm = FileManager.default
        let transport = ScriptedTransport()
        let devA = "aaaa000000000001"
        let devB = "bbbb000000000002"
        let tid = "0100C0DE03000000"
        let localSave = root.appendingPathComponent("c03-local/save", isDirectory: true)
        let cloudFolder = root.appendingPathComponent("c03-cloud", isDirectory: true)
        try fm.createDirectory(at: localSave, withIntermediateDirectories: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: tid, slot: 1)

        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: root.appendingPathComponent("reg-c03", isDirectory: true), transport: transport)
        store.autoSyncDebounceSeconds = 0.03
        store.gameExitSyncDelaySeconds = 0.03
        store.cloudChangeDebounceSeconds = 0.03
        store.wakeSyncDebounceSeconds = 0.03
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: devA, deviceName: "Switch A", model: "Switch OLED", linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.31"))
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: devB, deviceName: "Switch B", model: "Switch Lite", linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.32"))

        let ctx = SwitchAutoSyncContext(titleID: tid, localSave: localSave, cloudFolder: cloudFolder, slot: 1, includeDevice: false, isMacGameRunning: { false })
        store.autoSyncContextProvider = { $0.uppercased() == tid ? ctx : nil }
        store.cloudEnabledContextsProvider = { [ctx] }

        // Bring A and B online (A running tid -> busy: true, B idle)
        let v1Hash = try writeCloudArchive(tag: "v1-from-A", titleID: tid, to: cloudFile)
        transport.statusByKey[transport.key(devA, tid)] = SaveStatusItem(titleID: tid, exists: true, busy: true, hash: v1Hash, saved: 1_750_000_000, size: 10, files: 1)
        transport.statusByKey[transport.key(devB, tid)] = SaveStatusItem(titleID: tid, exists: true, busy: false, hash: "00000000000000000000000000000001", saved: 1_740_000_000, size: 10, files: 1)

        let v2Stage = root.appendingPathComponent("c03-v2/save", isDirectory: true)
        try fm.createDirectory(at: v2Stage, withIntermediateDirectories: true)
        try Data("v2-during-push".utf8).write(to: v2Stage.appendingPathComponent("slot.sav"))

        // Complete initial online sync before injecting the V2 rewrite hook
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devA, deviceName: "Switch A", model: "Switch OLED", host: "192.168.1.31", tcpPort: 45872, runningTitle: tid, generation: 1, paused: false))
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devB, deviceName: "Switch B", model: "Switch Lite", host: "192.168.1.32", tcpPort: 45872, runningTitle: "", generation: 1, paused: false))
        try await Task.sleep(nanoseconds: 120_000_000)

        // Reset: A produces V1 cloud save while cloud silently advances to V2 during B's frozen V1 push
        let freshV1Hash = try writeCloudArchive(tag: "v1-fresh-from-A", titleID: tid, to: cloudFile)
        transport.relayCalls.removeAll()
        var bPushCount = 0
        transport.relayHandler = { device, _, policy, _ in
            if device.deviceID.lowercased() == devA {
                return .pulledFromSwitchToCloud(hash: freshV1Hash, files: 1)
            }
            if device.deviceID.lowercased() == devB && policy == .pushOnlyToSwitch {
                bPushCount += 1
                if bPushCount == 1 {
                    // Simulate cloud changing to V2 mid-push to B
                    _ = DMSyncArchive.packSave(save: v2Stage, titleID: tid, device: "OtherMac", to: cloudFile, includeDevice: false)
                }
                return .pushedFromCloudToSwitch(hash: freshV1Hash, generation: UInt64(bPushCount + 1))
            }
            return .alreadyInStep(hash: freshV1Hash)
        }

        // A exits game -> pulls to cloud (bidirectional) and queues pushOnlyToSwitch to B -> B rescans V2
        transport.statusByKey[transport.key(devA, tid)] = SaveStatusItem(titleID: tid, exists: true, busy: false, hash: freshV1Hash, saved: 1_750_000_100, size: 10, files: 1)
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devA, deviceName: "Switch A", model: "Switch OLED", host: "192.168.1.31", tcpPort: 45872, runningTitle: "", generation: 2, paused: false))
        try await Task.sleep(nanoseconds: 350_000_000)

        let aCalls = transport.relayCalls.filter { $0.deviceID == devA }
        let bCalls = transport.relayCalls.filter { $0.deviceID == devB }
        XCTAssertTrue(aCalls.contains(where: { $0.policy == .bidirectional }), "Switch A exit should run bidirectional pull")
        XCTAssertGreaterThanOrEqual(bCalls.count, 2, "Switch B must receive V1 push from A AND auto-rescan V2 written during V1 push")
        XCTAssertTrue(bCalls.allSatisfy { $0.policy == .pushOnlyToSwitch })
    }

    // MARK: - CODE-04 + PLAN-02: Retain bidirectional across disconnect during exit debounce, block pushOnly downgrade, defer on Mac busy, pause on conflict

    func testCODE04OfflineDuringDebouncePreservesBidirectionalAndMacConflictPausesAutoPush() async throws {
        let fm = FileManager.default
        let transport = ScriptedTransport()
        let devID = "cccc111122223333"
        let tid = "0100C0DE04000000"
        let localSave = root.appendingPathComponent("c04-local/save", isDirectory: true)
        let cloudFolder = root.appendingPathComponent("c04-cloud", isDirectory: true)
        try fm.createDirectory(at: localSave, withIntermediateDirectories: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: tid, slot: 1)
        let c04Hash = try writeCloudArchive(tag: "c04-v1", titleID: tid, to: cloudFile)
        transport.statusByKey[transport.key(devID, tid)] = SaveStatusItem(
            titleID: tid, exists: true, busy: false, hash: c04Hash, saved: 1_750_000_000, size: 10, files: 1
        )

        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: root.appendingPathComponent("reg-c04", isDirectory: true), transport: transport)
        store.autoSyncDebounceSeconds = 0.08
        store.gameExitSyncDelaySeconds = 0.08
        store.wakeSyncDebounceSeconds = 0.04
        store.cloudChangeDebounceSeconds = 0.04
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: devID, deviceName: "Switch", model: "Switch OLED", linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.40"))

        var macRunning = false
        var macCloudConflict = false
        let makeCtx: @MainActor () -> SwitchAutoSyncContext = {
            SwitchAutoSyncContext(
                titleID: tid, localSave: localSave, cloudFolder: cloudFolder, slot: 1, includeDevice: false,
                isMacGameRunning: { macRunning },
                hasPendingMacCloudConflict: { macCloudConflict }
            )
        }
        store.autoSyncContextProvider = { $0.uppercased() == tid ? makeCtx() : nil }
        store.cloudEnabledContextsProvider = { [makeCtx()] }

        // 1) Game exits into 80ms debounce -> later pushOnly cannot downgrade; disconnect within 20ms
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devID, deviceName: "Switch", model: "Switch OLED", host: "192.168.1.40", tcpPort: 45872, runningTitle: tid, generation: 1, paused: false))
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devID, deviceName: "Switch", model: "Switch OLED", host: "192.168.1.40", tcpPort: 45872, runningTitle: "", generation: 2, paused: false))
        store.scheduleAutoRelaySyncAfterGameExit(deviceID: devID, titleID: tid, host: "192.168.1.40", directionPolicy: .pushOnlyToSwitch)
        try await Task.sleep(nanoseconds: 20_000_000)
        store.markDeviceOffline(deviceID: devID)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertTrue(transport.relayCalls.isEmpty, "Offline device must not run relay while disconnected")

        // On reconnect, must resume .bidirectional instead of downgrading to .pushOnlyToSwitch
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devID, deviceName: "Switch", model: "Switch OLED", host: "192.168.1.40", tcpPort: 45872, runningTitle: "", generation: 3, paused: false))
        try await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertEqual(transport.relayCalls.first?.policy, .bidirectional, "Reconnect must preserve .bidirectional exit review")

        // 2) Game exit while Mac is busy queues pendingMacBusyByKey and runs via flushPendingMacBusySyncs once idle
        transport.relayCalls.removeAll()
        macRunning = true
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devID, deviceName: "Switch", model: "Switch OLED", host: "192.168.1.40", tcpPort: 45872, runningTitle: tid, generation: 4, paused: false))
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devID, deviceName: "Switch", model: "Switch OLED", host: "192.168.1.40", tcpPort: 45872, runningTitle: "", generation: 5, paused: false))
        try await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertTrue(transport.relayCalls.isEmpty)
        macRunning = false
        await store.flushPendingMacBusySyncs().value
        XCTAssertEqual(transport.relayCalls.count, 1)
        XCTAssertEqual(transport.relayCalls[0].policy, .bidirectional)

        // 3) PLAN-02: Pause auto-push writes to Switch during unresolved Mac <-> iCloud conflict
        transport.relayCalls.removeAll()
        macCloudConflict = true
        _ = try writeCloudArchive(tag: "c04-v2-conflict", titleID: tid, to: cloudFile)
        await store.notifyCloudOrLocalSaveChanged(titleID: tid).value
        XCTAssertTrue(transport.relayCalls.isEmpty, "Unresolved Mac-iCloud conflict must pause auto push to Switch")
    }

    // MARK: - CODE-05: Serialize cross-device contention on same save lock and drop stale intents on configGeneration bump

    func testCODE05ResourceLockSerializesTwoSwitchesAndConfigGenerationDropsStaleIntent() async throws {
        let fm = FileManager.default
        let transport = ScriptedTransport()
        let devA = "aaaa111100000001"
        let devB = "bbbb222200000002"
        let tid = "0100C0DE05000000"
        let localSave = root.appendingPathComponent("c05-local/save", isDirectory: true)
        let cloudFolder = root.appendingPathComponent("c05-cloud", isDirectory: true)
        try fm.createDirectory(at: localSave, withIntermediateDirectories: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: tid, slot: 1)
        _ = try writeCloudArchive(tag: "c05-v1", titleID: tid, to: cloudFile)

        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: root.appendingPathComponent("reg-c05", isDirectory: true), transport: transport)
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: devA, deviceName: "A", model: "Switch OLED", linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.51"))
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: devB, deviceName: "B", model: "Switch Lite", linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.52"))
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devA, deviceName: "A", model: "Switch OLED", host: "192.168.1.51", tcpPort: 45872, runningTitle: "", generation: 1, paused: false))
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devB, deviceName: "B", model: "Switch Lite", host: "192.168.1.52", tcpPort: 45872, runningTitle: "", generation: 1, paused: false))

        let ctx = SwitchAutoSyncContext(titleID: tid, localSave: localSave, cloudFolder: cloudFolder, slot: 1, includeDevice: false, isMacGameRunning: { false })
        store.autoSyncContextProvider = { $0.uppercased() == tid ? ctx : nil }

        let concLock = NSLock()
        var active = 0
        var maxActive = 0
        let firstEntered = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        var firstSeen = false
        transport.relayHandler = { _, _, _, _ in
            concLock.lock()
            active += 1
            maxActive = max(maxActive, active)
            let isFirst = !firstSeen
            firstSeen = true
            concLock.unlock()
            if isFirst {
                firstEntered.signal()
                _ = releaseFirst.wait(timeout: .now() + 2.0)
            }
            concLock.lock()
            active -= 1
            concLock.unlock()
            return .alreadyInStep(hash: nil)
        }

        let genBefore = store.configGeneration
        let t1 = Task { @MainActor in
            await store.performAutoSync(deviceID: devA, titleID: tid, fallbackHost: "192.168.1.51", directionPolicy: .bidirectional, enqueuedConfigGeneration: genBefore)
        }
        let waited = await Task.detached { firstEntered.wait(timeout: .now() + 2.0) }.value
        XCTAssertEqual(waited, .success)

        // B queues behind A on the same localSave/cloudFile
        let t2 = Task { @MainActor in
            await store.performAutoSync(deviceID: devB, titleID: tid, fallbackHost: "192.168.1.52", directionPolicy: .bidirectional, enqueuedConfigGeneration: genBefore)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        // Switching player while B waits bumps configGeneration so B drops its stale intent on dequeue
        store.bumpConfigGeneration()
        releaseFirst.signal()
        await t1.value
        await t2.value

        XCTAssertEqual(maxActive, 1, "Shared resource lock must strictly serialize two Switches targeting the same save")
        XCTAssertEqual(transport.relayCalls.count, 1, "Queued Switch B intent must be dropped when configGeneration bumps before dequeue")
    }

    // MARK: - CODE-09: Per-device authGeneration stops late success from clearing newer auth failure; beacons stay unwritable

    func testCODE09DeviceAuthGenerationBlocksLateSuccessFromClearingAuthFailureAndBlocksWrites() async throws {
        let transport = ScriptedTransport()
        let devID = "9999888877776666"
        let tidA = "0100C0DE0900000A"
        let tidB = "0100C0DE0900000B"
        let localA = root.appendingPathComponent("c09-a/save", isDirectory: true)
        let localB = root.appendingPathComponent("c09-b/save", isDirectory: true)

        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: root.appendingPathComponent("reg-c09", isDirectory: true), transport: transport)
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: devID, deviceName: "OLED", model: "Switch OLED", linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.90"))

        // Title B starts refreshing first and pauses at the barrier (captures authGen = 0)
        let bEntered = DispatchSemaphore(value: 0)
        let bRelease = DispatchSemaphore(value: 0)
        transport.queryBarrierByKey[transport.key(devID, tidB)] = (bEntered, bRelease)
        transport.statusByKey[transport.key(devID, tidB)] = SaveStatusItem(titleID: tidB, exists: true, busy: false, hash: "11111111111111111111111111111111", saved: 1_750_000_000, size: 10, files: 1)

        let lateBRefresh = store.refreshTitle(tidB, localSave: localB, cloudFile: nil, slot: 1, includeDevice: false)
        let enteredOK = await Task.detached { bEntered.wait(timeout: .now() + 2.0) }.value
        XCTAssertEqual(enteredOK, .success)

        // Title A hits auth failure -> bumps device authGeneration and records authFailureMessageByID
        // R5: Production serializes TCP per deviceID; simulates a newer auth failure generation written while B holds the barrier
        store.recordDeviceAuthFailure(deviceID: devID, message: "HMAC authentication failed.", reason: .keyMismatch)
        XCTAssertNotNil(store.authFailureMessageByID[devID])
        XCTAssertEqual(store.authFailureReasonByID[devID], .keyMismatch)

        // Late title B success must not clear the newer device auth failure
        bRelease.signal()
        await lateBRefresh.value
        XCTAssertNotNil(store.authFailureMessageByID[devID], "Late success from older authGeneration must never clear newer auth failure")
        XCTAssertEqual(store.statuses(for: tidB).first?.authFailed, true)

        // Next serial query on tidA after auth failure must not turn fresh
        transport.errorByKey[transport.key(devID, tidA)] = SwitchSyncError.unauthorized("HMAC authentication failed.")
        await store.refreshTitle(tidA, localSave: localA, cloudFile: nil, slot: 1, includeDevice: false).value

        // New passive beacon must not clear auth failure or flip cache writable/fresh
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devID, deviceName: "OLED", model: "Switch OLED", host: "192.168.1.90", tcpPort: 45872, runningTitle: "", generation: 9, paused: false))
        XCTAssertNotNil(store.authFailureMessageByID[devID])
        XCTAssertEqual(store.statuses(for: tidA).first?.isFreshQuery, false)

        // Any manual write during auth failure is rejected with 0 transport calls
        let c09Cloud = root.appendingPathComponent("c09-cloud", isDirectory: true)
        let c09Auth = SwitchManualWriteAuthorization(
            direction: .switchToCloud,
            deviceID: devID,
            titleID: tidA,
            slot: 1,
            includeDevice: false,
            localSavePath: localA.path,
            cloudFilePath: SwitchDeviceRegistry.cloudArchiveURL(in: c09Cloud, titleID: tidA, slot: 1).path,
            configGeneration: store.configGeneration,
            expectedSwitchState: .absent,
            expectedCloudState: .absent
        )
        await store.relaySyncWithCloud(
            deviceID: devID, titleID: tidA, localSave: localA,
            cloudFolder: c09Cloud,
            slot: 1, includeDevice: false, isMacGameRunning: { false }, authorization: c09Auth
        ).value
        XCTAssertTrue(transport.relayCalls.isEmpty)
        XCTAssertEqual(store.lastSyncMessageByTitle[tidA]?.ok, false)
    }

    // MARK: - CODE-11: CloudDirectoryWatcher FD cap fallback, stop when zero devices paired, and stop-generation guard

    func testCODE11CloudWatcherFDBudgetDegradationAndZeroPairedDevicesStop() throws {
        let fm = FileManager.default
        let transport = ScriptedTransport()
        let cloudFolder = root.appendingPathComponent("c11-cloud", isDirectory: true)
        var contexts: [SwitchAutoSyncContext] = []
        for idx in 0..<5 {
            let tid = String(format: "0100C0DE1100000%d", idx)
            let dir = cloudFolder.appendingPathComponent(tid, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            contexts.append(SwitchAutoSyncContext(
                titleID: tid,
                localSave: root.appendingPathComponent("c11-local-\(idx)/save", isDirectory: true),
                cloudFolder: cloudFolder, slot: 1, includeDevice: false,
                isMacGameRunning: { false }
            ))
        }

        // Small FD budget (2) verifies safe fallback without leaking FDs
        let store = SwitchSyncStore(
            localizer: Localizer(.en),
            rootDirectory: root.appendingPathComponent("reg-c11", isDirectory: true),
            transport: transport,
            maxWatchedFDs: 2
        )
        store.cloudEnabledContextsProvider = { contexts }

        // Open zero watcher FDs when no Switch is paired
        store.reconfigureCloudWatchers(synchronousForTesting: true)
        XCTAssertEqual(store.activeCloudWatchedDirectoryCount, 0)
        XCTAssertEqual(store.activeCloudWatcherOpenFDCount, 0)

        // Adding one Switch rebuilds watcher capped at maxWatchedFDs == 2 and marks degraded
        let devID = "1111222233334444"
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: devID, deviceName: "OLED", model: "Switch OLED", linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.11"))
        store.reconfigureCloudWatchers(synchronousForTesting: true)
        XCTAssertEqual(store.activeCloudWatchedDirectoryCount, 2)
        XCTAssertLessThanOrEqual(store.activeCloudWatcherOpenFDCount, 2)
        XCTAssertTrue(store.isCloudWatcherDegraded)

        // Removing the last Switch stops watching and frees all FDs
        XCTAssertTrue(store.removeDevice(id: devID))
        XCTAssertEqual(store.activeCloudWatchedDirectoryCount, 0)
    }

    // MARK: - CODE-12: registry == nil fails explicitly, blocks deleting target during deploy, exact exportDeployZip Result

    func testCODE12UnavailableRegistryReturnsFalseDeployBlocksDeletionAndExportReturnsExactResult() async throws {
        let fm = FileManager.default
        let transport = ScriptedTransport()
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: root.appendingPathComponent("reg-c12", isDirectory: true), transport: transport)
        let devID = "1212121212121212"
        let keyHex = LinkKey.generateRandom().hexString

        // 1) addOrUpdateDevice returns false when registry is unavailable
        store.simulateUnavailableRegistry = true
        store.reloadRegistry()
        XCTAssertFalse(store.addOrUpdateDevice(deviceID: devID, deviceName: "Fail", model: "Switch", linkKeyHex: keyHex, host: nil))
        XCTAssertTrue(store.devices.isEmpty)

        // Restoring registry allows normal registration
        store.simulateUnavailableRegistry = false
        store.reloadRegistry()
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: devID, deviceName: "My Switch", model: "Switch OLED", linkKeyHex: keyHex, host: nil))

        // 2) Block deleting the target device during deploy/upgrade
        store.deployingDeviceID = devID
        XCTAssertFalse(store.removeDevice(id: devID), "Removing the device currently being deployed/upgraded must be blocked")
        XCTAssertEqual(store.devices.count, 1)
        store.deployingDeviceID = nil
        XCTAssertTrue(store.removeDevice(id: devID))
        XCTAssertTrue(store.devices.isEmpty)

        // 3) exportDeployZip returns the exact Result without reading shared lastDeployMessage
        let artDir = root.appendingPathComponent("c12-art", isDirectory: true)
        try fm.createDirectory(at: artDir, withIntermediateDirectories: true)
        let nsp = artDir.appendingPathComponent("exefs.nsp")
        let tbx = artDir.appendingPathComponent("toolbox.json")
        try Data("NSP".utf8).write(to: nsp)
        try Data("{}".utf8).write(to: tbx)
        let opts = SwitchDeployOptions(
            mode: .newDevice,
            deviceID: devID,
            deviceName: "My Switch",
            linkKeyHex: keyHex,
            sysmoduleNSP: nsp,
            toolboxJSON: tbx,
            overlayOVL: nil
        )
        let destZip = root.appendingPathComponent("out-c12.zip")
        let exportRes = await store.exportDeployZip(options: opts, to: destZip).value
        switch exportRes {
        case .success(let writtenPaths):
            XCTAssertFalse(writtenPaths.isEmpty)
            XCTAssertTrue(fm.fileExists(atPath: destZip.path))
        case .failure(let err):
            XCTFail("Expected exportDeployZip .success, got \(err)")
        }
    }

    // MARK: - R2-03: Deferred bidirectional intent binds original slot/path/generation and drops on player switch

    func testR203DeferredBidirectionalIntentDropsOnPlayerSwitchAndNeverUploadsToNewSlot() async throws {
        let fm = FileManager.default
        let transport = ScriptedTransport()
        let devID = "aaaa203020302030"
        let tid = "0100020300000000"
        let cloudFolder = root.appendingPathComponent("r203-cloud", isDirectory: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)

        var activeSlot = 1
        var macRunning = true
        let localSlot1 = root.appendingPathComponent("r203-slot1/save", isDirectory: true)
        let localSlot2 = root.appendingPathComponent("r203-slot2/save_user2", isDirectory: true)

        let store = SwitchSyncStore(
            localizer: Localizer(.en),
            rootDirectory: root.appendingPathComponent("reg-r203", isDirectory: true),
            transport: transport
        )
        XCTAssertTrue(store.addOrUpdateDevice(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.203"
        ))
        store.autoSyncContextProvider = { queryTID in
            SwitchAutoSyncContext(
                titleID: queryTID,
                localSave: activeSlot == 1 ? localSlot1 : localSlot2,
                cloudFolder: cloudFolder,
                slot: activeSlot,
                includeDevice: activeSlot == 1,
                isMacGameRunning: { macRunning }
            )
        }

        // Switch exits while Mac is busy with same game -> defers bound to slot=1 and original configGeneration
        var clock = Date(timeIntervalSince1970: 1_800_203_000)
        store.handleIncomingBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.1.203", tcpPort: 45872, runningTitle: tid, generation: 1, paused: false
        ), at: clock)
        clock = clock.addingTimeInterval(1.0)
        store.handleIncomingBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.1.203", tcpPort: 45872, runningTitle: "", generation: 2, paused: false
        ), at: clock)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(transport.relayCalls.isEmpty, "Mac busy must defer bidirectional relay instead of running immediately")

        // Switching to slot 2 bumps configGeneration -> old slot 1 deferred item drops with 0 transfers
        activeSlot = 2
        macRunning = false
        store.bumpConfigGeneration()
        store.flushPendingMacBusySyncs()
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(transport.relayCalls.isEmpty, "R2-03: switching player slot must invalidate deferred intent and never upload under new slot")
    }

    // MARK: - R2-04: Re-verify device/auth/online state after acquiring lock; zero writes if removed or auth failed

    func testR204QueuedManualWriteRevalidatesDeviceAfterLockAndAbortsIfRemovedOrAuthFailed() async throws {
        let fm = FileManager.default
        let transport = ScriptedTransport()
        let devA = "aaaa204000000001"
        let devB = "bbbb204000000002"
        let tid = "0100020400000000"
        let cloudFolder = root.appendingPathComponent("r204-cloud", isDirectory: true)
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: tid, slot: 1)
        let localSave = root.appendingPathComponent("r204-local/save", isDirectory: true)
        try fm.createDirectory(at: localSave, withIntermediateDirectories: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)

        let store = SwitchSyncStore(
            localizer: Localizer(.en),
            rootDirectory: root.appendingPathComponent("reg-r204", isDirectory: true),
            transport: transport
        )
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: devA, deviceName: "Switch A", model: "Switch OLED", linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.10"))
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: devB, deviceName: "Switch B", model: "Switch Lite", linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.11"))

        let now = Date(timeIntervalSince1970: 1_800_204_000)
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devA, deviceName: "Switch A", model: "Switch OLED", host: "192.168.1.10", tcpPort: 45872, runningTitle: "", generation: 1, paused: false), at: now)
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devB, deviceName: "Switch B", model: "Switch Lite", host: "192.168.1.11", tcpPort: 45872, runningTitle: "", generation: 1, paused: false), at: now)

        let hashA = "11111111111111111111111111111111"
        let hashB = "22222222222222222222222222222222"
        transport.statusByKey[transport.key(devA, tid)] = SaveStatusItem(titleID: tid, exists: true, busy: false, hash: hashA, saved: 1_760_000_000, size: 128, files: 1)
        transport.statusByKey[transport.key(devB, tid)] = SaveStatusItem(titleID: tid, exists: true, busy: false, hash: hashB, saved: 1_760_000_000, size: 128, files: 1)
        await store.refreshTitle(tid, localSave: localSave, cloudFile: cloudFile, slot: 1, includeDevice: true).value

        let enteredA = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)
        transport.relayHandler = { device, _, _, _ in
            if device.deviceID.lowercased() == devA {
                enteredA.signal()
                _ = releaseA.wait(timeout: .now() + 5.0)
                return .alreadyInStep(hash: hashA)
            }
            return .pulledFromSwitchToCloud(hash: hashB, files: 1)
        }

        let authA = SwitchManualWriteAuthorization(
            direction: .switchToCloud, deviceID: devA, titleID: tid, slot: 1, includeDevice: true,
            localSavePath: localSave.path, cloudFilePath: cloudFile.path, configGeneration: store.configGeneration,
            expectedSwitchState: .present(hash: hashA), expectedCloudState: .absent
        )
        let authB = SwitchManualWriteAuthorization(
            direction: .switchToCloud, deviceID: devB, titleID: tid, slot: 1, includeDevice: true,
            localSavePath: localSave.path, cloudFilePath: cloudFile.path, configGeneration: store.configGeneration,
            expectedSwitchState: .present(hash: hashB), expectedCloudState: .absent
        )

        // A holds the shared serial lock and blocks in transport
        let taskA = store.relaySyncWithCloud(
            deviceID: devA, titleID: tid, localSave: localSave, cloudFolder: cloudFolder,
            slot: 1, includeDevice: true, isMacGameRunning: { false }, authorization: authA
        )
        let waitA = await Task.detached { enteredA.wait(timeout: .now() + 3.0) }.value
        XCTAssertEqual(waitA, .success)

        // B queues behind A with a valid authorization
        let taskB = store.relaySyncWithCloud(
            deviceID: devB, titleID: tid, localSave: localSave, cloudFolder: cloudFolder,
            slot: 1, includeDevice: true, isMacGameRunning: { false }, authorization: authB
        )
        try await Task.sleep(nanoseconds: 50_000_000)

        // Remove B while waiting -> B fails re-verification after A releases with 0 transport calls
        XCTAssertTrue(store.removeDevice(id: devB))
        releaseA.signal()
        await taskA.value
        await taskB.value

        XCTAssertEqual(transport.relayCalls.filter { $0.deviceID == devB }.count, 0, "R2-04: removed device waiting for lock must execute 0 writes")
        XCTAssertEqual(store.lastSyncMessageByTitle[tid]?.ok, false)
    }

    // MARK: - R2-08: Bounded fallback scanner detects unwatched game directories when FD budget is exceeded

    func testR208CloudWatcherUncoveredPathFallbackScannerActuallyTriggersPropagation() async throws {
        let fm = FileManager.default
        let transport = ScriptedTransport()
        let devID = "aaaa208000000001"
        let tid1 = "0100020800000001"
        let tid2 = "0100020800000002"
        let cloudFolder = root.appendingPathComponent("r208-cloud", isDirectory: true)
        try fm.createDirectory(at: cloudFolder.appendingPathComponent(tid1), withIntermediateDirectories: true)
        try fm.createDirectory(at: cloudFolder.appendingPathComponent(tid2), withIntermediateDirectories: true)

        let local1 = root.appendingPathComponent("r208-l1/save", isDirectory: true)
        let local2 = root.appendingPathComponent("r208-l2/save", isDirectory: true)
        try fm.createDirectory(at: local1, withIntermediateDirectories: true)
        try fm.createDirectory(at: local2, withIntermediateDirectories: true)
        let contexts = [
            SwitchAutoSyncContext(titleID: tid1, localSave: local1, cloudFolder: cloudFolder, slot: 1, includeDevice: false, isMacGameRunning: { false }),
            SwitchAutoSyncContext(titleID: tid2, localSave: local2, cloudFolder: cloudFolder, slot: 1, includeDevice: false, isMacGameRunning: { false }),
        ]

        let pushedExpectation = expectation(description: "Uncovered title2 change triggers fallback scan push")
        transport.relayHandler = { _, titleID, policy, _ in
            if titleID.uppercased() == tid2, policy == .pushOnlyToSwitch {
                pushedExpectation.fulfill()
                return .pushedFromCloudToSwitch(hash: "22222222222222222222222222222222", generation: 2, frozenCloudHash: "22222222222222222222222222222222")
            }
            return .alreadyInStep(hash: nil)
        }

        // maxWatchedFDs == 1 lets cloudFolder take the sole FD; tid1/tid2 fall back to the 0.05s scanner
        // Lengthen wakeSyncDebounceSeconds (60s) so only the R2-08 fallback scanner can trigger the push
        let store = SwitchSyncStore(
            localizer: Localizer(.en),
            rootDirectory: root.appendingPathComponent("reg-r208", isDirectory: true),
            transport: transport,
            maxWatchedFDs: 1,
            cloudWatcherFallbackInterval: 0.05
        )
        store.cloudChangeDebounceSeconds = 0.05
        store.wakeSyncDebounceSeconds = 60.0
        store.cloudEnabledContextsProvider = { contexts }
        store.autoSyncContextProvider = { queryTID in contexts.first { $0.titleID == queryTID.uppercased() } }
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: devID, deviceName: "Switch OLED", model: "Switch OLED", linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.208"))
        store.handleIncomingBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch OLED", model: "Switch OLED",
            host: "192.168.1.208", tcpPort: 45872, runningTitle: "", generation: 1, paused: false
        ))
        store.reconfigureCloudWatchers(synchronousForTesting: true)
        XCTAssertTrue(store.isCloudWatcherDegraded)
        XCTAssertEqual(store.activeCloudWatchedDirectoryCount, 1)

        // Writing save.dmsync to unwatched tid2 triggers fallback scanner push
        let cloudFile2 = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: tid2, slot: 1)
        _ = try writeCloudArchive(tag: "r208-fallback-v1", titleID: tid2, to: cloudFile2)

        await fulfillment(of: [pushedExpectation], timeout: 3.0)
        XCTAssertTrue(transport.relayCalls.contains { $0.titleID == tid2 && $0.policy == .pushOnlyToSwitch })
    }

    // MARK: - Feedback item 2: Authenticated traffic refreshes lastSeen beyond TTL; cached rows upgrade smoothly on beacon (CODE-09)

    func testOwnerFeedbackAuthenticatedSyncRefreshesLastSeenAndBeaconUpgradesCachedRowToOnline() async throws {
        let fm = FileManager.default
        let transport = ScriptedTransport()
        let devID = "aaaa300000000001"
        let tid = "0100030000000001"
        let cloudFolder = root.appendingPathComponent("owner2-cloud", isDirectory: true)
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: tid, slot: 1)
        let localSave = root.appendingPathComponent("owner2-local/save", isDirectory: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)

        var clock = Date(timeIntervalSince1970: 1_800_300_000)
        let store = SwitchSyncStore(
            localizer: Localizer(.zh),
            rootDirectory: root.appendingPathComponent("reg-owner2", isDirectory: true),
            transport: transport,
            now: { clock }
        )
        XCTAssertTrue(store.addOrUpdateDevice(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.99"
        ))
        store.autoSyncContextProvider = { queryTID in
            SwitchAutoSyncContext(
                titleID: queryTID, localSave: localSave, cloudFolder: cloudFolder,
                slot: 1, includeDevice: true, isMacGameRunning: { false }
            )
        }

        // 1) Initial offline cache row (isFromOfflineCache == true)
        await store.refreshTitle(tid, localSave: localSave, cloudFile: cloudFile, slot: 1, includeDevice: true).value
        XCTAssertEqual(store.statuses(for: tid).first?.isFromOfflineCache, true)

        // 2) Beacon triggers debounced read-only refresh upgrading offline cache row to fresh online row
        let hashV1 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        transport.statusByKey[transport.key(devID, tid)] = SaveStatusItem(
            titleID: tid, exists: true, busy: false, hash: hashV1, saved: 1_760_000_000, size: 512, files: 2
        )
        store.handleIncomingBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.1.99", tcpPort: 45872, runningTitle: "", generation: 1, paused: false
        ), at: clock)
        try await Task.sleep(nanoseconds: 250_000_000)
        let upgraded = try XCTUnwrap(store.statuses(for: tid).first)
        XCTAssertTrue(upgraded.isOnline)
        XCTAssertFalse(upgraded.isFromOfflineCache)
        XCTAssertTrue(upgraded.isFreshQuery)

        // 3) After 9s, authenticated relay success refreshes lastSeen so at 14s (>11s TTL) device stays online
        clock = clock.addingTimeInterval(9.0)
        transport.relayHandler = { _, _, _, _ in
            .pulledFromSwitchToCloud(hash: hashV1, files: 2)
        }
        let auth = SwitchManualWriteAuthorization(
            direction: .switchToCloud, deviceID: devID, titleID: tid, slot: 1, includeDevice: true,
            localSavePath: localSave.path, cloudFilePath: cloudFile.path, configGeneration: store.configGeneration,
            expectedSwitchState: .present(hash: hashV1), expectedCloudState: .absent
        )
        await store.relaySyncWithCloud(
            deviceID: devID, titleID: tid, localSave: localSave, cloudFolder: cloudFolder,
            slot: 1, includeDevice: true, isMacGameRunning: { false }, authorization: auth
        ).value

        clock = clock.addingTimeInterval(5.0)
        store.evaluatePresenceTimeouts(at: clock, probeBeforeOffline: false)
        XCTAssertNotNil(store.onlineByID[devID], "Authenticated TCP sync must refresh lastSeen so 11s TTL never flips active Switch back to offline cache")
        XCTAssertEqual(store.statuses(for: tid).first?.isFromOfflineCache, false)
    }

    // MARK: - R3-04: Rapid beacons + slow query coalesce in-flight refresh, preserve auth failure, and limit to visible titles

    func testR304ContinuousBeaconsCoalesceInFlightSlowQueryUpgradeCachedRowAndPreserveAuthFailure() async throws {
        let fm = FileManager.default
        let transport = ScriptedTransport()
        let devGood = "aaaa304000000001"
        let devAuthBad = "bbbb304000000002"
        let tidVisible = "0100030400000001"
        let tidHidden = "0100030400000002"
        let cloudFolder = root.appendingPathComponent("r304-cloud", isDirectory: true)
        let localVisible = root.appendingPathComponent("r304-vis/save", isDirectory: true)
        let localHidden = root.appendingPathComponent("r304-hid/save", isDirectory: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
        try fm.createDirectory(at: localVisible, withIntermediateDirectories: true)
        try fm.createDirectory(at: localHidden, withIntermediateDirectories: true)

        final class QueryMetrics: @unchecked Sendable {
            private let lock = NSLock()
            var activeVisible = 0
            var maxActiveVisible = 0
            var totalVisibleCalls = 0
            var hiddenCalls = 0
        }
        let metrics = QueryMetrics()

        final class SlowBeaconTransport: SwitchSyncClientTransport, @unchecked Sendable {
            let devGood: String
            let devAuthBad: String
            let tidVisible: String
            let tidHidden: String
            let metrics: QueryMetrics
            private let lock = NSLock()
            var offlinePhase = true

            init(devGood: String, devAuthBad: String, tidVisible: String, tidHidden: String, metrics: QueryMetrics) {
                self.devGood = devGood
                self.devAuthBad = devAuthBad
                self.tidVisible = tidVisible
                self.tidHidden = tidHidden
                self.metrics = metrics
            }

            func setOnline() { lock.lock(); offlinePhase = false; lock.unlock() }

            func discover(knownHosts: [String], timeout: TimeInterval) -> [DiscoveredSwitch] { [] }

            func queryTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool) throws -> (response: QuerySavesResponse, item: SaveStatusItem) {
                let lower = device.deviceID.lowercased()
                let upper = titleID.uppercased()
                if upper == tidHidden {
                    metrics.hiddenCalls += 1
                }
                if lower == devAuthBad {
                    throw SwitchSyncError.unauthorized("HMAC key mismatch")
                }
                lock.lock()
                let isOffline = offlinePhase
                lock.unlock()
                if isOffline {
                    throw SwitchSyncError.connectionFailed("Offline")
                }
                if upper == tidVisible {
                    metrics.activeVisible += 1
                    metrics.maxActiveVisible = max(metrics.maxActiveVisible, metrics.activeVisible)
                    metrics.totalVisibleCalls += 1
                    Thread.sleep(forTimeInterval: 0.25)
                    metrics.activeVisible -= 1
                }
                let item = SaveStatusItem(titleID: upper, exists: true, busy: false, hash: "11112222333344445555666677778888", saved: 1_760_000_000, size: 256, files: 2)
                return (QuerySavesResponse(runningTitle: "", generation: 2, paused: false, items: [item]), item)
            }

            func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, to destinationURL: URL) throws -> (result: DMSyncArchiveResult, done: PullSaveDone) {
                throw SwitchSyncError.notFound("Unused")
            }

            func pushTitle(device: SwitchDeviceRecord, host: String, titleID: String, archiveURL: URL, expectedHash: String, includeDevice: Bool) throws -> PushSaveOK {
                throw SwitchSyncError.notFound("Unused")
            }

            func relaySyncWithCloud(
                device: SwitchDeviceRecord, host: String, titleID: String, registry: SwitchDeviceRegistry,
                cloudFolder: URL, slot: Int, includeDevice: Bool, resolution: SwitchSyncConflictResolution?,
                expectedSnapshots: SwitchSyncExpectedSnapshots?, authorization: SwitchManualWriteAuthorization?,
                directionPolicy: SwitchSyncDirectionPolicy, backupHooks: SwitchSyncBackupHooks?
            ) throws -> SwitchTitleSyncOutcome {
                .alreadyInStep(hash: nil, cloudRawHash: nil)
            }
        }

        let slowTransport = SlowBeaconTransport(devGood: devGood, devAuthBad: devAuthBad, tidVisible: tidVisible, tidHidden: tidHidden, metrics: metrics)
        let store = SwitchSyncStore(
            localizer: Localizer(.zh),
            rootDirectory: root.appendingPathComponent("reg-r304", isDirectory: true),
            transport: slowTransport
        )
        store.beaconRefreshThrottleInterval = 0.05
        store.wakeSyncDebounceSeconds = 60.0
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: devGood, deviceName: "Switch Lite", model: "Switch Lite", linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.30"))
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: devAuthBad, deviceName: "Switch Bad", model: "Switch OLED", linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.31"))

        store.autoSyncContextProvider = { queryTID in
            let upper = queryTID.uppercased()
            let save = upper == tidVisible ? localVisible : localHidden
            return SwitchAutoSyncContext(titleID: upper, localSave: save, cloudFolder: cloudFolder, slot: 1, includeDevice: false, isMacGameRunning: { false })
        }

        // Seed offline cache rows for two titles (devAuthBad with auth failure), registering only tidVisible as visible
        await store.refreshTitle(tidVisible, localSave: localVisible, cloudFile: nil, slot: 1, includeDevice: false).value
        await store.refreshTitle(tidHidden, localSave: localHidden, cloudFile: nil, slot: 1, includeDevice: false).value
        XCTAssertEqual(store.statuses(for: tidVisible).first(where: { $0.deviceID == devGood })?.isFromOfflineCache, true)
        XCTAssertEqual(store.statuses(for: tidVisible).first(where: { $0.deviceID == devAuthBad })?.authFailed, true)

        metrics.hiddenCalls = 0
        store.registerActiveVisibleTitle(tidVisible)
        slowTransport.setOnline()

        // Send 8 passive beacons every 50ms (400ms total > 250ms slow query)
        let beacon = DiscoveredSwitch(deviceID: devGood, deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.1.30", tcpPort: 45872, runningTitle: "", generation: 2, paused: false)
        let badBeacon = DiscoveredSwitch(deviceID: devAuthBad, deviceName: "Switch Bad", model: "Switch OLED", host: "192.168.1.31", tcpPort: 45872, runningTitle: "", generation: 2, paused: false)
        for _ in 0..<8 {
            store.handleIncomingBeacon(beacon)
            store.handleIncomingBeacon(badBeacon)
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try await Task.sleep(nanoseconds: 350_000_000)

        let goodRow = try XCTUnwrap(store.statuses(for: tidVisible).first(where: { $0.deviceID == devGood }))
        let badRow = try XCTUnwrap(store.statuses(for: tidVisible).first(where: { $0.deviceID == devAuthBad }))
        XCTAssertTrue(goodRow.isOnline, "R3-04: slow query under continuous beacons must settle to online")
        XCTAssertFalse(goodRow.isFromOfflineCache, "R3-04: cached row must upgrade out of offline cache")
        XCTAssertTrue(goodRow.isFreshQuery, "R3-04: continuous beacons must not expire in-flight fresh query")
        XCTAssertEqual(metrics.maxActiveVisible, 1, "R3-04: concurrent read refreshes per title must stay bounded to 1")
        XCTAssertLessThanOrEqual(metrics.totalVisibleCalls, 2, "R3-04: 8 rapid beacons must coalesce instead of spawning 8 refreshes")
        XCTAssertEqual(metrics.hiddenCalls, 0, "R3-04: beacons must not refresh non-visible historical titles")
        XCTAssertTrue(badRow.authFailed, "R3-04 + CODE-09: auth failure must never be cleared by continuous beacons or refreshes")
        XCTAssertNotNil(store.authFailureMessageByID[devAuthBad])
        _ = transport
    }

    // MARK: - R3-06: alreadyInStep deduplicates by verified cloudRawHash only, never stale prefetch V1

    func testR306AlreadyInStepUsesVerifiedRawCloudHashOnlyAndNeverCachesStalePrereadHash() async throws {
        let fm = FileManager.default
        let transport = ScriptedTransport()
        let devID = "aaaa306000000001"
        let tid = "0100030600000001"
        let cloudFolder = root.appendingPathComponent("r306-cloud", isDirectory: true)
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: tid, slot: 1)
        let localSave = root.appendingPathComponent("r306-local/save", isDirectory: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
        try fm.createDirectory(at: localSave, withIntermediateDirectories: true)

        let v1Hash = try writeCloudArchive(tag: "r306-v1", titleID: tid, to: cloudFile)
        let store = SwitchSyncStore(
            localizer: Localizer(.en),
            rootDirectory: root.appendingPathComponent("reg-r306", isDirectory: true),
            transport: transport
        )
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite", linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.36"))
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.1.36", tcpPort: 45872, runningTitle: "", generation: 1, paused: false))
        store.autoSyncContextProvider = { queryTID in
            SwitchAutoSyncContext(titleID: queryTID, localSave: localSave, cloudFolder: cloudFolder, slot: 1, includeDevice: false, isMacGameRunning: { false })
        }

        // Prefetch saw V1, but coordinator saw V2 and returned alreadyInStep(hash: v2, cloudRawHash: nil) -> do not cache V1
        let v2Hash = "22222222222222222222222222222222"
        transport.relayHandler = { _, _, _, _ in
            .alreadyInStep(hash: v2Hash, cloudRawHash: nil)
        }
        await store.performAutoSync(deviceID: devID, titleID: tid, fallbackHost: "192.168.1.36", directionPolicy: .pushOnlyToSwitch)
        XCTAssertEqual(transport.relayCalls.count, 1)

        // Re-triggering with V1 must not be suppressed by the unverified prefetch
        transport.relayHandler = { _, _, _, _ in
            .alreadyInStep(hash: v2Hash, cloudRawHash: v1Hash)
        }
        await store.performAutoSync(deviceID: devID, titleID: tid, fallbackHost: "192.168.1.36", directionPolicy: .pushOnlyToSwitch)
        XCTAssertEqual(transport.relayCalls.count, 2, "R3-06: alreadyInStep with nil cloudRawHash must not cache stale preread hash")

        // This time coordinator returns verified cloudRawHash == v1Hash -> non-forced re-scan deduplicates
        await store.performAutoSync(deviceID: devID, titleID: tid, fallbackHost: "192.168.1.36", directionPolicy: .pushOnlyToSwitch)
        XCTAssertEqual(transport.relayCalls.count, 2, "R3-06: alreadyInStep with verified cloudRawHash must deduplicate subsequent identical non-forced scan")
    }

    // MARK: - Flap fix + R4-02: first success -> transient ioFailed clears isFreshQuery -> same-gen beacon converges to new hash

    func testTransientECONNRESETWithinBeaconTTLNeverFlipsActiveOnlineSwitchToOfflineCache() async throws {
        let fm = FileManager.default
        let transport = ScriptedTransport()
        let devID = "91711d68b265b52a"
        let tid = "01008CD0172D6000"
        let cloudFolder = root.appendingPathComponent("econnreset-cloud", isDirectory: true)
        let localSave = root.appendingPathComponent("econnreset-local/save", isDirectory: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
        try fm.createDirectory(at: localSave, withIntermediateDirectories: true)

        var clock = Date(timeIntervalSince1970: 1_800_500_000)
        let store = SwitchSyncStore(
            localizer: Localizer(.zh),
            rootDirectory: root.appendingPathComponent("reg-econnreset", isDirectory: true),
            transport: transport,
            now: { clock }
        )
        store.wakeSyncDebounceSeconds = 0.05
        store.beaconRefreshThrottleInterval = 0.05
        XCTAssertTrue(store.addOrUpdateDevice(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.31.12"
        ))
        let ctx = SwitchAutoSyncContext(
            titleID: tid, localSave: localSave, cloudFolder: cloudFolder, slot: 1, includeDevice: false,
            isMacGameRunning: { false }
        )
        store.autoSyncContextProvider = { _ in ctx }
        store.cloudEnabledContextsProvider = { [ctx] }
        store.registerActiveVisibleTitle(tid)

        // 1) First online beacon (generation=9) and fresh query -> stable online, isFreshQuery == true
        let hashV1 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let hashV2 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let beaconGen9 = DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 9, paused: false
        )
        transport.statusByKey[transport.key(devID, tid)] = SaveStatusItem(
            titleID: tid, exists: true, busy: false, hash: hashV1,
            saved: 1_760_000_000, size: 1024, files: 2
        )
        store.handleIncomingBeacon(beaconGen9, at: clock)
        try await Task.sleep(nanoseconds: 150_000_000)
        let wakeCallsAfterInitialOnline = transport.relayCalls.count
        let onlineRow = try XCTUnwrap(store.statuses(for: tid).first)
        XCTAssertTrue(onlineRow.isOnline)
        XCTAssertTrue(onlineRow.isFreshQuery)
        XCTAssertFalse(onlineRow.isFromOfflineCache)
        XCTAssertEqual(onlineRow.switchHash, hashV1)

        // 2) After 2s (inside 11s beaconTTL), simulate transient TCP ECONNRESET (recv() failed: 54)
        //    raising retry throttle temporarily to inspect exact post-failure state:
        //    - Keep onlineByID online and keep old timestamp display.
        //    - R4-02: Clear isFreshQuery = false to block writes based on stale state.
        clock = clock.addingTimeInterval(2.0)
        store.beaconRefreshThrottleInterval = 30.0
        transport.errorByKey[transport.key(devID, tid)] = SwitchSyncError.ioFailed("recv() failed: 54")
        await store.refreshTitle(tid, localSave: localSave, cloudFile: nil, slot: 1, includeDevice: false).value

        XCTAssertNotNil(store.onlineByID[devID], "Transient ECONNRESET within active beacon TTL must not delete onlineByID")
        let afterTransient = try XCTUnwrap(store.statuses(for: tid).first)
        XCTAssertTrue(afterTransient.isOnline, "Transient ECONNRESET within beacon TTL must not flip row to offline")
        XCTAssertFalse(afterTransient.isFromOfflineCache, "Transient ECONNRESET within beacon TTL must not flash offline cache")
        XCTAssertFalse(afterTransient.isFreshQuery, "R4-02: transient ioFailed must revoke isFreshQuery so stale snapshot cannot be written")
        XCTAssertNotNil(afterTransient.switchSaved, "R4-02: keep prior saved timestamp display while awaiting fresh retry")

        // Verify manual write is rejected while isFreshQuery == false (0 transport calls)
        let staleAuth = SwitchManualWriteAuthorization(
            direction: .switchToLocal, deviceID: devID, titleID: tid, slot: 1, includeDevice: false,
            localSavePath: localSave.path, cloudFilePath: nil, configGeneration: store.configGeneration,
            expectedSwitchState: .present(hash: hashV1), expectedLocalState: .absent
        )
        await store.pullToMac(
            deviceID: devID, titleID: tid, localSave: localSave, cloudFile: nil,
            slot: 1, includeDevice: false, authorization: staleAuth, isMacGameRunning: { false }
        ).value
        XCTAssertEqual(store.lastSyncMessageByTitle[tid]?.ok, false, "R4-02: manual write must be blocked while isFreshQuery is revoked")
        XCTAssertEqual(transport.pullCallCount, 0, "R4-02: blocked manual pull must invoke 0 transport pull calls")

        // 3) Switch recovers with hashV2 and sends same-gen beacon (generation 9) ->
        //    automatically re-queries to hashV2 and restores isFreshQuery == true without re-triggering wake push
        clock = clock.addingTimeInterval(3.0)
        store.beaconRefreshThrottleInterval = 0.05
        transport.errorByKey.removeValue(forKey: transport.key(devID, tid))
        transport.statusByKey[transport.key(devID, tid)] = SaveStatusItem(
            titleID: tid, exists: true, busy: false, hash: hashV2,
            saved: 1_760_000_500, size: 2048, files: 3
        )
        store.handleIncomingBeacon(beaconGen9, at: clock)
        try await Task.sleep(nanoseconds: 250_000_000)

        let recoveredRow = try XCTUnwrap(store.statuses(for: tid).first)
        XCTAssertTrue(recoveredRow.isOnline)
        XCTAssertTrue(recoveredRow.isFreshQuery, "R4-02: same-generation beacon after transient ioFailed must automatically refresh to fresh state")
        XCTAssertEqual(recoveredRow.switchHash, hashV2, "R4-02: automatic retry must update row to new Switch hash")
        XCTAssertEqual(transport.relayCalls.count, wakeCallsAfterInitialOnline, "R4-02: staying online across transient ioFailed must not trigger duplicate wake pushes")

        // 4) Beyond 11s TTL with true disconnect -> marks offline
        clock = clock.addingTimeInterval(15.0)
        transport.errorByKey[transport.key(devID, tid)] = SwitchSyncError.ioFailed("recv() failed: 54")
        await store.refreshTitle(tid, localSave: localSave, cloudFile: nil, slot: 1, includeDevice: false).value
        XCTAssertNil(store.onlineByID[devID])
        XCTAssertEqual(store.statuses(for: tid).first?.isOnline, false)
    }

    // MARK: - R4-02 supplement: Consecutive transient ioFailed without beacons caps at 3 backoff retries and resets on success

    func testR402BoundedActiveBackoffRetriesStopAtThreeWithoutBeaconsAndResetAfterSuccess() async throws {
        let fm = FileManager.default
        let transport = ScriptedTransport()
        let devID = "91711d68b265b52b"
        let tid = "01008CD0172D6001"
        let localSave = root.appendingPathComponent("r402-backoff/save", isDirectory: true)
        try fm.createDirectory(at: localSave, withIntermediateDirectories: true)

        let clock = Date(timeIntervalSince1970: 1_800_600_000)
        let store = SwitchSyncStore(
            localizer: Localizer(.zh),
            rootDirectory: root.appendingPathComponent("reg-r402-backoff", isDirectory: true),
            transport: transport,
            now: { clock }
        )
        store.wakeSyncDebounceSeconds = 60.0
        store.beaconRefreshThrottleInterval = 0.02
        XCTAssertTrue(store.addOrUpdateDevice(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.31.13"
        ))
        store.handleIncomingBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.31.13", tcpPort: 45872, runningTitle: "", generation: 1, paused: false
        ), at: clock)

        // Without beacons, continuous transient ioFailed stops after 1 initial + 3 backoff retries = 4 total
        let k = transport.key(devID, tid)
        transport.errorByKey[k] = SwitchSyncError.ioFailed("recv() failed: 54")
        await store.refreshTitle(tid, localSave: localSave, cloudFile: nil, slot: 1, includeDevice: false).value
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(transport.queryCallCountByKey[k], 4, "Active timed retries without new beacons must cap at 1 initial + 3 backoff retries")
        XCTAssertEqual(store.statuses(for: tid).first?.isFreshQuery, false)

        // Retry counter resets on success so future transient errors retry again
        transport.errorByKey.removeValue(forKey: k)
        transport.statusByKey[k] = SaveStatusItem(
            titleID: tid, exists: true, busy: false, hash: "cccccccccccccccccccccccccccccccc",
            saved: 1_760_000_900, size: 512, files: 1
        )
        await store.refreshTitle(tid, localSave: localSave, cloudFile: nil, slot: 1, includeDevice: false).value
        XCTAssertEqual(store.statuses(for: tid).first?.isFreshQuery, true)
        XCTAssertTrue(store.transientResetRetryCountByKey.isEmpty, "Successful query must clear transient retry counters")
    }

    // MARK: - Wake sweep pre-filter & priority: 116 empty games get 0 TCP, item #97 pushes immediately, visible first, PLAN-07 delete conflict

    func testWakeSweepSkips116EmptyCloudTitlesPrioritizesVisibleAndPreservesPlan07DeletedCloudConflict() async throws {
        let fm = FileManager.default
        let transport = ScriptedTransport()
        let devID = "91711d68b265b599"
        let uid = "10000160185ab0125654a00992e18a91"
        let regRoot = root.appendingPathComponent("reg-wake-120", isDirectory: true)
        let cloudFolder = root.appendingPathComponent("wake-120-cloud", isDirectory: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)

        let targetTID = "01008CF01BAAC000"      // index 96 (#97) has a cloud save ready to push
        let skippedTID = "010055E00CA68999"     // index 95 has a cloud save but returns skippedRemoteNewer (invisible: 0 extra refreshTitle)
        let deletedBaseTID = "0100D31E7E000001" // index 118 had a baseline whose cloud save was deleted (PLAN-07 must detect conflict)
        let visibleTID = "0100F151B1E00001"     // index 119 is visible with a cloud save (must run first)

        // Build 120 cloud-enabled contexts where 116 have no cloud save, no placeholder, and no baseline
        var contexts: [SwitchAutoSyncContext] = []
        var emptyTitleIDs: [String] = []
        for idx in 0..<120 {
            let tid: String
            switch idx {
            case 95: tid = skippedTID
            case 96: tid = targetTID
            case 118: tid = deletedBaseTID
            case 119: tid = visibleTID
            default:
                tid = String(format: "0100DEAD%08X", idx)
                emptyTitleIDs.append(tid)
            }
            let localSave = root.appendingPathComponent("wake-120-local/\(tid)/save", isDirectory: true)
            contexts.append(SwitchAutoSyncContext(
                titleID: tid,
                localSave: localSave,
                cloudFolder: cloudFolder,
                slot: 1,
                includeDevice: true,
                isMacGameRunning: { false }
            ))
        }
        XCTAssertEqual(emptyTitleIDs.count, 116)

        // Write real cloud save.dmsync only for targetTID / skippedTID / visibleTID
        let targetCloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: targetTID, slot: 1)
        let targetHash = try writeCloudArchive(tag: "target-v2", titleID: targetTID, to: targetCloudFile)
        let skippedCloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: skippedTID, slot: 1)
        _ = try writeCloudArchive(tag: "skipped-v1", titleID: skippedTID, to: skippedCloudFile)
        let visibleCloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: visibleTID, slot: 1)
        let visibleHash = try writeCloudArchive(tag: "visible-v1", titleID: visibleTID, to: visibleCloudFile)

        // Seed paired device (with preferredUserUID) and lastSyncedHash baseline for deletedBaseTID (no cloud file)
        let reg = try SwitchDeviceRegistry(rootDirectory: regRoot)
        try reg.upsertDevice(SwitchDeviceRecord(
            deviceID: devID,
            deviceName: "Switch Lite",
            model: "Switch Lite",
            linkKeyHex: LinkKey.generateRandom().hexString,
            lastHost: "192.168.31.12",
            preferredUserUID: uid
        ))
        let store = SwitchSyncStore(
            localizer: Localizer(.zh),
            rootDirectory: regRoot,
            transport: transport
        )
        store.wakeSyncDebounceSeconds = 0.03
        store.autoSyncDebounceSeconds = 0.03
        store.gameExitSyncDelaySeconds = 0.03
        XCTAssertEqual(store.devices.first?.preferredUserUID, uid)

        let deletedCloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: deletedBaseTID, slot: 1)
        let deletedScope = SwitchSyncScope(
            deviceID: devID, titleID: deletedBaseTID, userUID: uid,
            slot: 1, includeDevice: true, cloudFileURL: deletedCloudFile
        )
        try reg.updateRelayMetadata(scope: deletedScope) { meta in
            meta.lastSyncedHash = "11111111111111111111111111111111"
            meta.lastSwitchHash = "11111111111111111111111111111111"
        }

        let ctxByID = Dictionary(uniqueKeysWithValues: contexts.map { ($0.titleID, $0) })
        store.autoSyncContextProvider = { ctxByID[$0.uppercased()] }
        store.cloudEnabledContextsProvider = { contexts }
        store.registerActiveVisibleTitle(visibleTID)

        for tid in [visibleTID, targetTID, skippedTID, deletedBaseTID] {
            transport.statusByKey[transport.key(devID, tid)] = SaveStatusItem(
                titleID: tid, exists: true, busy: false,
                hash: "11111111111111111111111111111111", saved: 1_760_000_000, size: 128, files: 1
            )
        }
        transport.relayHandler = { _, tid, policy, _ in
            XCTAssertEqual(policy, .bidirectional, "Wake sweep must use safe .bidirectional on active filtered titles")
            switch tid.uppercased() {
            case visibleTID:
                return .pushedFromCloudToSwitch(hash: visibleHash, generation: 2, frozenCloudHash: visibleHash)
            case targetTID:
                return .pushedFromCloudToSwitch(hash: targetHash, generation: 3, frozenCloudHash: targetHash)
            case skippedTID:
                return .alreadyInStep(hash: nil, cloudRawHash: nil)
            case deletedBaseTID:
                return .conflict(cloudHash: nil, switchHash: "11111111111111111111111111111111")
            default:
                XCTFail("Empty-cloud no-baseline title \(tid) must never be contacted during wake sweep")
                return .alreadyInStep(hash: nil)
            }
        }

        // Trigger offline -> online wake sweep
        store.handleIncomingBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 1, paused: false
        ))
        try await Task.sleep(nanoseconds: 400_000_000)

        // 1) 116 empty games produce strictly 0 TCP relay or query calls
        let calledTitles = transport.relayCalls.map(\.titleID)
        for emptyTID in emptyTitleIDs {
            XCTAssertFalse(calledTitles.contains(emptyTID), "Empty title \(emptyTID) must have 0 relay calls")
            XCTAssertEqual(transport.queryCallCountByKey[transport.key(devID, emptyTID)] ?? 0, 0, "Empty title \(emptyTID) must have 0 query calls")
        }

        // 2) Strictly runs 4 candidates: visibleTID (Tier 0), deletedBaseTID (Tier 1), then skippedTID/targetTID (Tier 2)
        XCTAssertEqual(calledTitles, [visibleTID, deletedBaseTID, skippedTID, targetTID])
        XCTAssertEqual(store.lastSyncMessageByTitle[targetTID]?.ok, true)
        XCTAssertEqual(store.lastSyncMessageByTitle[visibleTID]?.ok, true)

        // 3) deletedBaseTID with baseline and deleted cloud file is still flagged as conflict (PLAN-07)
        XCTAssertEqual(store.lastSyncMessageByTitle[deletedBaseTID]?.ok, false)

        // 4) Invisible skippedTID returning alreadyInStep triggers no redundant second refreshTitle TCP request
        XCTAssertEqual(transport.queryCallCountByKey[transport.key(devID, skippedTID)] ?? 0, 0)
    }

    // MARK: - Post-game-exit auto-sync retries ECONNRESET 54 with backoff; never retries unauthorized/notFound; player switch cancels retry

    func testGameExitAutoSyncRetriesTransientECONNRESETAndNeverRetriesAuthOrNotFoundAndDropsOnConfigChange() async throws {
        let fm = FileManager.default
        let transport = ScriptedTransport()
        let devID = "91711d68b265b5aa"
        let uid = "10000160185ab0125654a00992e18a91"
        let regRoot = root.appendingPathComponent("reg-retry-54", isDirectory: true)
        let cloudFolder = root.appendingPathComponent("retry-54-cloud", isDirectory: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)

        let tidOk = "01008CF01BAAC000"
        let tidNotFound = "01007EF00011E000"
        let tidAuthFail = "0100A074FA110001"
        let tidConfigDrop = "0100C0AF16000001"

        let reg = try SwitchDeviceRegistry(rootDirectory: regRoot)
        try reg.upsertDevice(SwitchDeviceRecord(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            linkKeyHex: LinkKey.generateRandom().hexString, lastHost: "192.168.31.12", preferredUserUID: uid
        ))
        let store = SwitchSyncStore(localizer: Localizer(.zh), rootDirectory: regRoot, transport: transport)
        store.autoSyncDebounceSeconds = 0.02
        store.gameExitSyncDelaySeconds = 0.02
        store.wakeSyncDebounceSeconds = 60.0
        store.autoSyncTransientRetryDelays = [0.03, 0.04, 0.05]

        func makeCtx(_ tid: String) -> SwitchAutoSyncContext {
            SwitchAutoSyncContext(
                titleID: tid,
                localSave: root.appendingPathComponent("retry-54-local/\(tid)/save", isDirectory: true),
                cloudFolder: cloudFolder, slot: 1, includeDevice: true, isMacGameRunning: { false }
            )
        }
        let allCtx = [tidOk, tidNotFound, tidAuthFail, tidConfigDrop].map(makeCtx)
        let ctxMap = Dictionary(uniqueKeysWithValues: allCtx.map { ($0.titleID, $0) })
        store.autoSyncContextProvider = { ctxMap[$0.uppercased()] }
        store.cloudEnabledContextsProvider = { allCtx }

        let oldHash = try writeCloudArchive(
            tag: "old-cloud", titleID: tidOk,
            to: SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: tidOk, slot: 1)
        )
        let newSwitchHash = "eeb94821ea8b3ad20318c562b650b6ed"
        transport.statusByKey[transport.key(devID, tidOk)] = SaveStatusItem(
            titleID: tidOk, exists: true, busy: false, hash: newSwitchHash, saved: 1_798_289_870, size: 2048, files: 19
        )

        // 1) Game exit triggers .bidirectional: attempt 1 hits ioFailed("recv() failed: 54"), attempt 2 pulls new Switch save to iCloud
        var okAttempts = 0
        transport.relayHandler = { _, tid, policy, _ in
            switch tid.uppercased() {
            case tidOk:
                XCTAssertEqual(policy, .bidirectional)
                okAttempts += 1
                if okAttempts == 1 {
                    throw SwitchSyncError.ioFailed("recv() failed: 54")
                }
                return .pulledFromSwitchToCloud(hash: newSwitchHash, files: 19)
            case tidNotFound:
                throw SwitchSyncError.notFound("Target Switch save container does not exist.")
            case tidAuthFail:
                throw SwitchSyncError.unauthorized("HMAC mismatch")
            case tidConfigDrop:
                throw SwitchSyncError.ioFailed("recv() failed: 54")
            default:
                return .alreadyInStep(hash: oldHash)
            }
        }

        // Go online running tidOk -> exit game to trigger auto-sync
        store.handleIncomingBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.31.12", tcpPort: 45872, runningTitle: tidOk, generation: 20, paused: false
        ))
        store.handleIncomingBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 21, paused: false
        ))
        try await Task.sleep(nanoseconds: 350_000_000)

        XCTAssertEqual(okAttempts, 2, "Transient recv() failed: 54 must retry with backoff and succeed on second attempt")
        XCTAssertEqual(store.lastSyncMessageByTitle[tidOk]?.ok, true)
        XCTAssertTrue(store.autoSyncTransientRetryCountByKey.isEmpty, "Successful retry must clear retry counter")

        // 2) notFound never retries and invisible title triggers no extra refreshTitle TCP request
        let callsBeforeNF = transport.relayCalls.count
        await store.performAutoSync(deviceID: devID, titleID: tidNotFound, fallbackHost: "192.168.31.12", directionPolicy: .bidirectional)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(transport.relayCalls.count - callsBeforeNF, 1, "notFound must never be retried")
        XCTAssertEqual(transport.queryCallCountByKey[transport.key(devID, tidNotFound)] ?? 0, 0, "Invisible notFound must skip redundant refreshTitle")

        // 3) Switching player while backoff retry is queued cancels it immediately
        store.autoSyncTransientRetryDelays = [0.12, 0.12]
        let callsBeforeDrop = transport.relayCalls.count
        await store.performAutoSync(deviceID: devID, titleID: tidConfigDrop, fallbackHost: "192.168.31.12", directionPolicy: .bidirectional)
        XCTAssertEqual(transport.relayCalls.count - callsBeforeDrop, 1)
        store.bumpConfigGeneration()
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(transport.relayCalls.count - callsBeforeDrop, 1, "bumpConfigGeneration must cancel queued transient retry without cross-slot execution")

        // 4) unauthorized never retries and records auth failure
        store.autoSyncTransientRetryDelays = [0.02, 0.02]
        let callsBeforeAuth = transport.relayCalls.count
        await store.performAutoSync(deviceID: devID, titleID: tidAuthFail, fallbackHost: "192.168.31.12", directionPolicy: .bidirectional)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(transport.relayCalls.count - callsBeforeAuth, 1, "unauthorized must never be retried")
        XCTAssertNotNil(store.authFailureMessageByID[devID])
    }

    // MARK: - Switch offline play wakes online with unchanged processedCloudHash: pulls safely to iCloud, 116 empty get 0 TCP, conflicts untouched

    func testWakeBidirectionalPullsNewerSwitchSaveEvenWhenCloudHashUnchangedAndPreservesConflictGuard() async throws {
        let fm = FileManager.default
        let transport = ScriptedTransport()
        let devID = "91711d68b265b5bb"
        let uid = "10000160185ab0125654a00992e18a91"
        let regRoot = root.appendingPathComponent("reg-wake-bidir", isDirectory: true)
        let cloudFolder = root.appendingPathComponent("wake-bidir-cloud", isDirectory: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)

        let tidPull = "01008CF01BAAC000"
        let tidConflict = "0100C0AF1C700001"

        var contexts: [SwitchAutoSyncContext] = []
        var emptyTIDs: [String] = []
        for idx in 0..<118 {
            let tid: String
            switch idx {
            case 96: tid = tidPull
            case 117: tid = tidConflict
            default:
                tid = String(format: "0100CAFE%08X", idx)
                emptyTIDs.append(tid)
            }
            contexts.append(SwitchAutoSyncContext(
                titleID: tid,
                localSave: root.appendingPathComponent("wake-bidir-local/\(tid)/save", isDirectory: true),
                cloudFolder: cloudFolder, slot: 1, includeDevice: true, isMacGameRunning: { false }
            ))
        }
        XCTAssertEqual(emptyTIDs.count, 116)

        let pullCloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: tidPull, slot: 1)
        let unchangedCloudHash = try writeCloudArchive(tag: "base-v1", titleID: tidPull, to: pullCloudFile)
        let conflictCloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: tidConflict, slot: 1)
        let conflictCloudHash = try writeCloudArchive(tag: "conflict-cloud-v2", titleID: tidConflict, to: conflictCloudFile)

        let reg = try SwitchDeviceRegistry(rootDirectory: regRoot)
        try reg.upsertDevice(SwitchDeviceRecord(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            linkKeyHex: LinkKey.generateRandom().hexString, lastHost: "192.168.31.12", preferredUserUID: uid
        ))
        // Seed old baseline (cloud and prior Switch both at unchangedCloudHash)
        let pullScope = SwitchSyncScope(deviceID: devID, titleID: tidPull, userUID: uid, slot: 1, includeDevice: true, cloudFileURL: pullCloudFile)
        try reg.updateRelayMetadata(scope: pullScope) { meta in
            meta.lastSyncedHash = unchangedCloudHash
            meta.lastSwitchHash = unchangedCloudHash
            meta.lastCloudHash = unchangedCloudHash
        }
        let conflictScope = SwitchSyncScope(deviceID: devID, titleID: tidConflict, userUID: uid, slot: 1, includeDevice: true, cloudFileURL: conflictCloudFile)
        try reg.updateRelayMetadata(scope: conflictScope) { meta in
            meta.lastSyncedHash = "00000000000000000000000000000001"
            meta.lastSwitchHash = "00000000000000000000000000000001"
            meta.lastCloudHash = conflictCloudHash
        }

        let store = SwitchSyncStore(localizer: Localizer(.zh), rootDirectory: regRoot, transport: transport)
        store.wakeSyncDebounceSeconds = 0.03
        // Pre-record unchangedCloudHash in processedCloudHashByTarget to simulate no cloud change since last push
        store.recordProcessedCloudVersion(cloudFile: pullCloudFile, slot: 1, deviceID: devID, cloudHash: unchangedCloudHash)

        let ctxMap = Dictionary(uniqueKeysWithValues: contexts.map { ($0.titleID, $0) })
        store.autoSyncContextProvider = { ctxMap[$0.uppercased()] }
        store.cloudEnabledContextsProvider = { contexts }

        let newerSwitchHash = "eeb94821ea8b3ad20318c562b650b6ed"
        transport.statusByKey[transport.key(devID, tidPull)] = SaveStatusItem(
            titleID: tidPull, exists: true, busy: false, hash: newerSwitchHash, saved: 1_798_289_870, size: 2048, files: 19
        )
        transport.statusByKey[transport.key(devID, tidConflict)] = SaveStatusItem(
            titleID: tidConflict, exists: true, busy: false, hash: "ffffffffffffffffffffffffffffffff", saved: 1_798_289_880, size: 1024, files: 5
        )

        var cloudOverwriteCountOnConflict = 0
        transport.relayHandler = { _, tid, policy, _ in
            XCTAssertEqual(policy, .bidirectional)
            if tid.uppercased() == tidPull {
                return .pulledFromSwitchToCloud(hash: newerSwitchHash, files: 19)
            }
            if tid.uppercased() == tidConflict {
                return .conflict(cloudHash: conflictCloudHash, switchHash: "ffffffffffffffffffffffffffffffff")
            }
            cloudOverwriteCountOnConflict += 1
            XCTFail("Empty title \(tid) must not be contacted")
            return .alreadyInStep(hash: nil)
        }

        // Switch wakes after offline play -> must pull safely to iCloud even with unchanged processedCloudHash
        store.handleIncomingBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 23, paused: false
        ))
        try await Task.sleep(nanoseconds: 400_000_000)

        let called = transport.relayCalls.map(\.titleID)
        XCTAssertEqual(called, [tidPull, tidConflict], "Only the 2 active titles should be synced; 116 empty titles must have 0 TCP")
        for empty in emptyTIDs {
            XCTAssertEqual(transport.queryCallCountByKey[transport.key(devID, empty)] ?? 0, 0)
        }
        XCTAssertEqual(store.lastSyncMessageByTitle[tidPull]?.ok, true, "Newer Switch save must be auto-pulled to iCloud on wake")
        XCTAssertEqual(store.lastSuccessToast?.titleID, tidPull, "Successful sync must publish standard toast event")
        XCTAssertEqual(store.lastSyncMessageByTitle[tidConflict]?.ok, false, "Both-changed conflict must not overwrite and must alert user")
        XCTAssertEqual(cloudOverwriteCountOnConflict, 0)
    }

    /// Paired Switch manifest sync via `nxsync-devices.json` on Mac:
    /// 1) Adding/removing devices syncs to cloud without local IP.
    /// 2) Remote additions import locally and trigger discovery.
    /// 3) SHA-256 echo suppression prevents self-looping.
    /// 4) Presence of `nxsync-devices.json` still leaves 116 empty games at 0 TCP on wake sweep.
    @MainActor
    func testMacPairedDeviceCloudManifestSyncSelfEchoAndWakeZeroTCP() async throws {
        let regRoot = root.appendingPathComponent("mac-devsync-reg", isDirectory: true)
        let cloudRoot = root.appendingPathComponent("mac-devsync-cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: regRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloudRoot, withIntermediateDirectories: true)

        let transport = ScriptedTransport()
        let store = SwitchSyncStore(localizer: Localizer(.zh), rootDirectory: regRoot, transport: transport)
        store.cloudFolderProvider = { [cloudRoot] }

        let keyA = LinkKey.generateRandom().hexString
        XCTAssertTrue(store.addOrUpdateDevice(
            deviceID: "1111222233334444",
            deviceName: "Switch Lite",
            model: "Switch Lite",
            linkKeyHex: keyA,
            host: "192.168.31.12"
        ))
        // Wait for cloud sync triggered by addOrUpdateDevice
        _ = await store.syncPairedDevicesWithCloudIfConfigured(triggerDiscoveryOnImport: false).value

        let cloudManifestURL = SwitchSyncedDeviceManifest.cloudFileURL(in: cloudRoot)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cloudManifestURL.path))
        let cloudRaw = try String(contentsOf: cloudManifestURL, encoding: .utf8)
        XCTAssertFalse(cloudRaw.contains("192.168.31.12"))
        XCTAssertNotNil(store.lastObservedCloudManifestsByFolder[cloudRoot.standardizedFileURL]?.currentSHA256)

        // An echo from this Mac's write leaves the cloud manifest unchanged.
        let mtimeBefore = (try FileManager.default.attributesOfItem(atPath: cloudManifestURL.path)[.modificationDate] as? Date)
        store.syncPairedDevicesFromCloudWatcherIfNeeded()
        try await Task.sleep(nanoseconds: 120_000_000)
        let mtimeAfter = (try FileManager.default.attributesOfItem(atPath: cloudManifestURL.path)[.modificationDate] as? Date)
        XCTAssertEqual(mtimeBefore, mtimeAfter)

        // Simulate iPhone adding a second Switch to cloud: both watcher and manual sync import it
        let keyB = LinkKey.generateRandom().hexString
        var remoteManifest = try SwitchDeviceManifestSync.decodeManifest(Data(contentsOf: cloudManifestURL))
        remoteManifest.devices.append(SwitchSyncedDeviceEntry(
            deviceID: "5555666677778888",
            name: "Switch OLED",
            model: "Switch OLED",
            linkKeyHex: keyB,
            updatedAt: Date().addingTimeInterval(60)
        ))
        _ = try SwitchDeviceManifestSync.writeManifestFile(remoteManifest, to: cloudManifestURL)

        // Run explicit bidirectional sync (may race with watcher, must keep both devices and local IP)
        _ = await store.syncPairedDevicesWithCloudIfConfigured(triggerDiscoveryOnImport: true).value
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(Set(store.devices.map { $0.deviceID }), ["1111222233334444", "5555666677778888"])
        XCTAssertEqual(store.devices.first(where: { $0.deviceID == "1111222233334444" })?.lastHost, "192.168.31.12")
        XCTAssertEqual(store.devices.first(where: { $0.deviceID == "5555666677778888" })?.linkKeyHex, keyB)

        // Stop watcher first to verify explicit import accurately reports addedDeviceIDs
        store.stopCloudWatchers()
        let keyC = LinkKey.generateRandom().hexString
        var remoteManifest2 = try SwitchDeviceManifestSync.decodeManifest(Data(contentsOf: cloudManifestURL))
        remoteManifest2.devices.append(SwitchSyncedDeviceEntry(
            deviceID: "7777888899990000",
            name: "Switch 2",
            model: "Switch",
            linkKeyHex: keyC,
            updatedAt: Date().addingTimeInterval(120)
        ))
        _ = try SwitchDeviceManifestSync.writeManifestFile(remoteManifest2, to: cloudManifestURL)
        let explicitSync = await store.syncPairedDevicesWithCloudIfConfigured(triggerDiscoveryOnImport: true).value
        if case .synced(let outcome, _, _) = explicitSync.first {
            XCTAssertEqual(outcome.addedDeviceIDs, ["7777888899990000"])
        } else {
            XCTFail("Expected synced outcome on explicit remote import")
        }
        XCTAssertEqual(Set(store.devices.map { $0.deviceID }), ["1111222233334444", "5555666677778888", "7777888899990000"])

        // Verify 116 empty games still pre-filter to empty (0 TCP) when nxsync-devices.json exists
        var emptyInputs: [SwitchSyncStore.WakeSweepCandidateInput] = []
        for i in 0..<116 {
            emptyInputs.append(.init(
                index: i,
                titleID: String(format: "0100EEEE%08X", i),
                cloudFolder: cloudRoot,
                slot: 1,
                includeDevice: true
            ))
        }
        let filtered = SwitchSyncStore.filterAndPrioritizeWakeCandidates(
            deviceID: "1111222233334444",
            preferredUserUID: "",
            rootDirectory: regRoot,
            candidates: emptyInputs,
            activeVisibleTitleIDs: [],
            processedCloudHashByTarget: [:],
            skipProcessedCloudHash: false
        )
        XCTAssertTrue(filtered.isEmpty, "nxsync-devices.json must never pollute wake sweep candidate filtering")
    }

    func testCloudDirectoryWatcherFollowsDeviceManifestAfterLocalAndRemoteAtomicReplacements() async throws {
        let cloud = root.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let manifest = SwitchSyncedDeviceManifest.cloudFileURL(in: cloud)
        try SwitchDeviceManifestSync.writeManifestFile(.init(), to: manifest)

        let regRoot = root.appendingPathComponent("registry", isDirectory: true)
        let reg = try SwitchDeviceRegistry(rootDirectory: regRoot)
        let deviceID = "1122334455667788"
        let stamp = Date(timeIntervalSince1970: 1_800_000_000)
        try reg.upsertDevice(.init(deviceID: deviceID, deviceName: "First", model: "Switch",
                                   linkKeyHex: LinkKey.generateRandom().hexString, updatedAt: stamp))
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: regRoot, transport: ScriptedTransport())
        defer { store.stopCloudWatchers() }
        store.cloudFolderProvider = { [cloud] }
        store.cloudChangeDebounceSeconds = 60
        store.reconfigureCloudWatchers(synchronousForTesting: true)
        let results = await store.syncPairedDevicesWithCloudIfConfigured(triggerDiscoveryOnImport: false).value
        guard case .synced(let outcome, let written, _) = results.first else { return XCTFail("Initial write failed") }
        XCTAssertFalse(outcome.localChanged)
        XCTAssertNotNil(written)
        XCTAssertFalse(store.isCloudWatcherDegraded)

        var remote = try SwitchDeviceManifestSync.decodeManifest(Data(contentsOf: manifest))
        func writeInPlace(_ name: String) throws {
            remote.devices[0].name = name
            remote.devices[0].updatedAt += 60
            let data = try SwitchDeviceManifestSync.encodeManifest(remote).data
            let file = try FileHandle(forWritingTo: manifest)
            try file.write(contentsOf: data)
            try file.close()
        }
        func waitForName(_ expected: String) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(3)
            while store.devices.first?.deviceName != expected && clock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(store.devices.first?.deviceName, expected)
        }

        try writeInPlace("Other")
        try await waitForName("Other")
        remote.devices[0].name = "Third"
        remote.devices[0].updatedAt += 60
        try SwitchDeviceManifestSync.writeManifestFile(remote, to: manifest)
        try await waitForName("Third")
        try writeInPlace("Final")
        try await waitForName("Final")
    }

    func testSwitchSyncRefreshPublishesPinnedUIDAndEditPreservesPreferredName() async throws {
        let cloud = root.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let regRoot = root.appendingPathComponent("registry", isDirectory: true)
        let reg = try SwitchDeviceRegistry(rootDirectory: regRoot)
        let id = "1122334455667788"
        let key = LinkKey.generateRandom().hexString
        try reg.upsertDevice(.init(deviceID: id, deviceName: "Original", model: "Switch", linkKeyHex: key,
                                   lastHost: "192.0.2.10", preferredUserName: "Profile"))
        let transport = ScriptedTransport()
        let uid = "abcdef0123456789abcdef0123456789"
        let title = "0100C0DE11000000"
        transport.resolvedUserUID = uid
        transport.statusByKey[transport.key(id, title)] = .init(titleID: title, exists: false, busy: false, hash: "", saved: 0, size: 0, files: 0)
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: regRoot, transport: transport)
        defer { store.stopCloudWatchers() }
        store.cloudFolderProvider = { [cloud] }
        _ = await store.syncPairedDevicesWithCloudIfConfigured(triggerDiscoveryOnImport: false).value
        let file = SwitchSyncedDeviceManifest.cloudFileURL(in: cloud)
        func cloudUID() -> String? {
            (try? SwitchDeviceManifestSync.decodeManifest(Data(contentsOf: file)))?.devices.first?.selectedUserID
        }
        XCTAssertNil(cloudUID())
        await store.refreshTitle(title, localSave: root.appendingPathComponent("save"), cloudFile: nil, includeDevice: false).value
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while cloudUID() == nil && clock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(cloudUID(), uid)

        XCTAssertTrue(store.addOrUpdateDevice(deviceID: id, deviceName: "Renamed", linkKeyHex: key, host: nil))
        _ = await store.syncPairedDevicesWithCloudIfConfigured(triggerDiscoveryOnImport: false).value
        XCTAssertEqual(reg.device(id: id)?.preferredUserName, "Profile")
        let manifest = try SwitchDeviceManifestSync.decodeManifest(Data(contentsOf: file))
        XCTAssertEqual(manifest.devices.first?.selectedUserName, "Profile")
    }
}
