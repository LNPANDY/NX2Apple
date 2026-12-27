import Foundation
import SwitchSaveSync
import Testing
@testable import ShellHost
@testable import ShellUI

private final class B16FakeTransport: ShellSwitchSyncTransport, @unchecked Sendable {
    private let lock = NSLock()
    var discovered: [DiscoveredSwitch] = []
    var relayCalls: [(deviceID: String, titleID: String, policy: SwitchSyncDirectionPolicy)] = []
    var relayResult: Result<SwitchTitleSyncOutcome, Error> = .success(.pushedFromCloudToSwitch(hash: "newhash", generation: 2, frozenCloudHash: "newhash"))
    var relayDelayMs: UInt64 = 0

    func discover(knownHosts: [String], timeout: TimeInterval) -> [DiscoveredSwitch] {
        lock.withLock { discovered }
    }

    func resolveUserUID(device: SwitchDeviceRecord, host: String, registry: SwitchDeviceRegistry?) throws -> String {
        device.preferredUserUID ?? "10000160185ab0125654a00992e18a91"
    }

    func queryTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool) throws -> (QuerySavesResponse, SaveStatusItem) {
        let item = SaveStatusItem(titleID: titleID, exists: true, busy: false, hash: "newhash", saved: 1_798_200_000, size: 100, files: 1)
        return (QuerySavesResponse(runningTitle: "", generation: 2, paused: false, items: [item]), item)
    }

    func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, to destinationURL: URL) throws -> (DMSyncArchiveResult, PullSaveDone) {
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
        lock.withLock { relayCalls.append((device.deviceID, titleID.uppercased(), directionPolicy)) }
        let delay = lock.withLock { relayDelayMs }
        if delay > 0 { usleep(useconds_t(delay * 1000)) }
        return try lock.withLock { relayResult }.get()
    }
}

private final class DummyGameLauncher: GameLauncher, @unchecked Sendable {
    var launched: [String] = []
    func launch(_ game: LaunchableGame) async throws {
        launched.append(game.titleID)
    }
}

private struct B16Picker: FolderPicker {
    let url: URL
    @MainActor func pickFolder() async -> URL? { url }
}

@MainActor
@Suite("ShellSwitchSync B14/B16/B03/B15", .serialized)
struct ShellSwitchSyncB14B16B03Tests {
    private static let tid = "01008CF01BAAC000"

    private func makeSandbox() throws -> (tmp: URL, gamesRoot: URL, appData: URL, cloud: URL, defaults: UserDefaults, defaultsFactory: @Sendable (String) -> UserDefaults) {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("nx-ios-b16-\(UUID().uuidString)", isDirectory: true)
        let games = tmp.appendingPathComponent("games", isDirectory: true)
        let appData = tmp.appendingPathComponent("data", isDirectory: true)
        let cloud = tmp.appendingPathComponent("cloud", isDirectory: true)
        for u in [games, appData, cloud] {
            try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        }
        let defaults = TestDefaults.make("ios-b16")
        let defaultsFactory = TestDefaults.keyed("ios-b16-config")
        return (tmp, games, appData, cloud, defaults, defaultsFactory)
    }

    private func seedPlayableGame(gamesRoot: URL, appData: URL) throws {
        let gameDir = gamesRoot.appendingPathComponent(Self.tid, isDirectory: true)
        let fwDir = gameDir.appendingPathComponent("DmGame\(Self.tid).framework", isDirectory: true)
        let dataDir = appData.appendingPathComponent(Self.tid, isDirectory: true)
        let romfsDir = dataDir.appendingPathComponent("romfs", isDirectory: true)
        try FileManager.default.createDirectory(at: fwDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: romfsDir, withIntermediateDirectories: true)
        let manifest: [String: Any] = [
            "title_id": Self.tid,
            "name": "Echoes of Wisdom",
            "version": "1.0.2",
            "framework": "DmGame\(Self.tid).framework"
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: gameDir.appendingPathComponent("manifest.json"))
        try Data().write(to: fwDir.appendingPathComponent("DmGame\(Self.tid)"))
    }

    private func makeModel(
        tmp: URL,
        gamesRoot: URL,
        appData: URL,
        cloud: URL,
        defaults: UserDefaults,
        defaultsFactory: @escaping @Sendable (String) -> UserDefaults,
        transport: B16FakeTransport
    ) async throws -> ShellHostModel {
        let settings = ShellSettingsStore(defaults: defaults)
        settings.storeAutoSyncSwitchOnForeground(true)
        let config = ShellHostConfig(
            gamesRoot: gamesRoot,
            appDataRoot: appData,
            defaults: defaultsFactory,
            switchSyncTransport: transport,
            switchForegroundSyncDebounce: 0.02,
            switchBeaconSyncDebounce: 0.02
        )
        let model = ShellHostModel(config: config, launcher: DummyGameLauncher(), picker: B16Picker(url: cloud), shellSettings: settings)
        let reg = try model.switchDeviceRegistry()
        let dev = SwitchDeviceRecord(
            deviceID: "91711d68b265b52a",
            deviceName: "Switch Lite",
            model: "Switch Lite",
            linkKeyHex: String(repeating: "a", count: 64),
            lastHost: "192.168.31.12",
            lastPort: 45872,
            preferredUserUID: "10000160185ab0125654a00992e18a91"
        )
        try reg.upsertDevice(dev)
        model.reloadSwitchDevicesFromDisk()
        await model.pickCloudSavesNow(Self.tid)
        return model
    }

    @Test("B16: handleReturnToLibrary triggers single-title protected sync and defers retry when offline")
    func postGameReturnTriggersSyncAndDefersOffline() async throws {
        let sb = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sb.tmp) }
        try seedPlayableGame(gamesRoot: sb.gamesRoot, appData: sb.appData)

        let transport = B16FakeTransport()
        let model = try await makeModel(tmp: sb.tmp, gamesRoot: sb.gamesRoot, appData: sb.appData, cloud: sb.cloud, defaults: sb.defaults, defaultsFactory: sb.defaultsFactory, transport: transport)
        model.switchIsInForeground = true

        // Offline first -> should defer to pendingPostGameRetryTitles
        model.lastLaunchedTitleID = Self.tid
        model.handleReturnToLibrary()
        try await Task.sleep(nanoseconds: 250_000_000)
        await model.switchForegroundAutoSyncTask?.value
        #expect(model.pendingPostGameRetryTitles.contains(Self.tid.uppercased()))
        #expect(transport.relayCalls.isEmpty)

        // Now Switch comes online; returning to library triggers immediate single-title push
        let online = DiscoveredSwitch(
            deviceID: "91711d68b265b52a",
            deviceName: "Switch Lite",
            model: "Switch Lite",
            host: "172.20.10.6",
            tcpPort: 45872,
            runningTitle: "",
            generation: 5,
            paused: false,
            discoveredAt: Date()
        )
        transport.discovered = [online]
        transport.relayResult = .success(.conflict(cloudHash: "aaa", switchHash: "bbb"))
        model.lastPostGameScheduleAtByTitle.removeAll()
        model.lastLaunchedTitleID = Self.tid
        model.handleReturnToLibrary()
        try await Task.sleep(nanoseconds: 150_000_000)
        await model.switchForegroundAutoSyncTask?.value

        #expect(transport.relayCalls.count == 1)
        #expect(transport.relayCalls.first?.titleID == Self.tid.uppercased())
        #expect(transport.relayCalls.first?.policy == .bidirectional)
        // Conflict must clear retry and NOT blindly push
        #expect(!model.pendingPostGameRetryTitles.contains(Self.tid.uppercased()))

        let diag = model.diagLog.readCombinedText()
        #expect(diag.contains("return_to_library"))
        #expect(diag.contains("auto_sync_conflict"))
        #expect(!diag.contains(String(repeating: "a", count: 64)))
    }

    @Test("B03 iOS: 45s cooldown suppresses rapid dark wakes but allows real IP switch and game exit")
    func iosWakeCooldownAndRealExit() async throws {
        let sb = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sb.tmp) }
        try seedPlayableGame(gamesRoot: sb.gamesRoot, appData: sb.appData)

        let transport = B16FakeTransport()
        transport.relayResult = .success(.alreadyInStep(hash: "same"))
        let model = try await makeModel(tmp: sb.tmp, gamesRoot: sb.gamesRoot, appData: sb.appData, cloud: sb.cloud, defaults: sb.defaults, defaultsFactory: sb.defaultsFactory, transport: transport)
        model.switchIsInForeground = true
        model.switchWakeSweepCooldownSeconds = 60.0

        let t0 = Date()
        model.switchLastWakeSweepAtByDevice["91711d68b265b52a"] = t0
        model.switchLastWakeSweepEndpointByDevice["91711d68b265b52a"] = "192.168.31.12:45872"
        model.switchLastWakeSweepAttemptByEndpoint["91711d68b265b52a|192.168.31.12:45872"] = t0

        // Rapid wake on SAME endpoint within cooldown -> suppressed
        let b1 = DiscoveredSwitch(deviceID: "91711d68b265b52a", deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 20, paused: false, discoveredAt: t0.addingTimeInterval(3))
        model.handleIncomingSwitchBeacon(b1, at: t0.addingTimeInterval(3))
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(model.switchPendingBeaconFullSyncDevices.isEmpty)

        // Real IP switch to hotspot -> MUST bypass cooldown
        let b2 = DiscoveredSwitch(deviceID: "91711d68b265b52a", deviceName: "Switch Lite", model: "Switch Lite", host: "172.20.10.6", tcpPort: 45872, runningTitle: "", generation: 21, paused: false, discoveredAt: t0.addingTimeInterval(5))
        model.handleIncomingSwitchBeacon(b2, at: t0.addingTimeInterval(5))
        try await Task.sleep(nanoseconds: 250_000_000)
        #expect(transport.relayCalls.count >= 1)

        let diag = model.diagLog.readCombinedText()
        #expect(diag.contains("wake_sweep_skipped_cooldown"))
        #expect(diag.contains("beacon_endpoint_changed"))
    }

    @Test("B14: playInternal waits visibly on save path lock and handles cancellation")
    func playWaitsOnSaveLockAndCancels() async throws {
        let box = try Sandbox()
        try box.giveAppData(Fixtures.orbit)
        let transport = B16FakeTransport()
        var config = box.config()
        config.switchSyncTransport = transport
        let model = ShellHostModel(config: config, launcher: DummyGameLauncher(), shellSettings: ShellSettingsStore(defaults: TestDefaults.make("ios-b14-cancel")))
        model.saveLockWaitPollInterval = 0.05
        model.saveLockWaitTimeout = 2.0

        let detail = try #require(model.details.first(where: { $0.id == Fixtures.orbit }))
        #expect(detail.game.state == .playable)
        let saveURL = CloudSaveSyncCheck.saveURL(in: model.appFolder(for: Fixtures.orbit), slot: 1)
        let lockKey = try #require(model.acquireSavePathLock(for: saveURL))
        defer { model.releaseSavePathLock(lockKey) }

        let task = Task { @MainActor in
            await model.playNow(Fixtures.orbit)
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(model.waitingForSaveLockTitleID == Fixtures.orbit)
        model.cancelPendingPlayWait(reason: "test_cancel")
        #expect(model.waitingForSaveLockTitleID == nil)
        #expect(model.diagLog.readCombinedText().contains("lock_wait_cancelled"))
        await task.value
    }

    @Test("Diagnostic log strictly redacts keys and pairing codes")
    func diagRedactsSecrets() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("nx-diag-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let log = SyncDiagnosticLog(logFileURL: tmp)
        log.record(
            component: "ios.test",
            event: "pairing_check",
            fields: [
                "linkKey": String(repeating: "f", count: 64),
                "pin_code": "987654",
                "note": "code=654321 secret=\(String(repeating: "a", count: 40))",
                "hash": "0123456789abcdef0123456789abcdef"
            ]
        )
        let text = log.readCombinedText()
        #expect(!text.contains(String(repeating: "f", count: 64)))
        #expect(!text.contains("987654"))
        #expect(!text.contains("654321"))
        #expect(!text.contains(String(repeating: "a", count: 40)))
        #expect(text.contains("0123456789ab.."))
    }

    @Test("B16 multi-device: finishing device A never suppresses device B or merged in-flight return")
    func postGameReturnMultiDeviceNotDropped() async throws {
        let sb = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sb.tmp) }
        try seedPlayableGame(gamesRoot: sb.gamesRoot, appData: sb.appData)

        let transport = B16FakeTransport()
        transport.relayResult = .success(.pushedFromCloudToSwitch(hash: "newhash", generation: 6, frozenCloudHash: "newhash"))
        let model = try await makeModel(tmp: sb.tmp, gamesRoot: sb.gamesRoot, appData: sb.appData, cloud: sb.cloud, defaults: sb.defaults, defaultsFactory: sb.defaultsFactory, transport: transport)
        let reg = try model.switchDeviceRegistry()
        try reg.upsertDevice(SwitchDeviceRecord(
            deviceID: "aabb112233445566",
            deviceName: "Switch OLED",
            model: "Switch OLED",
            linkKeyHex: String(repeating: "b", count: 64),
            lastHost: "172.20.10.7",
            lastPort: 45872,
            preferredUserUID: "10000160185ab0125654a00992e18a91"
        ))
        model.reloadSwitchDevicesFromDisk()
        model.switchIsInForeground = true

        transport.discovered = [
            DiscoveredSwitch(deviceID: "91711d68b265b52a", deviceName: "Switch Lite", model: "Switch Lite", host: "172.20.10.6", tcpPort: 45872, runningTitle: "", generation: 5, paused: false, discoveredAt: Date()),
            DiscoveredSwitch(deviceID: "aabb112233445566", deviceName: "Switch OLED", model: "Switch OLED", host: "172.20.10.7", tcpPort: 45872, runningTitle: "", generation: 5, paused: false, discoveredAt: Date())
        ]
        model.lastLaunchedTitleID = Self.tid
        model.handleReturnToLibrary()
        try await Task.sleep(nanoseconds: 200_000_000)
        await model.switchForegroundAutoSyncTask?.value
        await model.switchBeaconAutoSyncTask?.value

        let syncedDevices = Set(transport.relayCalls.map { $0.deviceID.lowercased() })
        #expect(syncedDevices.contains("91711d68b265b52a"))
        #expect(syncedDevices.contains("aabb112233445566"))
    }

    @Test("B03 iOS: generation bump inside cooldown schedules deferred wake retry")
    func iosDeferredRetryOnGenerationBump() async throws {
        let sb = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sb.tmp) }
        try seedPlayableGame(gamesRoot: sb.gamesRoot, appData: sb.appData)

        let transport = B16FakeTransport()
        transport.relayResult = .success(.alreadyInStep(hash: "same"))
        let model = try await makeModel(tmp: sb.tmp, gamesRoot: sb.gamesRoot, appData: sb.appData, cloud: sb.cloud, defaults: sb.defaults, defaultsFactory: sb.defaultsFactory, transport: transport)
        model.switchIsInForeground = true
        model.switchWakeSweepCooldownSeconds = 0.25

        let t0 = Date()
        model.switchLastWakeSweepAtByDevice["91711d68b265b52a"] = t0
        model.switchLastWakeSweepEndpointByDevice["91711d68b265b52a"] = "192.168.31.12:45872"
        model.switchLastWakeSweepAttemptByEndpoint["91711d68b265b52a|192.168.31.12:45872"] = t0

        let b1 = DiscoveredSwitch(deviceID: "91711d68b265b52a", deviceName: "Switch Lite", model: "Switch Lite", host: "192.168.31.12", tcpPort: 45872, runningTitle: "", generation: 30, paused: false, discoveredAt: t0.addingTimeInterval(0.02))
        model.handleIncomingSwitchBeacon(b1, at: t0.addingTimeInterval(0.02))
        #expect(model.switchDeferredWakeSweepNeededByDevice.contains("91711d68b265b52a"))
        try await Task.sleep(nanoseconds: 550_000_000)
        #expect(transport.relayCalls.count >= 1)
        #expect(model.diagLog.readCombinedText().contains("wake_deferred_retry_fired"))
    }

    @Test("B14: playInternal aborts auto-resume when Switch conflict is active after lock wait")
    func playWaitsStopsOnSwitchConflict() async throws {
        let box = try Sandbox()
        try box.giveAppData(Fixtures.orbit)
        let launcher = DummyGameLauncher()
        let transport = B16FakeTransport()
        var config = box.config()
        config.switchSyncTransport = transport
        let model = ShellHostModel(config: config, launcher: launcher, shellSettings: ShellSettingsStore(defaults: TestDefaults.make("ios-b14-conflict")))
        model.saveLockWaitPollInterval = 0.05
        model.saveLockWaitTimeout = 2.0

        let detail = try #require(model.details.first(where: { $0.id == Fixtures.orbit }))
        #expect(detail.game.state == .playable)
        let saveURL = CloudSaveSyncCheck.saveURL(in: model.appFolder(for: Fixtures.orbit), slot: 1)
        let lockKey = try #require(model.acquireSavePathLock(for: saveURL))
        model.switchConflictTitles.insert(Fixtures.orbit.uppercased())
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            model.releaseSavePathLock(lockKey)
        }
        await model.playNow(Fixtures.orbit)
        #expect(model.waitingForSaveLockTitleID == nil)
        #expect(launcher.launched.isEmpty)
        #expect(model.diagLog.readCombinedText().contains("lock_wait_switch_conflict"))
    }
}
