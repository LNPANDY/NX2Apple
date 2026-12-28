import Foundation
import SwitchSaveSync
import XCTest
@testable import NXCore
@testable import NXModel

private final class StoreFakeTransport: SwitchSyncClientTransport, @unchecked Sendable {
    private let lock = NSLock()
    var found: [DiscoveredSwitch] = []
    var discoverHook: (@Sendable () -> Void)?
    var statusByDevice: [String: SaveStatusItem] = [:]
    var pausedByDevice: [String: Bool] = [:]
    var errorByDevice: [String: Error] = [:]
    var queryDelayByDevice: [String: TimeInterval] = [:]
    var queryBarrierByDevice: [String: (entered: DispatchSemaphore, release: DispatchSemaphore)] = [:]
    var relayOutcome: SwitchTitleSyncOutcome = .alreadyInStep(hash: nil)
    var relayOutcomeByDevice: [String: SwitchTitleSyncOutcome] = [:]
    var relayHook: (@Sendable (_ deviceID: String, _ titleID: String, _ policy: SwitchSyncDirectionPolicy) -> SwitchTitleSyncOutcome?)?
    var relayCalls: [(deviceID: String, titleID: String, policy: SwitchSyncDirectionPolicy, resolution: SwitchSyncConflictResolution?)] = []
    var pullArchiveURL: URL?

    func discover(knownHosts: [String], timeout: TimeInterval) -> [DiscoveredSwitch] {
        lock.lock()
        let hook = discoverHook
        discoverHook = nil
        lock.unlock()
        hook?()
        lock.lock()
        defer { lock.unlock() }
        return found
    }

    func queryTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool) throws -> (response: QuerySavesResponse, item: SaveStatusItem) {
        lock.lock()
        let delay = queryDelayByDevice[device.deviceID] ?? 0
        let barrier = queryBarrierByDevice.removeValue(forKey: device.deviceID)
        lock.unlock()
        if let barrier {
            barrier.entered.signal()
            _ = barrier.release.wait(timeout: .now() + 5.0)
        }
        if delay > 0 {
            Thread.sleep(forTimeInterval: delay)
        }
        lock.lock()
        let injectedErr = errorByDevice[device.deviceID]
        let item = statusByDevice[device.deviceID]
        let paused = pausedByDevice[device.deviceID]
        lock.unlock()
        if let injectedErr { throw injectedErr }
        if let item {
            return (QuerySavesResponse(runningTitle: item.busy ? titleID : "", generation: 4, paused: paused, items: [item]), item)
        }
        throw SwitchSyncError.connectionFailed("Offline")
    }

    func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, to destinationURL: URL) throws -> (result: DMSyncArchiveResult, done: PullSaveDone) {
        lock.lock()
        let src = pullArchiveURL
        lock.unlock()
        guard let src else { throw SwitchSyncError.notFound("Unused") }
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: destinationURL)
        try FileManager.default.copyItem(at: src, to: destinationURL)
        let verified = try XCTUnwrap(DMSyncArchive.readArchive(at: destinationURL, into: nil))
        return (verified, PullSaveDone(hash: verified.snapshot.hash ?? "", archiveBytes: verified.bytes, generation: 5))
    }

    func pushTitle(device: SwitchDeviceRecord, host: String, titleID: String, archiveURL: URL, expectedHash: String, includeDevice: Bool) throws -> PushSaveOK {
        throw SwitchSyncError.notFound("Unused")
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
        relayCalls.append((device.deviceID, titleID, directionPolicy, resolution))
        let hook = relayHook
        let perDevice = relayOutcomeByDevice[device.deviceID.lowercased()]
        let outcome = relayOutcome
        lock.unlock()
        if let hooked = hook?(device.deviceID, titleID, directionPolicy) {
            return hooked
        }
        return perDevice ?? outcome
    }
}

@MainActor
final class SwitchSyncStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nxmodel-switch-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testDeferredCloudManifestRetriesWithoutWatcherEvents() async throws {
        let cloud = root.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let manifest = SwitchSyncedDeviceManifest.cloudFileURL(in: cloud)
        let placeholder = DMSyncArchive.iCloudPlaceholderURL(for: manifest)
        try Data().write(to: placeholder)
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: root, transport: StoreFakeTransport())
        defer { store.stopCloudWatchers() }
        store.cloudFolderProvider = { [cloud] }
        XCTAssertTrue(store.devices.isEmpty)
        XCTAssertEqual(store.activeCloudWatcherOpenFDCount, 0)

        let results = await store.syncPairedDevicesWithCloudIfConfigured(triggerDiscoveryOnImport: false).value
        guard case .deferredPlaceholder = results.first else { return XCTFail("Expected a deferred first sync") }
        XCTAssertTrue(store.devices.isEmpty)
        let entry = SwitchSyncedDeviceEntry(deviceID: "1122334455667788", name: "Downloaded Switch",
                                            linkKeyHex: LinkKey.generateRandom().hexString, updatedAt: Date())
        try SwitchDeviceManifestSync.writeManifestFile(.init(devices: [entry]), to: manifest)
        try FileManager.default.removeItem(at: placeholder)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while store.devices.isEmpty && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(store.devices.map(\.deviceID), [entry.deviceID])
    }

    func testMultiDeviceDiscoveryAndPerTitleOnlineOfflineBusyStatus() async throws {
        let transport = StoreFakeTransport()
        let keyA = LinkKey.generateRandom().hexString
        let keyB = LinkKey.generateRandom().hexString
        let loc = Localizer(.en)

        let store = SwitchSyncStore(
            localizer: loc,
            rootDirectory: root.appendingPathComponent("switch-reg", isDirectory: true),
            transport: transport
        )

        XCTAssertTrue(store.addOrUpdateDevice(deviceID: "1111222233334444", deviceName: "Living Room OLED", model: "Switch OLED", linkKeyHex: keyA, host: "192.168.1.20"))
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: "aaaabbbbccccdddd", deviceName: "Lite", model: "Switch Lite", linkKeyHex: keyB, host: "172.20.10.4"))
        XCTAssertFalse(store.addOrUpdateDevice(deviceID: "bad", deviceName: "Bad", linkKeyHex: "bad", host: nil))
        XCTAssertEqual(store.devices.count, 2)

        let tid = "0100ABCDEF000000"
        transport.found = [
            DiscoveredSwitch(deviceID: "1111222233334444", deviceName: "OLED", model: "Switch OLED", host: "192.168.1.21", tcpPort: 45872, runningTitle: "", generation: 5, paused: false)
        ]
        transport.statusByDevice["1111222233334444"] = SaveStatusItem(
            titleID: tid, exists: true, busy: false, hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            saved: 1_700_000_000, size: 2048, files: 3
        )

        await store.discoverNow(timeout: 0.1).value
        XCTAssertEqual(store.onlineByID["1111222233334444"]?.host, "192.168.1.21")

        let localSave = root.appendingPathComponent("local/save", isDirectory: true)
        await store.refreshTitle(tid, localSave: localSave, cloudFile: nil, includeDevice: true).value
        let rows = store.statuses(for: tid)
        XCTAssertEqual(rows.count, 2)
        let oledRow = try XCTUnwrap(rows.first(where: { $0.deviceID == "1111222233334444" }))
        let liteRow = try XCTUnwrap(rows.first(where: { $0.deviceID == "aaaabbbbccccdddd" }))
        XCTAssertTrue(oledRow.isOnline)
        XCTAssertEqual(oledRow.consistency, .switchNewer)
        XCTAssertEqual(oledRow.deviceName, "Living Room OLED")
        XCTAssertEqual(store.ensureRegistry()?.device(id: oledRow.deviceID)?.deviceName, "Living Room OLED")
        XCTAssertFalse(liteRow.isOnline)
        XCTAssertTrue(liteRow.isFromOfflineCache)
        XCTAssertEqual(liteRow.consistency, .noSave)

        // Relay cloud sync reports success
        transport.relayOutcome = .pulledFromSwitchToCloud(hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", files: 3)
        let cloudDir = root.appendingPathComponent("cloud", isDirectory: true)
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudDir, titleID: tid, slot: 1)
        let relayAuth = SwitchManualWriteAuthorization(
            direction: .switchToCloud,
            deviceID: "1111222233334444",
            titleID: tid,
            slot: 1,
            includeDevice: true,
            localSavePath: localSave.path,
            cloudFilePath: cloudFile.path,
            configGeneration: store.configGeneration,
            expectedSwitchState: .present(hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
            expectedCloudState: .absent
        )
        await store.relaySyncWithCloud(
            deviceID: "1111222233334444",
            titleID: tid,
            localSave: localSave,
            cloudFolder: cloudDir,
            slot: 1,
            includeDevice: true,
            isMacGameRunning: { false },
            authorization: relayAuth
        ).value
        XCTAssertEqual(store.lastSyncMessageByTitle[tid]?.ok, true)
    }

    /// Regression 1: When Switch returns `saved == 0` with valid hash/files, `hasSwitchSave` is true and keeps the same-hash cached timestamp.
    func testRefreshTitleWithZeroSavedTimestampPreservesHasSaveAndCachedDate() async throws {
        let transport = StoreFakeTransport()
        let regDir = root.appendingPathComponent("reg-zero-saved", isDirectory: true)
        let devID = "111122223333b52a"
        let tid = "01008CF01BAAC000"
        let hashV1 = "11111111111111111111111111111111"
        let hashV2 = "22222222222222222222222222222222"
        let cachedDate = Date(timeIntervalSince1970: 1_750_000_000)

        let store = SwitchSyncStore(
            localizer: Localizer(.zh),
            rootDirectory: regDir,
            transport: transport
        )
        XCTAssertTrue(store.addOrUpdateDevice(
            deviceID: devID,
            deviceName: "Switch Lite",
            model: "Switch Lite",
            linkKeyHex: LinkKey.generateRandom().hexString,
            host: "192.168.1.88"
        ))

        // Pre-seed cached timestamp for the same hash (simulating a recent Mac -> Switch push)
        let reg = try SwitchDeviceRegistry(rootDirectory: regDir)
        try reg.saveRelayMetadata(RelayTitleMetadata(
            deviceID: devID,
            titleID: tid,
            lastSyncedHash: hashV1,
            lastSwitchHash: hashV1,
            lastCloudHash: nil,
            lastSyncDate: cachedDate,
            switchSaved: cachedDate,
            files: 19,
            bytes: 1_150_000,
            hasDeviceSave: false,
            hasSizeRecord: false
        ))

        // Legacy Switch sysmodule returns saved = 0 with valid hash/files/size
        transport.statusByDevice[devID] = SaveStatusItem(
            titleID: tid,
            exists: true,
            busy: false,
            hash: hashV1,
            saved: 0,
            size: 1_150_000,
            files: 19
        )
        let localSave = root.appendingPathComponent("zero-saved-local/save", isDirectory: true)
        await store.refreshTitle(tid, localSave: localSave, cloudFile: nil, includeDevice: true).value

        let row1 = try XCTUnwrap(store.statuses(for: tid).first)
        XCTAssertTrue(row1.isOnline)
        XCTAssertTrue(row1.hasSwitchSave)
        XCTAssertEqual(row1.switchFiles, 19)
        XCTAssertEqual(row1.switchBytes, 1_150_000)
        XCTAssertEqual(row1.switchSaved, cachedDate, "Same hash with saved=0 should preserve cached switchSaved timestamp")

        // Hash changes to hashV2 while saved remains 0: do not reuse old timestamp, keep hasSwitchSave true
        transport.statusByDevice[devID] = SaveStatusItem(
            titleID: tid,
            exists: true,
            busy: false,
            hash: hashV2,
            saved: 0,
            size: 1_160_000,
            files: 19
        )
        await store.refreshTitle(tid, localSave: localSave, cloudFile: nil, includeDevice: true).value
        let row2 = try XCTUnwrap(store.statuses(for: tid).first)
        XCTAssertTrue(row2.hasSwitchSave)
        XCTAssertNil(row2.switchSaved)
        XCTAssertEqual(row2.switchFiles, 19)
        XCTAssertEqual(row2.switchBytes, 1_160_000)
    }

    /// Regression 2: Passive UDP beacon keepalive, TTL offline probe, and immediate offline on refresh connection failure.
    func testPassiveBeaconTTLTimeoutAndRefreshFailureMarkDeviceOffline() async throws {
        let transport = StoreFakeTransport()
        let devID = "aaaa00001111b52a"
        let tid = "01008CF01BAAC000"
        let clockLock = NSLock()
        var currentTime = Date(timeIntervalSince1970: 1_800_000_000)
        let readNow: @Sendable () -> Date = {
            clockLock.lock()
            defer { clockLock.unlock() }
            return currentTime
        }
        func advance(_ seconds: TimeInterval) {
            clockLock.lock()
            currentTime = currentTime.addingTimeInterval(seconds)
            clockLock.unlock()
        }

        let store = SwitchSyncStore(
            localizer: Localizer(.zh),
            rootDirectory: root.appendingPathComponent("reg-ttl", isDirectory: true),
            transport: transport,
            now: readNow
        )
        store.beaconTTL = 11.0
        XCTAssertTrue(store.addOrUpdateDevice(
            deviceID: devID,
            deviceName: "Switch Lite",
            model: "Switch Lite",
            linkKeyHex: LinkKey.generateRandom().hexString,
            host: "192.168.1.77"
        ))

        let localSave = root.appendingPathComponent("ttl-local/save", isDirectory: true)
        transport.statusByDevice[devID] = SaveStatusItem(
            titleID: tid, exists: true, busy: false,
            hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", saved: 1_700_000_000, size: 1024, files: 2
        )
        await store.refreshTitle(tid, localSave: localSave, cloudFile: nil, includeDevice: true).value
        XCTAssertTrue(store.onlineByID[devID] != nil)
        XCTAssertEqual(store.statuses(for: tid).first?.isOnline, true)

        // Stay online within 5s after receiving a beacon (under TTL)
        let beacon = DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.1.77", tcpPort: 45872, runningTitle: "", generation: 5, paused: false
        )
        store.handleIncomingBeacon(beacon, at: readNow())
        advance(5.0)
        store.evaluatePresenceTimeouts(at: readNow(), probeBeforeOffline: false)
        XCTAssertNotNil(store.onlineByID[devID])
        XCTAssertEqual(store.statuses(for: tid).first?.isOnline, true)

        // Beyond 11s TTL with no unicast reply -> mark offline and refresh titleStatuses
        advance(7.0)
        transport.found = []
        store.evaluatePresenceTimeouts(at: readNow(), probeBeforeOffline: true)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertNil(store.onlineByID[devID])
        XCTAssertEqual(store.statuses(for: tid).first?.isOnline, false)
        XCTAssertEqual(store.statuses(for: tid).first?.isFromOfflineCache, true)

        // After coming back online, refreshTitle connection failure marks offline immediately
        store.handleIncomingBeacon(beacon, at: readNow())
        XCTAssertNotNil(store.onlineByID[devID])
        XCTAssertEqual(store.statuses(for: tid).first?.isOnline, true)

        transport.statusByDevice.removeValue(forKey: devID)
        await store.refreshTitle(tid, localSave: localSave, cloudFile: nil, includeDevice: true).value
        XCTAssertNil(store.onlineByID[devID])
        XCTAssertEqual(store.statuses(for: tid).first?.isOnline, false)
        XCTAssertEqual(store.statuses(for: tid).first?.isFromOfflineCache, true)
    }

    /// Regression 3: Switch game exit debounces `pullOnlyFromSwitch` auto-relay, guarding newer cloud, conflicts, and quick relaunch cancel.
    func testGameExitTransitionTriggersSafeDebouncedAutoRelaySyncToCloud() async throws {
        let transport = StoreFakeTransport()
        let devID = "bbbb00001111b52a"
        let tid = "01008CF01BAAC000"
        let localSave = root.appendingPathComponent("auto-local/save", isDirectory: true)
        let cloudFolder = root.appendingPathComponent("auto-cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: localSave, withIntermediateDirectories: true)

        var saveChangedCount = 0
        let store = SwitchSyncStore(
            localizer: Localizer(.zh),
            rootDirectory: root.appendingPathComponent("reg-auto-relay", isDirectory: true),
            transport: transport,
            onSaveChanged: { saveChangedCount += 1 }
        )
        store.autoSyncDebounceSeconds = 0.05
        store.gameExitSyncDelaySeconds = 0.05
        store.autoSyncContextProvider = { requestedTID in
            SwitchAutoSyncContext(
                titleID: requestedTID,
                localSave: localSave,
                cloudFolder: cloudFolder,
                slot: 1,
                includeDevice: true,
                isMacGameRunning: { false }
            )
        }
        XCTAssertTrue(store.addOrUpdateDevice(
            deviceID: devID,
            deviceName: "Switch Lite",
            model: "Switch Lite",
            linkKeyHex: LinkKey.generateRandom().hexString,
            host: "192.168.1.66"
        ))
        transport.statusByDevice[devID] = SaveStatusItem(
            titleID: tid, exists: true, busy: false,
            hash: "cccccccccccccccccccccccccccccccc", saved: 0, size: 4096, files: 4
        )

        func makeBeacon(running: String, gen: UInt64 = 1) -> DiscoveredSwitch {
            DiscoveredSwitch(
                deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
                host: "192.168.1.66", tcpPort: 45872, runningTitle: running, generation: gen, paused: false
            )
        }

        // 1. Game runs -> exits: debounces pullOnlyFromSwitch + resolution=nil relay and notifies refresh
        transport.relayOutcome = .pulledFromSwitchToCloud(hash: "cccccccccccccccccccccccccccccccc", files: 4)
        store.handleIncomingBeacon(makeBeacon(running: tid))
        XCTAssertTrue(transport.relayCalls.isEmpty)

        store.handleIncomingBeacon(makeBeacon(running: ""))
        try await Task.sleep(nanoseconds: 250_000_000)

        XCTAssertEqual(transport.relayCalls.count, 1)
        XCTAssertEqual(transport.relayCalls[0].titleID, tid)
        XCTAssertEqual(transport.relayCalls[0].policy, .bidirectional)
        XCTAssertNil(transport.relayCalls[0].resolution)
        XCTAssertEqual(saveChangedCount, 1)
        XCTAssertEqual(store.lastSyncMessageByTitle[tid]?.ok, true)

        // 2. Newer iCloud case: bidirectional check pushes latest iCloud to Switch without firing local onSaveChanged
        transport.relayOutcome = .pushedFromCloudToSwitch(hash: "dddddddddddddddddddddddddddddddd", generation: 2)
        store.handleIncomingBeacon(makeBeacon(running: tid))
        store.handleIncomingBeacon(makeBeacon(running: ""))
        try await Task.sleep(nanoseconds: 250_000_000)

        XCTAssertEqual(transport.relayCalls.count, 2)
        XCTAssertEqual(transport.relayCalls[1].policy, .bidirectional)
        XCTAssertEqual(saveChangedCount, 1)
        XCTAssertEqual(store.lastSyncMessageByTitle[tid]?.ok, true)

        // 3. Conflict case: returns conflict without firing onSaveChanged and emits conflict warning
        transport.relayOutcome = .conflict(cloudHash: "dddddddddddddddddddddddddddddddd", switchHash: "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee")
        store.handleIncomingBeacon(makeBeacon(running: tid))
        store.handleIncomingBeacon(makeBeacon(running: ""))
        try await Task.sleep(nanoseconds: 250_000_000)

        XCTAssertEqual(transport.relayCalls.count, 3)
        XCTAssertEqual(saveChangedCount, 1)
        XCTAssertEqual(store.lastSyncMessageByTitle[tid]?.ok, false)

        // 4. Relaunching inside debounce window cancels pending auto-sync
        store.autoSyncDebounceSeconds = 0.25
        store.gameExitSyncDelaySeconds = 0.25
        store.handleIncomingBeacon(makeBeacon(running: tid))
        store.handleIncomingBeacon(makeBeacon(running: ""))
        try await Task.sleep(nanoseconds: 50_000_000)
        store.handleIncomingBeacon(makeBeacon(running: tid))
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(transport.relayCalls.count, 3, "Re-launching the game during debounce must cancel pending auto-relay")

        // 5. Skip auto-relay on game exit when Switch is paused
        store.autoSyncDebounceSeconds = 0.05
        store.gameExitSyncDelaySeconds = 0.05
        store.handleIncomingBeacon(makeBeacon(running: tid))
        store.handleIncomingBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.1.66", tcpPort: 45872, runningTitle: "", generation: 9, paused: true
        ))
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(transport.relayCalls.count, 3, "Paused Switch must skip auto-relay")
    }

    /// Regression 4 (P0):
    /// 1) Refreshing while busy == true never clears cached hash/saved/files/bytes.
    /// 2) Auth errors (unauthorized) keep device online and surface errorMessage instead of marking offline.
    /// 3) Late concurrent refreshTitle results never overwrite newer ones.
    func testBusyRefreshPreservesCacheAuthErrorStaysOnlineAndRefreshGenerationPreventsStaleOverwrite() async throws {
        let transport = StoreFakeTransport()
        let regDir = root.appendingPathComponent("reg-busy-auth-race", isDirectory: true)
        let devID = "cccc000011112222"
        let tid = "01008CF01BAAC000"
        let savedDate = Date(timeIntervalSince1970: 1_760_000_000)
        let saveHash = "abcdef0123456789abcdef0123456789"
        let localSave = root.appendingPathComponent("busy-local/save", isDirectory: true)

        let store = SwitchSyncStore(
            localizer: Localizer(.zh),
            rootDirectory: regDir,
            transport: transport
        )
        XCTAssertTrue(store.addOrUpdateDevice(
            deviceID: devID,
            deviceName: "Switch OLED",
            model: "Switch OLED",
            linkKeyHex: LinkKey.generateRandom().hexString,
            host: "192.168.1.90"
        ))

        // Initial healthy refresh seeds valid cache
        transport.statusByDevice[devID] = SaveStatusItem(
            titleID: tid, exists: true, busy: false,
            hash: saveHash, saved: Int64(savedDate.timeIntervalSince1970), size: 8192, files: 5
        )
        await store.refreshTitle(tid, localSave: localSave, cloudFile: nil, includeDevice: true).value
        let healthy = try XCTUnwrap(store.statuses(for: tid).first)
        XCTAssertTrue(healthy.hasSwitchSave)
        XCTAssertEqual(healthy.consistency, .switchNewer)
        XCTAssertEqual(healthy.switchFiles, 5)

        // 1. Busy=true refresh (empty hash/files=0/size=0) keeps cached save info and never overwrites meta.json
        transport.statusByDevice[devID] = SaveStatusItem(
            titleID: tid, exists: false, busy: true, hash: "", saved: 0, size: 0, files: 0
        )
        await store.refreshTitle(tid, localSave: localSave, cloudFile: nil, includeDevice: true).value
        let busyRow = try XCTUnwrap(store.statuses(for: tid).first)
        XCTAssertTrue(busyRow.isOnline)
        XCTAssertTrue(busyRow.isGameBusy)
        XCTAssertTrue(busyRow.hasSwitchSave, "Busy query must preserve cached switch save presence")
        XCTAssertEqual(busyRow.switchHash, saveHash)
        XCTAssertEqual(busyRow.switchFiles, 5)
        XCTAssertEqual(busyRow.switchBytes, 8192)
        XCTAssertEqual(busyRow.switchSaved, savedDate)
        XCTAssertEqual(busyRow.consistency, .switchNewer)

        // 2. Auth error keeps device online and exposes errorMessage
        transport.errorByDevice[devID] = SwitchSyncError.unauthorized("HMAC failed")
        await store.refreshTitle(tid, localSave: localSave, cloudFile: nil, includeDevice: true).value
        let authErrRow = try XCTUnwrap(store.statuses(for: tid).first)
        XCTAssertTrue(authErrRow.isOnline, "Auth failure must not mark Switch offline")
        XCTAssertNotNil(authErrRow.errorMessage)
        XCTAssertEqual(authErrRow.switchHash, saveHash)
        transport.errorByDevice.removeValue(forKey: devID)

        // 3. Slow offline refresh returning after fast online refresh must not overwrite it
        transport.statusByDevice.removeValue(forKey: devID)
        transport.queryDelayByDevice[devID] = 0.25
        let slowStaleTask = store.refreshTitle(tid, localSave: localSave, cloudFile: nil, includeDevice: true)

        try await Task.sleep(nanoseconds: 30_000_000)
        transport.queryDelayByDevice[devID] = 0
        transport.statusByDevice[devID] = SaveStatusItem(
            titleID: tid, exists: true, busy: false,
            hash: saveHash, saved: Int64(savedDate.timeIntervalSince1970), size: 8192, files: 5
        )
        let fastFreshTask = store.refreshTitle(tid, localSave: localSave, cloudFile: nil, includeDevice: true)
        await fastFreshTask.value
        await slowStaleTask.value

        let finalRow = try XCTUnwrap(store.statuses(for: tid).first)
        XCTAssertTrue(finalRow.isOnline, "Stale slower refresh must not overwrite newer online status")
        XCTAssertNotNil(store.onlineByID[devID])
    }

    /// Combined regression (CR-17 + CR-18 + CR-19):
    /// 1) Blocked old refreshTitle finishing after pullToMac writes baseline B keeps baseline B on disk.
    /// 2) Empty discoverNow result does not erase a passive beacon received mid-scan.
    /// 3) Game A -> Game B -> Idle triggers auto-relay for both A and B.
    /// 4) Known-IP query propagates `paused == true` to rows and onlineByID.
    func testRefreshBarrierPreservesDiskBaselineActiveScanKeepsBeaconABIdleTriggersBothAndPausedFlows() async throws {
        let fm = FileManager.default
        let transport = StoreFakeTransport()
        let regDir = root.appendingPathComponent("reg-blindspot4", isDirectory: true)
        let devID = "dddd111122223333"
        let tidA = "01008CF01BAAC000"
        let tidB = "0100999900000001"

        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let store = SwitchSyncStore(
            localizer: Localizer(.en),
            rootDirectory: regDir,
            transport: transport,
            now: { clock }
        )
        store.autoSyncDebounceSeconds = 0.05
        store.gameExitSyncDelaySeconds = 0.05
        XCTAssertTrue(store.addOrUpdateDevice(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.77"
        ))

        // Prepare mock Switch save for pullToMac writing baseline B
        let srcSave = root.appendingPathComponent("bs4-remote/save", isDirectory: true)
        try fm.createDirectory(at: srcSave, withIntermediateDirectories: true)
        try Data("new-baseline-B".utf8).write(to: srcSave.appendingPathComponent("slot.sav"))
        let bundleB = root.appendingPathComponent("bs4-b.dmsync")
        let packedB = try XCTUnwrap(DMSyncArchive.packSave(save: srcSave, titleID: tidA, device: "Switch Lite", to: bundleB))
        let hashB = try XCTUnwrap(packedB.snapshot.hash)
        transport.pullArchiveURL = bundleB

        // Seed old baseline A on disk
        let scopeA = SwitchSyncScope(deviceID: devID, titleID: tidA, slot: 1, includeDevice: true, cloudFileURL: nil)
        let reg = try SwitchDeviceRegistry(rootDirectory: regDir)
        let hashA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        try reg.saveRelayMetadata(RelayTitleMetadata(
            deviceID: devID, titleID: tidA, scopeKey: scopeA.scopeKey,
            lastSyncedHash: hashA, lastLocalSyncedHash: hashA, lastSwitchHash: hashA
        ), scope: scopeA)

        // 1. CR-17: With device online (CODE-09), block old refresh seeing hash A
        store.handleIncomingBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.1.77", tcpPort: 45872, runningTitle: "", generation: 1, paused: false, discoveredAt: clock
        ), at: clock)
        let localSaveA = root.appendingPathComponent("bs4-local-a/save", isDirectory: true)
        // R2-04: Complete one fresh refresh first so authorization is valid, then trigger stale query A
        transport.statusByDevice[devID] = SaveStatusItem(
            titleID: tidA, exists: true, busy: false, hash: hashB, saved: 1_760_000_000, size: 200, files: 1
        )
        await store.refreshTitle(tidA, localSave: localSaveA, cloudFile: nil, slot: 1, includeDevice: true).value

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        transport.statusByDevice[devID] = SaveStatusItem(
            titleID: tidA, exists: true, busy: false, hash: hashA, saved: 1_750_000_000, size: 100, files: 1
        )
        transport.queryBarrierByDevice[devID] = (entered, release)

        let staleRefresh = store.refreshTitle(tidA, localSave: localSaveA, cloudFile: nil, slot: 1, includeDevice: true)
        let enteredResult = await Task.detached { entered.wait(timeout: .now() + 2.0) }.value
        XCTAssertEqual(enteredResult, .success)

        // Concurrently run pullToMac writing new baseline B while old refresh is blocked
        transport.statusByDevice[devID] = SaveStatusItem(
            titleID: tidA, exists: true, busy: false, hash: hashB, saved: 1_760_000_000, size: 200, files: 1
        )
        let pullAuth = SwitchManualWriteAuthorization(
            direction: .switchToLocal,
            deviceID: devID,
            titleID: tidA,
            slot: 1,
            includeDevice: true,
            localSavePath: localSaveA.path,
            cloudFilePath: nil,
            configGeneration: store.configGeneration,
            expectedSwitchState: .present(hash: hashB),
            expectedLocalState: .absent
        )
        await store.pullToMac(
            deviceID: devID, titleID: tidA, localSave: localSaveA, cloudFile: nil, slot: 1,
            includeDevice: true, authorization: pullAuth, isMacGameRunning: { false }
        ).value

        // Release old refresh and verify disk meta.json baseline stays B after trailing refresh
        release.signal()
        await staleRefresh.value
        try await Task.sleep(nanoseconds: 100_000_000)

        let diskMeta = try XCTUnwrap(reg.loadRelayMetadata(scope: scopeA))
        XCTAssertEqual(diskMeta.lastLocalSyncedHash, hashB, "Stale refresh must never overwrite newer disk baseline")
        XCTAssertEqual(diskMeta.lastSyncedHash, hashA, "Direct pull must preserve iCloud relay baseline")

        // 2. CR-18: Passive beacon (running A) received during discoverNow survives an empty probe reply
        transport.found = []
        let scanHookDone = DispatchSemaphore(value: 0)
        transport.discoverHook = {
            Task { @MainActor in
                clock = clock.addingTimeInterval(0.2)
                store.handleIncomingBeacon(DiscoveredSwitch(
                    deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
                    host: "192.168.1.77", tcpPort: 45872, runningTitle: tidA, generation: 10, paused: false
                ), at: clock)
                scanHookDone.signal()
            }
            _ = scanHookDone.wait(timeout: .now() + 2.0)
        }
        await store.discoverNow(timeout: 0.1).value
        XCTAssertEqual(store.onlineByID[devID]?.runningTitle, tidA, "Active scan returning empty must not wipe newer passive beacon")

        // 3. CR-18: A -> B -> idle triggers auto-relay for both A and B
        let cloudFolder = root.appendingPathComponent("bs4-cloud", isDirectory: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
        store.autoSyncContextProvider = { tid in
            SwitchAutoSyncContext(
                titleID: tid,
                localSave: self.root.appendingPathComponent("bs4-\(tid)/save", isDirectory: true),
                cloudFolder: cloudFolder,
                slot: 1,
                includeDevice: true,
                isMacGameRunning: { false }
            )
        }
        // A -> B (keep A pending while running B)
        clock = clock.addingTimeInterval(1.0)
        store.handleIncomingBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.1.77", tcpPort: 45872, runningTitle: tidB, generation: 11, paused: false
        ), at: clock)
        // B -> idle (both A and B schedule auto-relay)
        clock = clock.addingTimeInterval(1.0)
        store.handleIncomingBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.1.77", tcpPort: 45872, runningTitle: "", generation: 12, paused: false
        ), at: clock)
        try await Task.sleep(nanoseconds: 250_000_000)
        let syncedTitles = Set(transport.relayCalls.map(\.titleID))
        XCTAssertTrue(syncedTitles.contains(tidA), "Game A must not be dropped on A -> B -> idle transition")
        XCTAssertTrue(syncedTitles.contains(tidB), "Game B must trigger auto-relay on exit to idle")

        // 4. CR-19: QUERY propagates paused == true to rows and onlineByID
        transport.pausedByDevice[devID] = true
        await store.refreshTitle(tidA, localSave: localSaveA, cloudFile: nil, slot: 1, includeDevice: true).value
        XCTAssertEqual(store.statuses(for: tidA).first?.isPaused, true)
        XCTAssertEqual(store.onlineByID[devID]?.paused, true)
        transport.pausedByDevice[devID] = false

        // 5. CR-18: Older discoveredAt active reply arriving after newer passive beacon never overwrites it
        let olderActiveReplyTime = clock
        clock = clock.addingTimeInterval(2.0)
        let fresherBeaconTime = clock
        store.handleIncomingBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.1.77", tcpPort: 45872, runningTitle: tidA, generation: 99, paused: false,
            discoveredAt: fresherBeaconTime
        ), at: fresherBeaconTime)
        transport.discoverHook = nil
        transport.found = [DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.1.77", tcpPort: 45872, runningTitle: "", generation: 50, paused: false,
            discoveredAt: olderActiveReplyTime
        )]
        await store.discoverNow(timeout: 0.1).value
        XCTAssertEqual(store.onlineByID[devID]?.generation, 99, "Older active discovery reply must not overwrite newer passive beacon")
        XCTAssertEqual(store.onlineByID[devID]?.runningTitle, tidA)

        // 6. EXT-01: A has timestamp -> B changes hash with saved == 0; B never inherits A's old date
        let hashTimedA = "11111111111111111111111111111111"
        let hashUntimedB = "22222222222222222222222222222222"
        transport.statusByDevice[devID] = SaveStatusItem(
            titleID: tidA, exists: true, busy: false, hash: hashTimedA, saved: 1_765_000_000, size: 120, files: 1
        )
        await store.refreshTitle(tidA, localSave: localSaveA, cloudFile: nil, slot: 1, includeDevice: true).value
        XCTAssertEqual(store.statuses(for: tidA).first?.switchSaved, Date(timeIntervalSince1970: 1_765_000_000))
        transport.statusByDevice[devID] = SaveStatusItem(
            titleID: tidA, exists: true, busy: false, hash: hashUntimedB, saved: 0, size: 130, files: 1
        )
        await store.refreshTitle(tidA, localSave: localSaveA, cloudFile: nil, slot: 1, includeDevice: true).value
        XCTAssertNil(store.statuses(for: tidA).first?.switchSaved, "New save B without timestamp must not inherit old save A date")
        XCTAssertNil(reg.loadRelayMetadata(scope: scopeA)?.switchSaved)

        // 7. CR-24: Auth failures distinguish three reasons and mark rows authFailed=true, isFromOfflineCache=true
        let errMismatch = SwitchSyncStore.formatError(SwitchSyncError.unauthorized("Connected Switch device_id mismatch."), localizer: Localizer(.en))
        let errMissing = SwitchSyncStore.formatError(SwitchSyncError.unauthorized("Switch link.key is not configured."), localizer: Localizer(.en))
        let errBadKey = SwitchSyncStore.formatError(SwitchSyncError.unauthorized("HMAC authentication failed."), localizer: Localizer(.en))
        XCTAssertNotEqual(errMismatch, errMissing)
        XCTAssertNotEqual(errMismatch, errBadKey)
        XCTAssertNotEqual(errMissing, errBadKey)

        transport.errorByDevice[devID] = SwitchSyncError.unauthorized("HMAC authentication failed.")
        await store.refreshTitle(tidA, localSave: localSaveA, cloudFile: nil, slot: 1, includeDevice: true).value
        let authRow = try XCTUnwrap(store.statuses(for: tidA).first)
        XCTAssertTrue(authRow.authFailed)
        XCTAssertTrue(authRow.isFromOfflineCache)
        XCTAssertEqual(authRow.errorMessage, errBadKey)
        XCTAssertEqual(store.authFailureMessageByID[devID], errBadKey)
        transport.errorByDevice.removeValue(forKey: devID)

        // CR-24: Successful refreshTitle clears stale authFailureMessageByID immediately
        await store.refreshTitle(tidA, localSave: localSaveA, cloudFile: nil, slot: 1, includeDevice: true).value
        XCTAssertNil(store.authFailureMessageByID[devID], "Successful normal refresh must clear stale settings auth error")
        XCTAssertEqual(store.statuses(for: tidA).first?.authFailed, false)

        // 8. CR-18: Busy local op spanning debounce expiration resumes auto-relay via flushPendingAutoRelayIfIdle
        let relayCountBeforeBusy = transport.relayCalls.count
        store.autoSyncDebounceSeconds = 0.03
        store.gameExitSyncDelaySeconds = 0.03
        let pullGateIn = DispatchSemaphore(value: 0)
        let pullGateOut = DispatchSemaphore(value: 0)
        let busyStoreTransport = StoreFakeTransport()
        busyStoreTransport.statusByDevice[devID] = SaveStatusItem(
            titleID: tidA, exists: true, busy: false, hash: hashB, saved: 1_765_000_000, size: 120, files: 1
        )
        busyStoreTransport.pullArchiveURL = bundleB
        let busyStore = SwitchSyncStore(
            localizer: Localizer(.en),
            rootDirectory: root.appendingPathComponent("reg-cr18-busy", isDirectory: true),
            transport: busyStoreTransport,
            now: { clock }
        )
        busyStore.autoSyncDebounceSeconds = 0.03
        busyStore.gameExitSyncDelaySeconds = 0.03
        XCTAssertTrue(busyStore.addOrUpdateDevice(
            deviceID: devID, deviceName: "Switch Busy", model: "Switch Lite",
            linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.77"
        ))
        busyStore.autoSyncContextProvider = { tid in
            SwitchAutoSyncContext(
                titleID: tid,
                localSave: self.root.appendingPathComponent("cr18-busy-\(tid)/save", isDirectory: true),
                cloudFolder: cloudFolder,
                slot: 1,
                includeDevice: true,
                isMacGameRunning: { false }
            )
        }
        // Go online running tidA -> exit to trigger debounce while keeping tidA busy across expiration
        busyStore.handleIncomingBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Busy", model: "Switch Lite",
            host: "192.168.1.77", tcpPort: 45872, runningTitle: tidA, generation: 1, paused: false, discoveredAt: clock
        ), at: clock)
        busyStore.busyKeys.insert("\(devID):\(tidA)")
        clock = clock.addingTimeInterval(1.0)
        busyStore.handleIncomingBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Busy", model: "Switch Lite",
            host: "192.168.1.77", tcpPort: 45872, runningTitle: "", generation: 2, paused: false, discoveredAt: clock
        ), at: clock)
        // Wait for debounce while busyKeys is held (intent retained)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(busyStoreTransport.relayCalls.count, 0)
        // Release busyKeys and call flushPendingAutoRelayIfIdle -> reschedules and finishes auto-relay
        busyStore.busyKeys.remove("\(devID):\(tidA)")
        busyStore.flushPendingAutoRelayIfIdle(deviceID: devID)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(busyStoreTransport.relayCalls.contains(where: { $0.titleID == tidA }), "Pending auto-relay deferred during local busy must run once busy clears")
        _ = (relayCountBeforeBusy, pullGateIn, pullGateOut)

        // 9. CR-28: Read-only key sync preserves non-default port/model, second device, and never resurrects deleted device
        let cr28RegDir = root.appendingPathComponent("reg-cr28", isDirectory: true)
        let cr28Reg = try SwitchDeviceRegistry(rootDirectory: cr28RegDir)
        let dev1 = "1111222233334444"
        let dev2 = "5555666677778888"
        let oldKey1 = LinkKey.generateRandom().hexString
        let newKey1 = LinkKey.generateRandom().hexString
        let key2 = LinkKey.generateRandom().hexString
        try cr28Reg.upsertDevice(SwitchDeviceRecord(
            deviceID: dev1, deviceName: "My OLED", model: "Switch OLED",
            linkKeyHex: oldKey1, lastHost: "192.168.1.88", lastPort: 49999,
            preferredUserUID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        ))
        try cr28Reg.upsertDevice(SwitchDeviceRecord(
            deviceID: dev2, deviceName: "My Lite", model: "Switch Lite",
            linkKeyHex: key2, lastHost: "192.168.1.99", lastPort: 48888
        ))

        final class SyncKeyMTPStub: SwitchMTPTransport, @unchecked Sendable {
            let id: String
            let key: String
            var onBeforeReadKey: (@Sendable () -> Void)?
            init(id: String, key: String) { self.id = id; self.key = key }
            func connect() throws {}
            func disconnect() {}
            func fileExists(remotePath: String) throws -> Bool {
                remotePath == SwitchDeployer.configRemoteDeviceID || remotePath == SwitchDeployer.configRemoteKey
            }
            func makeDirectory(remotePath: String) throws {}
            func uploadFile(localURL: URL, remotePath: String) throws {}
            func readRemoteFileData(remotePath: String, maxBytes: UInt64) throws -> Data? {
                if remotePath == SwitchDeployer.configRemoteDeviceID { return Data((id + "\n").utf8) }
                if remotePath == SwitchDeployer.configRemoteKey {
                    onBeforeReadKey?()
                    return Data((key + "\n").utf8)
                }
                return nil
            }
        }

        let stub1 = SyncKeyMTPStub(id: dev1, key: newKey1)
        let cr28Store = SwitchSyncStore(
            localizer: Localizer(.en),
            rootDirectory: cr28RegDir,
            transport: transport,
            mtpTransportFactory: { stub1 },
            now: { clock }
        )
        await cr28Store.syncLinkKeyFromSwitchViaMTP(deviceID: dev1).value
        let updated1 = try XCTUnwrap(cr28Reg.device(id: dev1))
        XCTAssertEqual(updated1.linkKeyHex, newKey1)
        XCTAssertEqual(updated1.model, "Switch OLED", "Model must be preserved during key sync")
        XCTAssertEqual(updated1.lastPort, 49999, "Custom port must be preserved during key sync")
        XCTAssertEqual(updated1.lastHost, "192.168.1.88")
        XCTAssertEqual(updated1.preferredUserUID, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        // Second device stays unchanged
        let untouched2 = try XCTUnwrap(cr28Reg.device(id: dev2))
        XCTAssertEqual(untouched2.linkKeyHex, key2)
        XCTAssertEqual(untouched2.lastPort, 48888)

        // Concurrent delete of dev1 during key sync fails without resurrecting dev1
        let stubRace = SyncKeyMTPStub(id: dev1, key: oldKey1)
        stubRace.onBeforeReadKey = {
            try? cr28Reg.removeDevice(id: dev1, purgeRelayData: false)
        }
        let cr28RaceStore = SwitchSyncStore(
            localizer: Localizer(.en),
            rootDirectory: cr28RegDir,
            transport: transport,
            mtpTransportFactory: { stubRace },
            now: { clock }
        )
        await cr28RaceStore.syncLinkKeyFromSwitchViaMTP(deviceID: dev1).value
        XCTAssertEqual(cr28RaceStore.lastDeployMessage?.ok, false)
        XCTAssertNil(cr28Reg.device(id: dev1), "Deleted device must never be resurrected by concurrent key sync")
        XCTAssertEqual(cr28Reg.device(id: dev2)?.linkKeyHex, key2)

        // 6. CR-06b (P2): Cloud archive with guest-name (raw B != canonical C) with Switch/baseline at C displays synced and preserves raw B
        let cr06bRegDir = root.appendingPathComponent("reg-cr06b-mac", isDirectory: true)
        let cr06bReg = try SwitchDeviceRegistry(rootDirectory: cr06bRegDir)
        let cr06bDevID = "9999888877776666"
        let cr06bUID = "0123456789abcdef0123456789abcdef"
        try cr06bReg.upsertDevice(SwitchDeviceRecord(
            deviceID: cr06bDevID, deviceName: "OLED Guest", model: "Switch OLED",
            linkKeyHex: LinkKey.generateRandom().hexString, lastHost: "192.168.1.77",
            preferredUserUID: cr06bUID
        ))
        let guestCloudFolder = root.appendingPathComponent("cloud-cr06b-mac", isDirectory: true)
        let guestTid = "01008CF01BAAC777"
        let guestCloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: guestCloudFolder, titleID: guestTid, slot: 1)
        let guestSrc = root.appendingPathComponent("src-cr06b-mac", isDirectory: true)
        let aliasSub = guestSrc.appendingPathComponent("alias_dir", isDirectory: true)
        try FileManager.default.createDirectory(at: aliasSub, withIntermediateDirectories: true)
        try Data("guest-mac-payload".utf8).write(to: aliasSub.appendingPathComponent("slot.sav"))
        let gBytes = Array("RealGuestDir".utf8)
        XCTAssertEqual(setxattr(aliasSub.path, "org.d2rmobile.guest-name", gBytes, gBytes.count, 0, XATTR_NOFOLLOW), 0)
        _ = try XCTUnwrap(DMSyncArchive.writeAtomically(save: guestSrc, titleID: guestTid, device: "Mac", to: guestCloudFile, includeDevice: false))
        let parsedGuest = try XCTUnwrap(DMSyncArchive.readArchive(at: guestCloudFile, into: nil))
        let rawB = try XCTUnwrap(parsedGuest.snapshot.hash)
        let canonC = try XCTUnwrap(parsedGuest.canonicalNativeHash)
        XCTAssertNotEqual(rawB, canonC)

        let guestScope = SwitchSyncScope(
            deviceID: cr06bDevID, titleID: guestTid, userUID: cr06bUID,
            slot: 1, includeDevice: false, cloudFileURL: guestCloudFile
        )
        try cr06bReg.saveRelayMetadata(RelayTitleMetadata(
            deviceID: cr06bDevID, titleID: guestTid, scopeKey: guestScope.scopeKey,
            lastSyncedHash: canonC, lastSwitchHash: canonC, lastCloudHash: rawB
        ), scope: guestScope)

        let cr06bTransport = StoreFakeTransport()
        cr06bTransport.statusByDevice[cr06bDevID] = SaveStatusItem(
            titleID: guestTid, exists: true, busy: false, hash: canonC,
            saved: 1_800_000_000, size: 17, files: 1
        )
        let cr06bStore = SwitchSyncStore(
            localizer: Localizer(.en),
            rootDirectory: cr06bRegDir,
            transport: cr06bTransport,
            now: { clock }
        )
        let dummyLocal = root.appendingPathComponent("dummy-cr06b-local/save", isDirectory: true)
        await cr06bStore.refreshTitle(guestTid, localSave: dummyLocal, cloudFile: guestCloudFile, includeDevice: false).value
        let guestRow = try XCTUnwrap(cr06bStore.statuses(for: guestTid).first)
        XCTAssertEqual(guestRow.consistency, .synced, "Guest archive with canonical C == Switch C == base C must show synced, not localNewer")
        XCTAssertEqual(guestRow.cloudHash, rawB, "Raw cloud hash B must be preserved for confirmation/CAS")
    }

    /// Regression: Mac automatic bidirectional relay (trigger 1: iCloud changes & local callback; trigger 2: Switch wake push & busy deferral; FD cleanup).
    func testCloudDirectoryWatcherAndSwitchWakeAutoPushRespectRunningBusyConflictsAndCleanupFDs() async throws {
        let fm = FileManager.default
        let transport = StoreFakeTransport()
        let devID = "dddd111122223333"
        let tid = "01008CF01BAAC888"
        let localSave = root.appendingPathComponent("auto-push-local/save", isDirectory: true)
        let cloudFolder = root.appendingPathComponent("auto-push-cloud", isDirectory: true)
        let cloudGameDir = cloudFolder.appendingPathComponent(tid, isDirectory: true)
        try fm.createDirectory(at: localSave, withIntermediateDirectories: true)
        try fm.createDirectory(at: cloudGameDir, withIntermediateDirectories: true)

        var macRunning = false
        let store = SwitchSyncStore(
            localizer: Localizer(.zh),
            rootDirectory: root.appendingPathComponent("reg-cloud-watch", isDirectory: true),
            transport: transport
        )
        store.cloudChangeDebounceSeconds = 0.04
        store.wakeSyncDebounceSeconds = 0.04
        store.autoSyncDebounceSeconds = 0.04
        store.gameExitSyncDelaySeconds = 0.04
        XCTAssertTrue(store.addOrUpdateDevice(
            deviceID: devID, deviceName: "Switch OLED", model: "Switch OLED",
            linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.81"
        ))
        let makeCtx: @MainActor () -> SwitchAutoSyncContext = {
            SwitchAutoSyncContext(
                titleID: tid,
                localSave: localSave,
                cloudFolder: cloudFolder,
                slot: 1,
                includeDevice: true,
                isMacGameRunning: { macRunning }
            )
        }
        store.autoSyncContextProvider = { req in req.uppercased() == tid ? makeCtx() : nil }
        store.cloudEnabledContextsProvider = { [makeCtx()] }

        // Create cloud directory watch and verify FD count > 0 (CODE-11: synchronous test hook avoids async queue race)
        store.reconfigureCloudWatchers(synchronousForTesting: true)
        XCTAssertGreaterThan(store.activeCloudWatchedDirectoryCount, 0)
        XCTAssertGreaterThan(store.activeCloudWatcherOpenFDCount, 0)

        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: tid, slot: 1)
        func writeValidCloudArchive(tag: String) throws {
            let stageDir = root.appendingPathComponent("cloud-pack-\(tag)/save", isDirectory: true)
            try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
            try Data(tag.utf8).write(to: stageDir.appendingPathComponent("slot.sav"))
            let packed = DMSyncArchive.packSave(save: stageDir, titleID: tid, device: "MacTest", to: cloudFile, includeDevice: false)
            XCTAssertNotNil(packed)
        }
        try writeValidCloudArchive(tag: "cloud-v1")
        // Watch the new cloudFile vnode and let the initial write debounce settle while offline
        store.reconfigureCloudWatchers(synchronousForTesting: true)
        try await Task.sleep(nanoseconds: 120_000_000)

        // Trigger 2: Switch offline -> online (idle) debounces safe bidirectional check and pushes single-side changes
        transport.statusByDevice[devID] = SaveStatusItem(
            titleID: tid, exists: true, busy: false, hash: "11111111111111111111111111111111", saved: 0, size: 10, files: 1
        )
        transport.relayHook = { _, _, _ in
            guard let hash = DMSyncArchive.readArchive(at: cloudFile, into: nil)?.snapshot.hash else { return nil }
            return .pushedFromCloudToSwitch(hash: hash, generation: 2, frozenCloudHash: hash)
        }
        store.handleIncomingBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch OLED", model: "Switch OLED",
            host: "192.168.1.81", tcpPort: 45872, runningTitle: "", generation: 1, paused: false
        ))
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(transport.relayCalls.count, 1)
        XCTAssertEqual(transport.relayCalls[0].policy, .bidirectional)
        XCTAssertNil(transport.relayCalls[0].resolution)
        XCTAssertEqual(store.lastSyncMessageByTitle[tid]?.ok, true)

        // Trigger 1: Real DispatchSource cloud watch skips while Mac game is running
        macRunning = true
        try writeValidCloudArchive(tag: "cloud-v2-while-running")
        try await Task.sleep(nanoseconds: 180_000_000)
        await store.notifyCloudOrLocalSaveChanged(titleID: tid).value
        XCTAssertEqual(transport.relayCalls.count, 1, "Cloud change must skip auto push while Mac game is running")

        // After Mac game exits, notifyCloudOrLocalSaveChanged pushes via pushOnlyToSwitch
        macRunning = false
        await store.notifyCloudOrLocalSaveChanged(titleID: tid).value
        XCTAssertEqual(transport.relayCalls.count, 2)
        XCTAssertEqual(transport.relayCalls[1].policy, .pushOnlyToSwitch)

        // Trigger 1 (real kernel event): rewriting cloudFile directly triggers conflict warning without overwriting
        transport.relayHook = nil
        transport.relayOutcome = .conflict(cloudHash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", switchHash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
        try writeValidCloudArchive(tag: "cloud-v3-conflict")
        try await Task.sleep(nanoseconds: 280_000_000)
        let countAfterConflict = transport.relayCalls.count
        XCTAssertGreaterThanOrEqual(countAfterConflict, 3, "DispatchSource cloud watcher should detect file change automatically")
        XCTAssertEqual(store.lastSyncMessageByTitle[tid]?.ok, false)

        // Switch going offline and coming back with a running game defers push until idle
        store.markDeviceOffline(deviceID: devID)
        let latest = try XCTUnwrap(DMSyncArchive.readArchive(at: cloudFile, into: nil)?.snapshot.hash)
        transport.relayOutcome = .pushedFromCloudToSwitch(hash: latest, generation: 3, frozenCloudHash: latest)
        store.handleIncomingBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch OLED", model: "Switch OLED",
            host: "192.168.1.81", tcpPort: 45872, runningTitle: tid, generation: 2, paused: false
        ))
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(transport.relayCalls.count, countAfterConflict, "Busy Switch on wake must defer auto push until idle")

        store.handleIncomingBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch OLED", model: "Switch OLED",
            host: "192.168.1.81", tcpPort: 45872, runningTitle: "", generation: 3, paused: false
        ))
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertTrue(transport.relayCalls.contains(where: { $0.titleID == tid && $0.policy == .pushOnlyToSwitch }))
        XCTAssertGreaterThan(transport.relayCalls.count, countAfterConflict)
        XCTAssertEqual(transport.relayCalls[countAfterConflict...].first?.titleID, tid)

        // Stopping watcher frees all directory watch FDs (zero leaks)
        store.stopLiveMonitoring()
        XCTAssertEqual(store.activeCloudWatchedDirectoryCount, 0)
    }

    func testBusyWakeDoesNotQueueLibraryAndIdenticalHeartbeatsDoNotPublish() async throws {
        let transport = StoreFakeTransport()
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: root, transport: transport)
        defer { store.stopLiveMonitoring() }
        let device = "1122334455667788", played = "0100000000010000", other = "0100000000020000"
        let cloud = root.appendingPathComponent("cloud")
        let archive = SwitchDeviceRegistry.cloudArchiveURL(in: cloud, titleID: other)
        try FileManager.default.createDirectory(at: archive.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: archive)
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: device, deviceName: "Mine", model: "Switch",
                                              linkKeyHex: LinkKey.generateRandom().hexString, host: "172.20.10.6"))
        store.autoSyncDebounceSeconds = 0
        store.gameExitSyncDelaySeconds = 0
        let local = root!
        store.autoSyncContextProvider = { title in
            SwitchAutoSyncContext(titleID: title, localSave: local.appendingPathComponent(title + "/save"),
                                  cloudFolder: cloud, slot: 1, includeDevice: true, isMacGameRunning: { false })
        }
        store.cloudEnabledContextsProvider = { [weak store] in
            [played, other].compactMap { store?.autoSyncContextProvider?($0) }
        }
        var item = DiscoveredSwitch(deviceID: device, deviceName: "Switch", model: "Switch", host: "172.20.10.6",
                                    tcpPort: 45872, runningTitle: played, generation: 1, paused: false)
        store.handleIncomingBeacon(item)
        var changes = 0
        let observation = store.objectWillChange.sink { changes += 1 }
        for _ in 0..<30 { store.handleIncomingBeacon(item) }
        observation.cancel()
        XCTAssertEqual(changes, 0)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertNil(store.pendingAutoRelayIntentsByDevice[device]?[other])
        item.runningTitle = ""
        item.generation = 2
        item.host = "192.168.1.8"
        store.handleIncomingBeacon(item)
        for task in store.pendingAutoSyncTasks.values { await task.value }
        XCTAssertEqual(transport.relayCalls.map(\.titleID), [played])
        store.wakeSyncDebounceSeconds = 0
        item.generation = 3
        store.handleIncomingBeacon(item)
        await store.pendingWakeSyncTasks[device]?.value
        XCTAssertEqual(transport.relayCalls.map(\.titleID), [played, other])
    }

    func testLateQueryCannotDisconnectDeviceOnNewWiFi() async throws {
        let transport = StoreFakeTransport()
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: root, transport: transport)
        defer { store.stopLiveMonitoring() }
        let id = "abcdef123456abcd"
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: id, deviceName: "Mine", model: "Switch",
                                              linkKeyHex: LinkKey.generateRandom().hexString, host: "172.20.10.6"))
        var item = DiscoveredSwitch(deviceID: id, deviceName: "Switch", model: "Switch", host: "172.20.10.6",
                                    tcpPort: 45872, runningTitle: "", generation: 1, paused: false)
        store.handleIncomingBeacon(item)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        transport.queryBarrierByDevice[id] = (entered, release)
        let query = store.refreshTitle("0100000000010000", localSave: root.appendingPathComponent("save"),
                                       cloudFile: nil, includeDevice: true)
        let started = await Task.detached { entered.wait(timeout: .now() + 2) }.value
        XCTAssertEqual(started, .success)
        item.host = "192.168.1.88"
        item.tcpPort = 45874
        store.handleIncomingBeacon(item)
        release.signal()
        await query.value
        XCTAssertEqual(store.onlineByID[id]?.host, item.host)
        XCTAssertEqual(store.onlineByID[id]?.tcpPort, item.tcpPort)
    }

    func testMultiDeviceRefreshKeepsHealthyDeviceResultWhenOtherDeviceChangesMidFlight() async throws {
        let transport = StoreFakeTransport()
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: root, transport: transport)
        defer { store.stopLiveMonitoring() }
        let devA = "aaaa000000000001"
        let devB = "bbbb000000000002"
        let tid = "0100000000010000"
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: devA, deviceName: "Switch A", model: "Switch OLED",
                                              linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.10"))
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: devB, deviceName: "Switch B", model: "Switch Lite",
                                              linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.11"))
        let itemA = DiscoveredSwitch(deviceID: devA, deviceName: "Switch A", model: "Switch OLED", host: "192.168.1.10",
                                     tcpPort: 45872, runningTitle: "", generation: 1, paused: false)
        var itemB = DiscoveredSwitch(deviceID: devB, deviceName: "Switch B", model: "Switch Lite", host: "172.20.10.6",
                                     tcpPort: 45872, runningTitle: "", generation: 1, paused: false)
        store.handleIncomingBeacon(itemA)
        store.handleIncomingBeacon(itemB)
        transport.statusByDevice[devA] = SaveStatusItem(
            titleID: tid, exists: true, busy: false, hash: "11112222333344445555666677778888",
            saved: 1_760_000_000, size: 128, files: 1
        )
        transport.statusByDevice[devB] = SaveStatusItem(
            titleID: tid, exists: true, busy: false, hash: "99998888777766665555444433332222",
            saved: 1_760_000_000, size: 128, files: 1
        )
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        transport.queryBarrierByDevice[devA] = (entered, release)
        let query = store.refreshTitle(tid, localSave: root.appendingPathComponent("save"),
                                       cloudFile: nil, includeDevice: true)
        let started = await Task.detached { entered.wait(timeout: .now() + 2) }.value
        XCTAssertEqual(started, .success)
        itemB.host = "192.168.1.88"
        itemB.tcpPort = 45874
        store.handleIncomingBeacon(itemB)
        release.signal()
        await query.value

        let rowA = try XCTUnwrap(store.statuses(for: tid).first(where: { $0.deviceID == devA }))
        XCTAssertTrue(rowA.isOnline)
        XCTAssertTrue(rowA.isFreshQuery, "Device B changing mid-flight must not discard Device A's fresh query")
        XCTAssertEqual(rowA.switchHash, "11112222333344445555666677778888")
        XCTAssertEqual(store.onlineByID[devB]?.host, "192.168.1.88")
        XCTAssertEqual(store.onlineByID[devB]?.tcpPort, 45874)
    }

    func testCloudWatcherDetectsNewGameSubdirInFallbackModeAndNormalizesManifestPath() async throws {
        let fm = FileManager.default
        let cloud = root.appendingPathComponent("cloud", isDirectory: true)
        let existingDir = cloud.appendingPathComponent("0100000000010000", isDirectory: true)
        let newDir = cloud.appendingPathComponent("0100000000020000", isDirectory: true)
        let newArchive = newDir.appendingPathComponent("save.dmsync")
        try fm.createDirectory(at: existingDir, withIntermediateDirectories: true)

        let watcher = CloudDirectoryWatcher(maxWatchedFDs: 1, fallbackScanInterval: 0.03)
        defer { watcher.stop() }
        let hitNew = XCTestExpectation(description: "fallback detects newly created game dir")
        let lock = NSLock()
        var fulfilled = false
        let nonStandardCloud = cloud.appendingPathComponent(".").path
        watcher.updateWatchedPaths(
            [nonStandardCloud, existingDir.path, newDir.path, newArchive.path],
            prioritizedPaths: [nonStandardCloud],
            synchronousForTesting: true
        ) { change in
            let stdNewDir = newDir.standardizedFileURL.path
            let stdNewFile = newArchive.standardizedFileURL.path
            if change.paths.contains(stdNewDir) || change.paths.contains(stdNewFile) {
                lock.lock()
                let shouldFulfill = !fulfilled
                fulfilled = true
                lock.unlock()
                if shouldFulfill { hitNew.fulfill() }
            }
        }
        try fm.createDirectory(at: newDir, withIntermediateDirectories: true)
        try Data("save".utf8).write(to: newArchive)
        await fulfillment(of: [hitNew], timeout: 2.0)
    }

    func testIdleGenerationBumpSyncsNonLastPlayedTitleAndRefreshesVisibleRows() async throws {
        let transport = StoreFakeTransport()
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: root, transport: transport)
        defer { store.stopLiveMonitoring() }
        let device = "1122334455667799", played = "0100000000010000", other = "0100000000020000"
        let cloud = root.appendingPathComponent("idle-gen-cloud", isDirectory: true)
        let playedArchive = SwitchDeviceRegistry.cloudArchiveURL(in: cloud, titleID: played)
        let otherArchive = SwitchDeviceRegistry.cloudArchiveURL(in: cloud, titleID: other)
        try FileManager.default.createDirectory(at: playedArchive.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherArchive.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("placeholder-played".utf8).write(to: playedArchive)
        try Data("placeholder-other".utf8).write(to: otherArchive)
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: device, deviceName: "Mine", model: "Switch",
                                              linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.50"))
        store.autoSyncDebounceSeconds = 0
        store.gameExitSyncDelaySeconds = 0
        store.wakeSyncDebounceSeconds = 0
        let local = root!
        store.autoSyncContextProvider = { title in
            SwitchAutoSyncContext(titleID: title, localSave: local.appendingPathComponent(title + "/save"),
                                  cloudFolder: cloud, slot: 1, includeDevice: true, isMacGameRunning: { false })
        }
        store.cloudEnabledContextsProvider = { [weak store] in
            [played, other].compactMap { store?.autoSyncContextProvider?($0) }
        }
        transport.statusByDevice[device] = SaveStatusItem(
            titleID: other, exists: true, busy: false, hash: "11112222333344445555666677778888",
            saved: 1_760_000_000, size: 64, files: 1
        )
        store.registerActiveVisibleTitle(other)
        var item = DiscoveredSwitch(deviceID: device, deviceName: "Switch", model: "Switch", host: "192.168.1.50",
                                    tcpPort: 45872, runningTitle: played, generation: 1, paused: false)
        store.handleIncomingBeacon(item)
        item.runningTitle = ""
        item.generation = 2
        store.handleIncomingBeacon(item)
        for task in store.pendingAutoSyncTasks.values { await task.value }
        XCTAssertEqual(transport.relayCalls.map(\.titleID), [played], "Observed exit stays targeted")

        transport.relayCalls.removeAll()
        item.generation = 3
        store.handleIncomingBeacon(item)
        await store.pendingWakeSyncTasks[device]?.value
        for _ in 0..<20 where store.inFlightReadRefreshByTitle[other] != nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(transport.relayCalls.map(\.titleID), [played, other],
                       "Idle generation bump must prioritize lastPlayed and include other cloud titles")
        let row = try XCTUnwrap(store.statuses(for: other).first(where: { $0.deviceID == device }))
        XCTAssertTrue(row.isFreshQuery, "Idle generation bump must refresh visible candidate rows")
    }

    func testPerformAutoSyncWaitersNeverOverwriteActiveCancellationHandle() async throws {
        let transport = StoreFakeTransport()
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: root, transport: transport)
        defer { store.stopLiveMonitoring() }
        let device = "2233445566778899", tid = "0100000000030000"
        let cloud = root.appendingPathComponent("waiter-cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let localSave = root.appendingPathComponent("waiter-local/save", isDirectory: true)
        try FileManager.default.createDirectory(at: localSave, withIntermediateDirectories: true)
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: device, deviceName: "Mine", model: "Switch",
                                              linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.60"))
        store.autoSyncContextProvider = { title in
            SwitchAutoSyncContext(titleID: title, localSave: localSave, cloudFolder: cloud,
                                  slot: 1, includeDevice: true, isMacGameRunning: { false })
        }
        store.handleIncomingBeacon(DiscoveredSwitch(deviceID: device, deviceName: "Switch", model: "Switch",
                                                    host: "192.168.1.60", tcpPort: 45872, runningTitle: "",
                                                    generation: 1, paused: false))

        let firstEntered = DispatchSemaphore(value: 0)
        let firstRelease = DispatchSemaphore(value: 0)
        let secondEntered = DispatchSemaphore(value: 0)
        let secondRelease = DispatchSemaphore(value: 0)
        let counterLock = NSLock()
        var callCount = 0
        transport.relayHook = { _, _, _ in
            counterLock.lock()
            callCount += 1
            let n = callCount
            counterLock.unlock()
            if n == 1 {
                firstEntered.signal()
                _ = firstRelease.wait(timeout: .now() + 5)
            } else if n == 2 {
                secondEntered.signal()
                _ = secondRelease.wait(timeout: .now() + 5)
            }
            return .alreadyInStep(hash: nil)
        }

        let activeKey = "\(device):\(tid)"
        let t1 = Task { @MainActor in
            await store.performAutoSync(deviceID: device, titleID: tid, fallbackHost: "192.168.1.60",
                                        directionPolicy: .pushOnlyToSwitch, forceCheck: true)
        }
        let started1 = await Task.detached { firstEntered.wait(timeout: .now() + 2) }.value
        XCTAssertEqual(started1, .success)

        // Two waiters queue behind t1; once t1 ends, exactly one runner may register in activeAutoSyncTasks.
        let t2 = Task { @MainActor in
            await store.performAutoSync(deviceID: device, titleID: tid, fallbackHost: "192.168.1.60",
                                        directionPolicy: .pushOnlyToSwitch, forceCheck: true)
        }
        let t3 = Task { @MainActor in
            await store.performAutoSync(deviceID: device, titleID: tid, fallbackHost: "192.168.1.60",
                                        directionPolicy: .pushOnlyToSwitch, forceCheck: true)
        }
        await Task.yield()
        firstRelease.signal()
        let started2 = await Task.detached { secondEntered.wait(timeout: .now() + 2) }.value
        XCTAssertEqual(started2, .success)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(callCount, 2, "Only one waiter should enter the relay body while the other stays parked")
        let registered = try XCTUnwrap(store.activeAutoSyncTasks[activeKey])
        XCTAssertFalse(registered.isCancelled)
        store.bumpConfigGeneration()
        XCTAssertTrue(registered.isCancelled, "Config generation bump must cancel the single registered runner")

        secondRelease.signal()
        await t1.value
        await t2.value
        await t3.value
        XCTAssertEqual(callCount, 2, "Cancelled config generation must stop the third waiter from starting a stale write")
        XCTAssertNil(store.activeAutoSyncTasks[activeKey])
    }
}
