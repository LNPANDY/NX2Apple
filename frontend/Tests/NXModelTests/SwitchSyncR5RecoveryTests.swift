import Foundation
import NXCore
import SwitchSaveSync
import XCTest
@testable import NXModel

private final class R5SimulatedTransport: SwitchSyncClientTransport, @unchecked Sendable {
    private let lock = NSLock()
    var failConnection = false
    var failIO = false
    var callDelaySeconds: TimeInterval = 0
    var activeCalls = 0
    var maxConcurrentCalls = 0
    var queryCalls = 0
    var relayCalls: [(titleID: String, policy: SwitchSyncDirectionPolicy)] = []
    var nextRelayHandler: ((String, SwitchSyncDirectionPolicy, SyncDiagnosticLog?) throws -> SwitchTitleSyncOutcome)?
    var diagEventsSawNil = 0
    var diagEventsSawNonNil = 0

    func discover(knownHosts: [String], timeout: TimeInterval) -> [DiscoveredSwitch] { [] }

    private func enterCall() {
        lock.lock()
        activeCalls += 1
        if activeCalls > maxConcurrentCalls { maxConcurrentCalls = activeCalls }
        lock.unlock()
    }

    private func leaveCall() {
        lock.lock()
        activeCalls -= 1
        lock.unlock()
    }

    func queryTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool) throws -> (response: QuerySavesResponse, item: SaveStatusItem) {
        enterCall()
        defer { leaveCall() }
        lock.lock()
        queryCalls += 1
        let delay = callDelaySeconds
        let failConn = failConnection
        let failIo = failIO
        lock.unlock()
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        if failConn { throw SwitchSyncError.connectionFailed("connect(192.168.31.12:45872) timed out: 60") }
        if failIo { throw SwitchSyncError.ioFailed("recv() failed: 54") }
        let item = SaveStatusItem(titleID: titleID, exists: true, busy: false, hash: "aaa111bbb222ccc333ddd444eee555ff", saved: 1_798_362_811, size: 100, files: 2, error: "")
        return (QuerySavesResponse(runningTitle: "", generation: 4, paused: false, items: [item]), item)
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
        try relaySyncWithCloud(
            device: device, host: host, titleID: titleID, registry: registry,
            cloudFolder: cloudFolder, slot: slot, includeDevice: includeDevice,
            resolution: resolution, expectedSnapshots: expectedSnapshots,
            authorization: authorization, directionPolicy: directionPolicy,
            backupHooks: backupHooks, diagLog: nil
        )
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
        backupHooks: SwitchSyncBackupHooks?,
        diagLog: SyncDiagnosticLog?
    ) throws -> SwitchTitleSyncOutcome {
        enterCall()
        defer { leaveCall() }
        lock.lock()
        relayCalls.append((titleID, directionPolicy))
        if diagLog == nil { diagEventsSawNil += 1 } else { diagEventsSawNonNil += 1 }
        let delay = callDelaySeconds
        let failConn = failConnection
        let failIo = failIO
        let handler = nextRelayHandler
        lock.unlock()
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        if failConn { throw SwitchSyncError.connectionFailed("connect(192.168.31.12:45872) timed out: 60") }
        if failIo { throw SwitchSyncError.ioFailed("Connection closed by peer.") }
        if let handler { return try handler(titleID, directionPolicy, diagLog) }
        return .alreadyInStep(hash: nil)
    }

    func resolveUserUID(device: SwitchDeviceRecord, host: String, registry: SwitchDeviceRegistry?) throws -> String {
        device.preferredUserUID ?? "10000160185ab0125654a00992e18a91"
    }
}

@MainActor
final class SwitchSyncR5RecoveryTests: XCTestCase {
    private let tid = "01008CF01BAAC000"
    private let devID = "57a7cbe7b1ab87c2"
    private let uid = "10000160185ab0125654a00992e18a91"

    private func makeFixture() throws -> (tmp: URL, root: URL, local: URL, cloudDir: URL, cloudFile: URL, dev: SwitchDeviceRecord, ctx: SwitchAutoSyncContext) {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("nx-r5-\(UUID().uuidString)", isDirectory: true)
        let root = tmp.appendingPathComponent("switch-sync", isDirectory: true)
        let local = tmp.appendingPathComponent("local/\(tid)", isDirectory: true)
        let cloudRoot = tmp.appendingPathComponent("cloud", isDirectory: true)
        let cloudDir = cloudRoot.appendingPathComponent(tid, isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloudDir, withIntermediateDirectories: true)
        try Data("save-v1".utf8).write(to: local.appendingPathComponent("slot00.bin"))
        let cloudFile = cloudDir.appendingPathComponent("save.dmsync")
        _ = try XCTUnwrap(CloudSaveArchive.packSave(save: local, titleID: tid, to: cloudFile, includeDevice: false))
        let reg = try SwitchDeviceRegistry(rootDirectory: root)
        let dev = SwitchDeviceRecord(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            linkKeyHex: String(repeating: "a", count: 64), lastHost: "192.168.31.12",
            lastPort: 45872, preferredUserUID: uid
        )
        try reg.upsertDevice(dev)
        let ctx = SwitchAutoSyncContext(
            titleID: tid, localSave: local, cloudFolder: cloudRoot,
            slot: 1, includeDevice: true, isMacGameRunning: { false }
        )
        return (tmp, root, local, cloudDir, cloudFile, dev, ctx)
    }

    func testDisconnectThenSteadyHeartbeatRecoversPendingAndStopsAtCap() async throws {
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.tmp) }
        let transport = R5SimulatedTransport()
        transport.failConnection = true
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: fx.root, transport: transport)
        store.wakeSyncDebounceSeconds = 0.01
        store.wakeSweepCooldownSeconds = 0.12
        store.maxDeferredWakeRetries = 2
        store.autoSyncTransientRetryDelays = []
        store.cloudEnabledContextsProvider = { [fx.ctx] }
        store.autoSyncContextProvider = { _ in fx.ctx }

        let t0 = Date()
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.31.12", tcpPort: 45872, runningTitle: tid, generation: 3, paused: false, discoveredAt: t0), at: t0)
        // Simulate game exit (gen=4) -> triggers bidirectional check which MUST fail with connectionFailed
        store.autoSyncDebounceSeconds = 0.01
        store.gameExitSyncDelaySeconds = 0.01
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 4, paused: false, discoveredAt: t0.addingTimeInterval(0.02)), at: t0.addingTimeInterval(0.02))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(store.diagLog.readCombinedText().contains("auto_sync_transport_failed"), "Exit sync must hit connectionFailed first")

        // Device recovers on a STEADY gen=4 heartbeat (no generation bump, no endpoint change).
        transport.failConnection = false
        transport.nextRelayHandler = { _, policy, _ in
            XCTAssertEqual(policy, .bidirectional)
            return .pulledFromSwitchToCloud(hash: "8a56262ab292154c084cd04304ccb8ef", files: 19)
        }
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 4, paused: false, discoveredAt: t0.addingTimeInterval(0.20)), at: t0.addingTimeInterval(0.20))
        try await Task.sleep(nanoseconds: 450_000_000)

        XCTAssertTrue(transport.relayCalls.contains(where: { $0.policy == .bidirectional }))
        let diag = store.diagLog.readCombinedText()
        XCTAssertTrue(diag.contains("wake_deferred_retry_scheduled") || diag.contains("wake_pending_recovery_scheduled"), diag)
        XCTAssertTrue(diag.contains("auto_sync_pulled_to_cloud"), diag)

        // Now verify bounded stop: continuous failure MUST stop at maxDeferredWakeRetries
        let fx2 = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx2.tmp) }
        let tFail = R5SimulatedTransport()
        tFail.failConnection = true
        let sFail = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: fx2.root, transport: tFail)
        sFail.wakeSyncDebounceSeconds = 0.01
        sFail.wakeSweepCooldownSeconds = 0.08
        sFail.maxDeferredWakeRetries = 2
        sFail.autoSyncTransientRetryDelays = []
        sFail.cloudEnabledContextsProvider = { [fx2.ctx] }
        sFail.autoSyncContextProvider = { _ in fx2.ctx }
        let ts = Date()
        sFail.handleIncomingBeacon(DiscoveredSwitch(deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 4, paused: false, discoveredAt: ts), at: ts)
        for i in 1...6 {
            try await Task.sleep(nanoseconds: 120_000_000)
            sFail.handleIncomingBeacon(DiscoveredSwitch(deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 4, paused: false, discoveredAt: ts.addingTimeInterval(Double(i) * 0.12)), at: ts.addingTimeInterval(Double(i) * 0.12))
        }
        XCTAssertLessThanOrEqual(tFail.relayCalls.count, 4)
        XCTAssertTrue(sFail.diagLog.readCombinedText().contains("wake_deferred_retry_exhausted"))
    }

    func testSingleDeviceSessionSerializesConcurrentRequests() async throws {
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.tmp) }
        let transport = R5SimulatedTransport()
        transport.callDelaySeconds = 0.08
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: fx.root, transport: transport)
        store.cloudEnabledContextsProvider = { [fx.ctx] }
        store.autoSyncContextProvider = { _ in fx.ctx }
        let t0 = Date()
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 4, paused: false, discoveredAt: t0), at: t0)

        let r1 = store.refreshTitle(tid, localSave: fx.local, cloudFile: fx.cloudFile, slot: 1, includeDevice: true)
        async let r2: Void = store.performAutoSync(deviceID: devID, titleID: tid, fallbackHost: "192.168.31.12", directionPolicy: .bidirectional, forceCheck: true)
        async let r3: Void = store.performAutoSync(deviceID: devID, titleID: "0100F2C0115B6000", fallbackHost: "192.168.31.12", directionPolicy: .pushOnlyToSwitch, forceCheck: true)
        await r1.value
        _ = await (r2, r3)

        XCTAssertEqual(transport.maxConcurrentCalls, 1, "All TCP operations to one Switch must serialize strictly")
        XCTAssertGreaterThanOrEqual(transport.queryCalls + transport.relayCalls.count, 2)
    }

    func testPushOnlyRemoteNewerLogsDiagAndRespectsAutoRecheckSetting() async throws {
        // Case A: allowed -> logs skippedRemoteNewer + diagLog non-nil + enqueues safe bidirectional recheck
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.tmp) }
        let transport = R5SimulatedTransport()
        var callNum = 0
        transport.nextRelayHandler = { _, policy, diagLog in
            XCTAssertNotNil(diagLog, "CloudWatcher must forward diagLog (B13)")
            callNum += 1
            if callNum == 1 && policy == .pushOnlyToSwitch {
                return .skippedRemoteNewer(cloudHash: "e8861600ed175a21f629111fe906862a", switchHash: "8a56262ab292154c084cd04304ccb8ef")
            }
            return .conflict(cloudHash: "e8861600ed175a21f629111fe906862a", switchHash: "8a56262ab292154c084cd04304ccb8ef")
        }
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: fx.root, transport: transport)
        store.wakeSyncDebounceSeconds = 0.01
        store.autoSyncDebounceSeconds = 0.01
        store.gameExitSyncDelaySeconds = 0.01
        store.cloudEnabledContextsProvider = { [fx.ctx] }
        store.autoSyncContextProvider = { _ in fx.ctx }
        store.allowAutoBidirectionalRecheck = true
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 4, paused: false, discoveredAt: Date()), at: Date())
        await store.performAutoSync(deviceID: devID, titleID: tid, fallbackHost: "192.168.31.12", directionPolicy: .pushOnlyToSwitch, forceCheck: true)
        try await Task.sleep(nanoseconds: 350_000_000)

        XCTAssertEqual(transport.diagEventsSawNil, 0)
        XCTAssertGreaterThanOrEqual(transport.diagEventsSawNonNil, 1)
        let diag = store.diagLog.readCombinedText()
        XCTAssertTrue(diag.contains("skippedRemoteNewer"), diag)
        XCTAssertTrue(diag.contains("8a56262ab292"), diag)
        XCTAssertTrue(diag.contains("remote_newer_recheck_enqueued"), diag)
        XCTAssertTrue(diag.contains("auto_sync_conflict"), "Diverged save must remain conflict, never auto-overwrite")

        // Case B: disabled auto bidirectional recheck -> MUST NOT enqueue bidirectional
        let fxB = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fxB.tmp) }
        let tB = R5SimulatedTransport()
        tB.nextRelayHandler = { _, _, _ in
            .skippedRemoteNewer(cloudHash: "e8861600ed175a21f629111fe906862a", switchHash: "8a56262ab292154c084cd04304ccb8ef")
        }
        let sB = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: fxB.root, transport: tB)
        sB.cloudEnabledContextsProvider = { [fxB.ctx] }
        sB.autoSyncContextProvider = { _ in fxB.ctx }
        sB.allowAutoBidirectionalRecheck = false
        sB.handleIncomingBeacon(DiscoveredSwitch(deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 4, paused: false, discoveredAt: Date()), at: Date())
        await sB.performAutoSync(deviceID: devID, titleID: tid, fallbackHost: "192.168.31.12", directionPolicy: .pushOnlyToSwitch, forceCheck: true)

        XCTAssertFalse(tB.relayCalls.contains(where: { $0.policy == .bidirectional }))
        XCTAssertFalse(sB.diagLog.readCombinedText().contains("remote_newer_recheck_enqueued"))
    }

    func testStaleCacheOnIOResetMarksFromOfflineCacheAndNotFresh() async throws {
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.tmp) }
        let transport = R5SimulatedTransport()
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: fx.root, transport: transport)
        store.maxDeferredWakeRetries = 0
        store.beaconRefreshThrottleInterval = 5.0
        let t0 = Date()
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 4, paused: false, discoveredAt: t0), at: t0)
        await store.refreshTitle(tid, localSave: fx.local, cloudFile: fx.cloudFile, slot: 1, includeDevice: true).value
        XCTAssertEqual(store.titleStatuses[tid]?.first?.isFreshQuery, true)

        transport.failIO = true
        await store.refreshTitle(tid, localSave: fx.local, cloudFile: fx.cloudFile, slot: 1, includeDevice: true).value
        let row = try XCTUnwrap(store.titleStatuses[tid]?.first)
        XCTAssertFalse(row.isFreshQuery)
        XCTAssertFalse(row.isFromOfflineCache)
        XCTAssertTrue(row.isOnline)
    }

    func testColdStartBeaconBeforeProviderReadyDoesNotDropInitialWakeSweep() async throws {
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.tmp) }
        let transport = R5SimulatedTransport()
        transport.nextRelayHandler = { _, policy, _ in
            XCTAssertEqual(policy, .bidirectional)
            return .pulledFromSwitchToCloud(hash: "8a56262ab292154c084cd04304ccb8ef", files: 19)
        }
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: fx.root, transport: transport)
        store.wakeSyncDebounceSeconds = 0.01
        store.autoSyncDebounceSeconds = 0.01
        store.gameExitSyncDelaySeconds = 0.01
        let t0 = Date()
        store.handleIncomingBeacon(
            DiscoveredSwitch(deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 4, paused: false, discoveredAt: t0),
            at: t0
        )
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertNil(store.lastWakeSweepGenByDevice[devID], "Cold-start beacon before provider ready must not lock lastWakeSweepGen")
        XCTAssertTrue(store.diagLog.readCombinedText().contains("wake_sweep_deferred_no_provider"))
        XCTAssertEqual(transport.relayCalls.count, 0)

        store.cloudEnabledContextsProvider = { [fx.ctx] }
        store.autoSyncContextProvider = { _ in fx.ctx }
        store.notifyProvidersReady()
        try await Task.sleep(nanoseconds: 250_000_000)

        XCTAssertEqual(transport.relayCalls.count, 1)
        XCTAssertEqual(transport.relayCalls.first?.policy, .bidirectional)
        let diag = store.diagLog.readCombinedText()
        XCTAssertTrue(diag.contains("wake_sweep_triggered_after_provider_ready"), diag)
        XCTAssertTrue(diag.contains("wake_sweep_started"), diag)
        XCTAssertTrue(diag.contains("auto_sync_pulled_to_cloud"), diag)
    }

    func testGameExitSyncDelayAndCompactRetryBackoffDefaults() async throws {
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.tmp) }
        let transport = R5SimulatedTransport()
        transport.nextRelayHandler = { _, policy, _ in
            XCTAssertEqual(policy, .bidirectional)
            return .pulledFromSwitchToCloud(hash: "8a56262ab292154c084cd04304ccb8ef", files: 19)
        }
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: fx.root, transport: transport)
        XCTAssertEqual(store.gameExitSyncDelaySeconds, 1.0)
        XCTAssertEqual(store.autoSyncTransientRetryDelays, [1.0, 2.0])

        store.cloudEnabledContextsProvider = { [fx.ctx] }
        store.autoSyncContextProvider = { _ in fx.ctx }
        store.autoSyncDebounceSeconds = 0.02
        store.gameExitSyncDelaySeconds = 0.35
        store.wakeSyncDebounceSeconds = 60.0

        let t0 = Date()
        store.handleIncomingBeacon(
            DiscoveredSwitch(deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.31.12", tcpPort: 45872, runningTitle: tid, generation: 10, paused: false, discoveredAt: t0),
            at: t0
        )
        store.handleIncomingBeacon(
            DiscoveredSwitch(deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 11, paused: false, discoveredAt: t0.addingTimeInterval(0.01)),
            at: t0.addingTimeInterval(0.01)
        )
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(transport.relayCalls.count, 0, "Game-exit beacon must wait for gameExitSyncDelaySeconds before first TCP call")

        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(transport.relayCalls.count, 1, "Game-exit beacon must execute sync after delay elapses")
    }

    func testManualAutoSyncBypassesGameExitDelay() async throws {
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.tmp) }
        let transport = R5SimulatedTransport()
        transport.nextRelayHandler = { _, _, _ in
            .alreadyInStep(hash: "8a56262ab292154c084cd04304ccb8ef")
        }
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: fx.root, transport: transport)
        store.cloudEnabledContextsProvider = { [fx.ctx] }
        store.autoSyncContextProvider = { _ in fx.ctx }
        store.wakeSyncDebounceSeconds = 60.0
        store.gameExitSyncDelaySeconds = 5.0
        let t0 = Date()
        store.handleIncomingBeacon(
            DiscoveredSwitch(deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 1, paused: false, discoveredAt: t0),
            at: t0
        )

        let started = Date()
        await store.performAutoSync(deviceID: devID, titleID: tid, fallbackHost: "192.168.31.12", directionPolicy: .bidirectional)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
        XCTAssertEqual(transport.relayCalls.count, 1)
    }
}
