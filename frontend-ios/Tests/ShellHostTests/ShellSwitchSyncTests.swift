import CryptoKit
import Foundation
import SwitchSaveSync
import Testing
@testable import ShellHost
@testable import ShellUI

private func awaitSemaphore(_ sem: DispatchSemaphore, timeout: TimeInterval = 15.0) async -> DispatchTimeoutResult {
    await withCheckedContinuation { cont in
        DispatchQueue.global(qos: .userInitiated).async {
            cont.resume(returning: sem.wait(timeout: .now() + timeout))
        }
    }
}

private final class ClockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ initial: Date) { self.current = initial }
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ seconds: TimeInterval) { lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock() }
}

private final class StubIOSSwitchTransport: ShellSwitchSyncTransport, @unchecked Sendable {
    private let lock = NSLock()
    var discovered: [DiscoveredSwitch] = []
    var discoverHook: (@Sendable () -> Void)?
    var remoteSaveDir: URL?
    var remoteBusy = false
    var remotePaused: Bool? = false
    var resolvedUserUID: String?
    var injectedQueryError: Error?
    var injectedPullError: Error?
    var forceZeroSavedTimestamp = false
    var relayCloudArchiveURL: URL?
    var lastExpectedSnapshots: SwitchSyncExpectedSnapshots?
    var injectedRelayError: Error?
    var injectedRelayErrorQueue: [Error] = []
    var relayBarrier: (entered: DispatchSemaphore, release: DispatchSemaphore)?
    var lastAuthorization: SwitchManualWriteAuthorization?
    var relayCalls: [(deviceID: String, titleID: String, policy: SwitchSyncDirectionPolicy, resolution: SwitchSyncConflictResolution?, backupsRoot: URL?)] = []
    var relayOutcomeOverride: SwitchTitleSyncOutcome?
    var pushCount = 0
    var pullBarrier: (entered: DispatchSemaphore, release: DispatchSemaphore)?
    var queryBarrier: (entered: DispatchSemaphore, release: DispatchSemaphore)?
    var queryBarrierByDevice: [String: (entered: DispatchSemaphore, release: DispatchSemaphore)] = [:]
    var observedAbortTokenInRelay: (@Sendable () -> Bool)?
    var relayWritesCommitted = 0

    func resolveUserUID(device: SwitchDeviceRecord, host: String, registry: SwitchDeviceRegistry?) throws -> String {
        lock.withLock { resolvedUserUID } ?? device.preferredUserUID ?? ""
    }

    func discover(knownHosts: [String], timeout: TimeInterval) -> [DiscoveredSwitch] {
        lock.lock()
        let hook = discoverHook
        discoverHook = nil
        lock.unlock()
        hook?()
        lock.lock()
        defer { lock.unlock() }
        return discovered
    }

    func queryTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool) throws -> (QuerySavesResponse, SaveStatusItem) {
        lock.lock()
        let deviceBarrier = queryBarrierByDevice.removeValue(forKey: device.deviceID.lowercased())
        let barrier = deviceBarrier ?? queryBarrier
        if deviceBarrier == nil { queryBarrier = nil }
        lock.unlock()
        if let barrier {
            barrier.entered.signal()
            _ = barrier.release.wait(timeout: .now() + 5.0)
        }
        lock.lock()
        let err = injectedQueryError
        let busy = remoteBusy
        let paused = remotePaused
        let dir = remoteSaveDir
        let zeroTs = forceZeroSavedTimestamp
        lock.unlock()
        if let err { throw err }
        if busy {
            let item = SaveStatusItem(titleID: titleID, exists: false, busy: true, hash: "", saved: 0, size: 0, files: 0)
            return (QuerySavesResponse(runningTitle: titleID, generation: 2, paused: paused, items: [item]), item)
        }
        let scanned = dir.flatMap { DMSyncArchive.scanLocal(save: $0, includeDevice: includeDevice) }
        let item = SaveStatusItem(
            titleID: titleID,
            exists: (scanned?.files ?? 0) > 0,
            busy: false,
            hash: scanned?.snapshot.hash ?? "",
            saved: zeroTs ? 0 : Int64(scanned?.snapshot.saved?.timeIntervalSince1970 ?? 0),
            size: scanned?.bytes ?? 0,
            files: UInt32(scanned?.files ?? 0)
        )
        return (QuerySavesResponse(runningTitle: "", generation: 2, paused: paused, items: [item]), item)
    }

    func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, to destinationURL: URL) throws -> (DMSyncArchiveResult, PullSaveDone) {
        lock.lock()
        let barrier = pullBarrier
        pullBarrier = nil
        let busy = remoteBusy
        let dir = remoteSaveDir
        let pullErr = injectedPullError
        lock.unlock()
        if let barrier {
            barrier.entered.signal()
            _ = barrier.release.wait(timeout: .now() + 5.0)
        }
        if let pullErr { throw pullErr }
        if busy { throw SwitchSyncError.gameBusy("Running") }
        guard let dir,
              let packed = DMSyncArchive.packSave(save: dir, titleID: titleID, device: device.deviceName, to: destinationURL, includeDevice: includeDevice),
              let hash = packed.snapshot.hash else {
            throw SwitchSyncError.notFound("No save")
        }
        return (packed, PullSaveDone(hash: hash, archiveBytes: packed.bytes, generation: 2))
    }

    func pushTitle(device: SwitchDeviceRecord, host: String, titleID: String, archiveURL: URL, expectedHash: String, includeDevice: Bool) throws -> PushSaveOK {
        lock.lock()
        pushCount += 1
        let busy = remoteBusy
        let dir = remoteSaveDir
        lock.unlock()
        if busy { throw SwitchSyncError.gameBusy("Running") }
        guard let dir else { throw SwitchSyncError.notFound("No dir") }
        let currentHash = DMSyncArchive.scanLocal(save: dir, includeDevice: includeDevice)?.snapshot.hash ?? ""
        guard currentHash == expectedHash else {
            throw SwitchSyncError.hashMismatch(currentHash: currentHash, message: "Mismatch")
        }
        let parent = dir.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.removeItem(atPath: dir.path + ".size")
        try? FileManager.default.removeItem(atPath: dir.path + "_device")
        try? FileManager.default.removeItem(atPath: dir.path + "_device.size")
        guard let unpacked = DMSyncArchive.readArchive(at: archiveURL, into: parent),
              let hash = unpacked.snapshot.hash else {
            throw SwitchSyncError.corruptArchive("Bad archive")
        }
        return PushSaveOK(hash: hash, generation: 3)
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
            backupHooks: backupHooks, shouldAbortBeforeWrite: nil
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
        shouldAbortBeforeWrite: (@Sendable () -> Bool)?
    ) throws -> SwitchTitleSyncOutcome {
        lock.lock()
        observedAbortTokenInRelay = shouldAbortBeforeWrite
        let barrier = relayBarrier
        relayBarrier = nil
        lock.unlock()
        if let barrier {
            barrier.entered.signal()
            _ = barrier.release.wait(timeout: .now() + 5.0)
        }
        if shouldAbortBeforeWrite?() == true {
            throw SwitchSyncError.operationCancelled("Aborted by foreground invalidation token before write.")
        }
        lock.lock()
        lastExpectedSnapshots = expectedSnapshots
        lastAuthorization = authorization
        relayCalls.append((device.deviceID, titleID, directionPolicy, resolution, backupHooks?.backupsRoot))
        let queuedErr = injectedRelayErrorQueue.isEmpty ? nil : injectedRelayErrorQueue.removeFirst()
        let err = queuedErr ?? injectedRelayError
        let overrideOutcome = relayOutcomeOverride
        let busy = remoteBusy
        let dir = remoteSaveDir
        lock.unlock()
        if let err { throw err }
        if let overrideOutcome { return overrideOutcome }
        if busy { return .skippedBusy(runningTitle: titleID) }
        guard let dir else { return .alreadyInStep(hash: nil) }
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: titleID, slot: slot)
        let scope = SwitchSyncScope(deviceID: device.deviceID, titleID: titleID, userUID: device.preferredUserUID ?? "", slot: slot, includeDevice: includeDevice, cloudFileURL: cloudFile)
        let relayURL = registry.relayArchiveURL(scope: scope)
        guard let packed = DMSyncArchive.packSave(save: dir, titleID: titleID, device: device.deviceName, to: relayURL, includeDevice: includeDevice),
              let hash = packed.snapshot.hash else {
            return .alreadyInStep(hash: nil)
        }
        if shouldAbortBeforeWrite?() == true {
            throw SwitchSyncError.operationCancelled("Aborted right before publish.")
        }
        _ = DMSyncArchive.publishVerifiedArchive(from: relayURL, to: cloudFile, expectedTitleID: titleID)
        lock.lock()
        relayWritesCommitted += 1
        lock.unlock()
        relayCloudArchiveURL = cloudFile
        return .pulledFromSwitchToCloud(hash: hash, files: packed.files)
    }
}

@Suite struct ShellSwitchSyncTests {
    @MainActor @Test func pairingDiscoveryDirectPullPushAndIsolatedRelayCloudSync() async throws {
        let box = try Sandbox()
        try box.giveAppData(Fixtures.orbit)

        let transport = StubIOSSwitchTransport()
        let remoteSave = box.root.appendingPathComponent("mock-switch/save", isDirectory: true)
        try FileManager.default.createDirectory(at: remoteSave, withIntermediateDirectories: true)
        try Data("switch-ios-v1".utf8).write(to: remoteSave.appendingPathComponent("slot.sav"))
        try Data("33554432 4194304\n".utf8).write(to: URL(fileURLWithPath: remoteSave.path + ".size"))
        transport.remoteSaveDir = remoteSave

        var config = box.config()
        config.switchSyncTransport = transport
        let shell = ShellSettingsStore(defaults: TestDefaults.make("ios-switch-sync-tests"))
        let model = ShellHostModel(config: config, launcher: RecordingLauncher(), shellSettings: shell)

        let key = LinkKey.generateRandom().hexString
        #expect(await model.saveSwitchDeviceNow(deviceID: "bad", name: "X", host: "", linkKeyHex: "bad") != nil)
        #expect(await model.saveSwitchDeviceNow(deviceID: "0123456789abcdef", name: "Travel Switch", host: "172.20.10.4", linkKeyHex: key) == nil)
        #expect(model.switchDevices.count == 1)

        // Foreground hotspot fast-scan discovery
        transport.discovered = [
            DiscoveredSwitch(deviceID: "0123456789abcdef", deviceName: "Travel Switch", model: "Switch OLED", host: "172.20.10.4", tcpPort: 45872, runningTitle: "", generation: 2, paused: false)
        ]
        await model.discoverSwitchesNow(timeout: 0.1)
        #expect(model.switchDevices.first?.isOnline == true)

        // Refresh single game status and pull into local iOS save directory
        await model.refreshSwitchSavesNow(for: Fixtures.orbit)
        let detail = try #require(model.details.first(where: { $0.id == Fixtures.orbit }))
        #expect(detail.switchSaves.count == 1)
        #expect(detail.switchSaves[0].consistency == .switchNewer)

        let pullOutcome = await model.pullSwitchToLocalNow(for: Fixtures.orbit, deviceID: "0123456789abcdef")
        guard case .succeeded = pullOutcome else {
            Issue.record("Expected direct pull succeeded, got \(pullOutcome)")
            return
        }
        let localSave = box.appData.appendingPathComponent("\(Fixtures.orbit)/save", isDirectory: true)
        #expect(try Data(contentsOf: localSave.appendingPathComponent("slot.sav")) == Data("switch-ios-v1".utf8))
        #expect(try Data(contentsOf: URL(fileURLWithPath: localSave.path + ".size")) == Data("33554432 4194304\n".utf8))

        // Verify local relay path is Documents/switch-saves/<device_id>/<TitleID>/scopes/<scopeKey>/relay.dmsync (CR-10)
        let reg = try model.switchDeviceRegistry()
        let scope = SwitchSyncScope(deviceID: "0123456789abcdef", titleID: Fixtures.orbit, slot: 1, includeDevice: true, cloudFileURL: nil)
        let expectedRelay = reg.relayArchiveURL(scope: scope)
        #expect(FileManager.default.fileExists(atPath: expectedRelay.path))

        // Edit local save and push back to Switch
        transport.injectedPullError = SwitchSyncError.ioFailed("An identical save should never be downloaded for backup")
        let unchanged = await model.pushLocalToSwitchNow(for: Fixtures.orbit, deviceID: "0123456789abcdef")
        if case .failed = unchanged { Issue.record("Identical direct push should succeed without transfer") }
        #expect(transport.pushCount == 0)
        transport.injectedPullError = nil
        try Data("ios-v2-progress".utf8).write(to: localSave.appendingPathComponent("slot.sav"))
        let pushOutcome = await model.pushLocalToSwitchNow(for: Fixtures.orbit, deviceID: "0123456789abcdef")
        guard case .succeeded = pushOutcome else {
            Issue.record("Expected direct push succeeded, got \(pushOutcome)")
            return
        }
        #expect(try Data(contentsOf: remoteSave.appendingPathComponent("slot.sav")) == Data("ios-v2-progress".utf8))

        // Strictly block while game is running
        transport.remoteBusy = true
        let busyPull = await model.pullSwitchToLocalNow(for: Fixtures.orbit, deviceID: "0123456789abcdef")
        guard case .failed = busyPull else {
            Issue.record("Expected busy failure, got \(busyPull)")
            return
        }

        // Passive beacon brings device online + TTL marks it offline
        let baseNow = Date(timeIntervalSince1970: 1_800_000_000)
        model.handleIncomingSwitchBeacon(
            DiscoveredSwitch(
                deviceID: "0123456789abcdef",
                deviceName: "Travel Switch",
                model: "Switch OLED",
                host: "172.20.10.4",
                tcpPort: 45872,
                runningTitle: "",
                generation: 4,
                paused: false
            ),
            at: baseNow
        )
        #expect(model.switchDevices.first?.isOnline == true)
        model.evaluateSwitchPresenceTimeouts(at: baseNow.addingTimeInterval(15.0), ttl: 11.0)
        #expect(model.switchDevices.first?.isOnline == false)

        // CR-19: With no UDP (offline), a known-IP query creates an online record, propagates paused, and refreshes UI summary and rows
        transport.remoteBusy = false
        transport.remotePaused = true
        transport.forceZeroSavedTimestamp = true
        try Data("switch-ios-v3-no-mtime".utf8).write(to: remoteSave.appendingPathComponent("slot.sav"))
        await model.refreshSwitchSavesNow(for: Fixtures.orbit)
        #expect(model.switchDevices.first?.isOnline == true, "Known-IP TCP query success must synthesize online record")
        #expect(model.switchDevices.first?.isPaused == true, "QUERY paused must propagate to Settings summary")
        let refreshedDetail = try #require(model.details.first(where: { $0.id == Fixtures.orbit }))
        let zeroSavedRow = try #require(refreshedDetail.switchSaves.first)
        #expect(zeroSavedRow.isOnline == true)
        #expect(zeroSavedRow.isPaused == true)
        #expect(zeroSavedRow.hasSwitchSave == true)
        #expect(zeroSavedRow.savedLabel == nil)
        #expect(zeroSavedRow.sizeLabel != nil)
        transport.remotePaused = false

        // P0 regression: busy=true refresh while a game is running must preserve cached hasSwitchSave/sizeLabel
        transport.remoteBusy = true
        await model.refreshSwitchSavesNow(for: Fixtures.orbit)
        let busyDetail = try #require(model.details.first(where: { $0.id == Fixtures.orbit }))
        let busyRow = try #require(busyDetail.switchSaves.first)
        #expect(busyRow.isOnline == true)
        #expect(busyRow.isBusy == true)
        #expect(busyRow.hasSwitchSave == true)
        #expect(busyRow.sizeLabel != nil)

        // P0 / CR-24 regression: auth failure sets authFailed=true, distinguishes reasons, and disables write/conflict actions until re-auth succeeds
        transport.remoteBusy = false
        transport.injectedQueryError = SwitchSyncError.unauthorized("HMAC failed")
        await model.refreshSwitchSavesNow(for: Fixtures.orbit)
        let authErrDetail = try #require(model.details.first(where: { $0.id == Fixtures.orbit }))
        let authErrRow = try #require(authErrDetail.switchSaves.first)
        #expect(authErrRow.isOnline == true)
        #expect(authErrRow.authFailed == true)
        #expect(authErrRow.errorMessage != nil)
        let hmacErrText = authErrRow.errorMessage

        transport.injectedQueryError = SwitchSyncError.unauthorized("Connected Switch device_id mismatch.")
        await model.refreshSwitchSavesNow(for: Fixtures.orbit)
        let mismatchRow = try #require(model.details.first(where: { $0.id == Fixtures.orbit })?.switchSaves.first)
        #expect(mismatchRow.authFailed == true)
        #expect(mismatchRow.errorMessage != hmacErrText)

        transport.injectedQueryError = SwitchSyncError.unauthorized("Switch link.key is not configured.")
        await model.refreshSwitchSavesNow(for: Fixtures.orbit)
        let missingKeyRow = try #require(model.details.first(where: { $0.id == Fixtures.orbit })?.switchSaves.first)
        #expect(missingKeyRow.authFailed == true)
        #expect(missingKeyRow.errorMessage != hmacErrText)
        #expect(missingKeyRow.errorMessage != mismatchRow.errorMessage)
        transport.injectedQueryError = nil

        // EXT-01 regression: A has timestamp -> B changes hash with saved == 0; B must never inherit A's old date
        transport.forceZeroSavedTimestamp = false
        await model.refreshSwitchSavesNow(for: Fixtures.orbit)
        let timedRow = try #require(model.details.first(where: { $0.id == Fixtures.orbit })?.switchSaves.first)
        #expect(timedRow.savedLabel != nil)
        try Data("switch-new-untimed-B".utf8).write(to: remoteSave.appendingPathComponent("slot.sav"))
        transport.forceZeroSavedTimestamp = true
        await model.refreshSwitchSavesNow(for: Fixtures.orbit)
        let untimedRow = try #require(model.details.first(where: { $0.id == Fixtures.orbit })?.switchSaves.first)
        #expect(untimedRow.savedLabel == nil)
        #expect(reg.loadRelayMetadata(scope: scope)?.switchSaved == nil)
        transport.forceZeroSavedTimestamp = false

        // P0 regression: direct pull never overwrites `<save>.sync` (local <-> iCloud baseline) or `lastSyncedHash` (relay baseline)
        let cloudBaseHash = "11111111111111111111111111111111"
        #expect(CloudSaveSyncCheck.writeBase(save: localSave, hash: cloudBaseHash))
        try reg.saveRelayMetadata(RelayTitleMetadata(
            deviceID: "0123456789abcdef",
            titleID: Fixtures.orbit,
            scopeKey: scope.scopeKey,
            lastSyncedHash: cloudBaseHash,
            lastSwitchHash: cloudBaseHash,
            lastCloudHash: cloudBaseHash
        ), scope: scope)
        let pull2 = await model.pullSwitchToLocalNow(for: Fixtures.orbit, deviceID: "0123456789abcdef")
        guard case .succeeded = pull2 else {
            Issue.record("Expected second direct pull succeeded, got \(pull2)")
            return
        }
        #expect(CloudSaveSyncCheck.base(save: localSave) == cloudBaseHash)
        let metaAfterPull = try #require(reg.loadRelayMetadata(scope: scope))
        #expect(metaAfterPull.lastSyncedHash == cloudBaseHash)
        #expect(metaAfterPull.lastLocalSyncedHash != nil)
        #expect(metaAfterPull.lastLocalSyncedHash != cloudBaseHash)
    }

    /// Combined regression (CR-11 + CR-17 + CR-18):
    /// 1) Launching a game (`playNow`) during a transfer must be blocked by the path mutex.
    /// 2) Two Switches operating on the same game save path must serialize mutually.
    /// 3) Local edits (or player switch) during download must abort before commit.
    /// 4) Barrier-blocked stale `refreshSwitchSavesNow` finishing after a newer transfer must not revert disk baseline.
    /// 5) Active scan returning empty must not erase a newer passive beacon.
    @MainActor @Test func transferBlocksLaunchPreventsCrossDeviceRaceGuardsCommitAndPreservesDiskBaseline() async throws {
        let box = try Sandbox()
        try box.giveAppData(Fixtures.orbit)

        let transport = StubIOSSwitchTransport()
        let remoteSave = box.root.appendingPathComponent("mock-switch-bs5/save", isDirectory: true)
        try FileManager.default.createDirectory(at: remoteSave, withIntermediateDirectories: true)
        try Data("switch-bs5-v1".utf8).write(to: remoteSave.appendingPathComponent("slot.sav"))
        transport.remoteSaveDir = remoteSave

        let clock = ClockBox(Date(timeIntervalSince1970: 1_800_000_000))
        var config = box.config()
        config.switchSyncTransport = transport
        config.now = { clock.now() }
        let launcher = RecordingLauncher()
        let shell = ShellSettingsStore(defaults: TestDefaults.make("ios-switch-sync-bs5"))
        let model = ShellHostModel(config: config, launcher: launcher, shellSettings: shell)

        let devA = "aaaa111122223333"
        let devB = "bbbb111122223333"
        #expect(await model.saveSwitchDeviceNow(deviceID: devA, name: "Switch A", host: "192.168.1.10", linkKeyHex: LinkKey.generateRandom().hexString) == nil)
        #expect(await model.saveSwitchDeviceNow(deviceID: devB, name: "Switch B", host: "192.168.1.11", linkKeyHex: LinkKey.generateRandom().hexString) == nil)
        // R2-02: Device must be online to write (never fall back to lastHost when offline)
        model.handleIncomingSwitchBeacon(DiscoveredSwitch(deviceID: devA, deviceName: "Switch A", model: "Switch OLED", host: "192.168.1.10", tcpPort: 45872, runningTitle: "", generation: 1, paused: false), at: clock.now())
        model.handleIncomingSwitchBeacon(DiscoveredSwitch(deviceID: devB, deviceName: "Switch B", model: "Switch OLED", host: "192.168.1.11", tcpPort: 45872, runningTitle: "", generation: 1, paused: false), at: clock.now())

        // 1. Block devA pull to verify playNow blocking, devB mutual exclusion, and pre-commit local edit detection
        let pullEntered = DispatchSemaphore(value: 0)
        let pullRelease = DispatchSemaphore(value: 0)
        transport.pullBarrier = (pullEntered, pullRelease)

        let localSave = box.appData.appendingPathComponent("\(Fixtures.orbit)/save", isDirectory: true)
        try FileManager.default.createDirectory(at: localSave, withIntermediateDirectories: true)
        try Data("local-before-pull".utf8).write(to: localSave.appendingPathComponent("slot.sav"))

        let pullTaskA = Task(priority: .userInitiated) { await model.pullSwitchToLocalNow(for: Fixtures.orbit, deviceID: devA) }
        let pullWait = await awaitSemaphore(pullEntered)
        #expect(pullWait == .success)

        // Attempting to launch during transfer must wait on the save lock instead of launching immediately.
        let playTask = Task { @MainActor in
            await model.playNow(Fixtures.orbit)
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(model.waitingForSaveLockTitleID == Fixtures.orbit, "Game launch must wait while Switch save transfer is active")
        #expect(launcher.launched.isEmpty, "Game launch must be blocked while Switch save transfer is active")

        // Second device devB targeting the same save path must be rejected by mutex
        let raceB = await model.pullSwitchToLocalNow(for: Fixtures.orbit, deviceID: devB)
        guard case .failed = raceB else {
            Issue.record("Expected cross-device same-path pull to be blocked, got \(raceB)")
            model.cancelPendingPlayWait(reason: "test_cleanup")
            pullRelease.signal()
            _ = await pullTaskA.value
            await playTask.value
            return
        }

        // Cancel the queued launch wait before releasing the transfer lock so this test verifies transfer rejection cleanly.
        model.cancelPendingPlayWait(reason: "test_cleanup")
        await playTask.value
        #expect(launcher.launched.isEmpty)

        // Modifying local save during devA download must abort before commit and preserve the latest local save
        try Data("local-modified-during-download".utf8).write(to: localSave.appendingPathComponent("slot.sav"))
        pullRelease.signal()
        let outcomeA = await pullTaskA.value
        guard case .failed = outcomeA else {
            Issue.record("Expected commit-time local hash mismatch rejection, got \(outcomeA)")
            return
        }
        #expect(try Data(contentsOf: localSave.appendingPathComponent("slot.sav")) == Data("local-modified-during-download".utf8))

        // 2. CR-17: Barrier-blocked old refresh finishing after a successful pull keeps baseline B on disk
        let reg = try model.switchDeviceRegistry()
        let scopeA = SwitchSyncScope(deviceID: devA, titleID: Fixtures.orbit, slot: 1, includeDevice: true, cloudFileURL: nil)
        let oldHash = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        try reg.saveRelayMetadata(RelayTitleMetadata(
            deviceID: devA, titleID: Fixtures.orbit, scopeKey: scopeA.scopeKey,
            lastSyncedHash: oldHash, lastLocalSyncedHash: oldHash, lastSwitchHash: oldHash
        ), scope: scopeA)

        let qEntered = DispatchSemaphore(value: 0)
        let qRelease = DispatchSemaphore(value: 0)
        transport.queryBarrier = (qEntered, qRelease)
        let staleRefresh = Task(priority: .userInitiated) { await model.refreshSwitchSavesNow(for: Fixtures.orbit) }
        let qWait = await awaitSemaphore(qEntered)
        #expect(qWait == .success)

        let cleanPull = await model.pullSwitchToLocalNow(for: Fixtures.orbit, deviceID: devA)
        guard case .succeeded = cleanPull else {
            Issue.record("Expected clean pull succeeded, got \(cleanPull)")
            qRelease.signal()
            await staleRefresh.value
            return
        }
        let expectedNewHash = try #require(DMSyncArchive.scanLocal(save: remoteSave)?.snapshot.hash)
        qRelease.signal()
        await staleRefresh.value

        let finalDiskMeta = try #require(reg.loadRelayMetadata(scope: scopeA))
        #expect(finalDiskMeta.lastLocalSyncedHash == expectedNewHash, "Stale iOS refresh must not overwrite newer disk baseline")
        #expect(finalDiskMeta.lastSyncedHash == oldHash)

        // 3. CR-18: Empty active scan or older discoveredAt reply never overwrites a newer passive beacon
        transport.discovered = []
        let iosScanHookDone = DispatchSemaphore(value: 0)
        transport.discoverHook = {
            Task { @MainActor in
                clock.advance(0.3)
                model.handleIncomingSwitchBeacon(DiscoveredSwitch(
                    deviceID: devA, deviceName: "Switch A", model: "Switch OLED",
                    host: "192.168.1.10", tcpPort: 45872, runningTitle: "", generation: 9, paused: false
                ), at: clock.now())
                iosScanHookDone.signal()
            }
            _ = iosScanHookDone.wait(timeout: .now() + 2.0)
        }
        await model.discoverSwitchesNow(timeout: 0.1)
        #expect(model.switchDevices.first(where: { $0.deviceID == devA })?.isOnline == true)

        let staleDiscoveryTime = clock.now().addingTimeInterval(-5.0)
        clock.advance(1.0)
        model.handleIncomingSwitchBeacon(DiscoveredSwitch(
            deviceID: devA, deviceName: "Switch A", model: "Switch OLED",
            host: "192.168.1.10", tcpPort: 45872, runningTitle: Fixtures.orbit, generation: 22, paused: false,
            discoveredAt: clock.now()
        ), at: clock.now())
        transport.discoverHook = nil
        transport.discovered = [DiscoveredSwitch(
            deviceID: devA, deviceName: "Switch A", model: "Switch OLED",
            host: "192.168.1.10", tcpPort: 45872, runningTitle: "", generation: 10, paused: false,
            discoveredAt: staleDiscoveryTime
        )]
        await model.discoverSwitchesNow(timeout: 0.1)
        #expect(model.switchDevices.first(where: { $0.deviceID == devA })?.runningTitle == Fixtures.orbit)

        // 4. CR-06b (P2): Cloud archive with guest-name (raw B != canonical C) with Switch/baseline at C shows synced and preserves raw B
        let iosCloudDir = box.root.appendingPathComponent("ios-cr06b-cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: iosCloudDir, withIntermediateDirectories: true)
        let guestModel = ShellHostModel(
            config: config,
            launcher: launcher,
            picker: FakePicker(url: iosCloudDir),
            shellSettings: ShellSettingsStore(defaults: TestDefaults.make("ios-switch-sync-cr06b"))
        )
        await guestModel.pickShellCloudNow()
        let guestCloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: iosCloudDir, titleID: Fixtures.orbit, slot: 1)
        let guestSrc = box.root.appendingPathComponent("ios-cr06b-src", isDirectory: true)
        let guestAliasSub = guestSrc.appendingPathComponent("alias_dir", isDirectory: true)
        try FileManager.default.createDirectory(at: guestAliasSub, withIntermediateDirectories: true)
        try Data("guest-ios-payload".utf8).write(to: guestAliasSub.appendingPathComponent("slot.sav"))
        let gBytes = Array("RealGuestDir".utf8)
        #expect(setxattr(guestAliasSub.path, "org.d2rmobile.guest-name", gBytes, gBytes.count, 0, XATTR_NOFOLLOW) == 0)
        _ = try #require(DMSyncArchive.writeAtomically(save: guestSrc, titleID: Fixtures.orbit, device: "Mac", to: guestCloudFile, includeDevice: false))
        let parsedGuest = try #require(DMSyncArchive.readArchive(at: guestCloudFile, into: nil))
        let rawB = try #require(parsedGuest.snapshot.hash)
        let canonC = try #require(parsedGuest.canonicalNativeHash)
        #expect(rawB != canonC)

        // Remote Switch stores restored native dir RealGuestDir/slot.sav (hash == canonC)
        let guestSwitchDir = box.root.appendingPathComponent("ios-cr06b-switch/save", isDirectory: true)
        let guestSwitchSub = guestSwitchDir.appendingPathComponent("RealGuestDir", isDirectory: true)
        try FileManager.default.createDirectory(at: guestSwitchSub, withIntermediateDirectories: true)
        try Data("guest-ios-payload".utf8).write(to: guestSwitchSub.appendingPathComponent("slot.sav"))
        transport.remoteSaveDir = guestSwitchDir
        transport.queryBarrier = nil
        #expect(DMSyncArchive.scanLocal(save: guestSwitchDir, includeDevice: true)?.snapshot.hash == canonC)

        let guestScope = SwitchSyncScope(
            deviceID: devA,
            titleID: Fixtures.orbit,
            userUID: "",
            slot: 1,
            includeDevice: true,
            cloudFileURL: guestCloudFile
        )
        try reg.saveRelayMetadata(RelayTitleMetadata(
            deviceID: devA,
            titleID: Fixtures.orbit,
            scopeKey: guestScope.scopeKey,
            lastSyncedHash: canonC,
            lastSwitchHash: canonC,
            lastCloudHash: rawB
        ), scope: guestScope)

        await guestModel.refreshSwitchSavesNow(for: Fixtures.orbit)
        let guestRow = try #require(guestModel.details.first(where: { $0.id == Fixtures.orbit })?.switchSaves.first(where: { $0.deviceID == devA }))
        #expect(guestRow.consistency == .synced, "iOS row with guest canonical C == Switch C == base C must show synced")
        #expect(guestRow.cloudHash == rawB, "Raw cloud hash B must be preserved for confirmation")
    }

    @Test @MainActor func foregroundAutoBidirectionalRelayToggleLockBackupAndSwitchBackupDisplayLabel() async throws {
        let box = try Sandbox()
        let appFolder = try box.giveAppData(Fixtures.orbit)
        let cloudDir = box.root.appendingPathComponent("ios-fg-cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudDir, withIntermediateDirectories: true)

        let remoteSave = box.root.appendingPathComponent("ios-fg-switch/save", isDirectory: true)
        try FileManager.default.createDirectory(at: remoteSave, withIntermediateDirectories: true)
        try Data("switch-old-progress".utf8).write(to: remoteSave.appendingPathComponent("slot1.sav"))
        let localSaveDir = appFolder.appendingPathComponent("save", isDirectory: true)
        try FileManager.default.createDirectory(at: localSaveDir, withIntermediateDirectories: true)
        try Data("iphone-local-progress".utf8).write(to: localSaveDir.appendingPathComponent("slot1.sav"))

        let devID = "aaaa222233334444"
        let transport = StubIOSSwitchTransport()
        transport.remoteSaveDir = remoteSave
        transport.discovered = [DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch OLED", model: "Switch OLED",
            host: "172.20.10.2", tcpPort: 45872, runningTitle: "", generation: 5, paused: false
        )]

        let shellSettings = ShellSettingsStore(defaults: TestDefaults.make("ios-switch-fg-auto"))
        #expect(shellSettings.autoSyncSwitchOnForeground == true, "Auto-sync on foreground must default to true")

        let clock = ClockBox(Date(timeIntervalSince1970: 1_798_220_000))
        var config = box.config()
        config.now = { clock.now() }
        config.switchSyncTransport = transport
        config.switchForegroundSyncDebounce = 0.0
        let model = ShellHostModel(
            config: config,
            launcher: RecordingLauncher(),
            picker: FakePicker(url: cloudDir),
            shellSettings: shellSettings
        )
        await model.pickCloudSavesNow(Fixtures.orbit)
        let saveErr = await model.saveSwitchDeviceNow(
            deviceID: devID,
            name: "Switch OLED",
            host: "172.20.10.2",
            linkKeyHex: LinkKey.generateRandom().hexString
        )
        #expect(saveErr == nil)

        // 1. Enabled by default: foreground resume triggers safe `.bidirectional` relay with `<save>-backups` root
        await model.performForegroundAutoSwitchRelayNow()
        #expect(transport.relayCalls.count == 1)
        #expect(transport.relayCalls[0].titleID == Fixtures.orbit)
        #expect(transport.relayCalls[0].policy == .bidirectional)
        #expect(transport.relayCalls[0].resolution == nil)
        #expect(transport.relayCalls[0].backupsRoot == CloudSaveSyncCheck.backupsRoot(in: appFolder, slot: 1))

        // 2. Conflict returns without overwriting and updates status
        transport.relayOutcomeOverride = .conflict(cloudHash: "11111111111111111111111111111111", switchHash: "22222222222222222222222222222222")
        await model.performForegroundAutoSwitchRelayNow()
        #expect(transport.relayCalls.count == 2)
        transport.relayOutcomeOverride = nil

        // 3. Occupied path mutex skips without concurrent mutation
        let saveURL = CloudSaveSyncCheck.saveURL(in: appFolder, slot: 1)
        let lockKey = try #require(model.acquireSavePathLock(for: saveURL) as String?)
        await model.performForegroundAutoSwitchRelayNow()
        #expect(transport.relayCalls.count == 2, "Foreground auto relay must skip games whose save path is locked")
        model.releaseSavePathLock(lockKey)

        // 4. Disabling and persisting the toggle skips foreground auto-relay
        shellSettings.storeAutoSyncSwitchOnForeground(false)
        #expect(shellSettings.autoSyncSwitchOnForeground == false)
        await model.performForegroundAutoSwitchRelayNow()
        #expect(transport.relayCalls.count == 2, "Disabled foreground auto-sync toggle must skip relay")

        // 5. Routine direct push skips wireless pull-back on a local miss even when pull would fail
        try Data("switch-old-progress".utf8).write(to: remoteSave.appendingPathComponent("slot1.sav"))
        try Data("iphone-local-progress".utf8).write(to: localSaveDir.appendingPathComponent("slot1.sav"))
        transport.injectedPullError = SwitchSyncError.ioFailed("Simulated pull failure")
        let skippedPullPush = await model.pushLocalToSwitchNow(for: Fixtures.orbit, deviceID: devID)
        if case .succeeded = skippedPullPush {} else { Issue.record("Expected routine push to skip wireless backup pull, got \(skippedPullPush)") }
        #expect(transport.pushCount == 1)
        #expect(try String(contentsOf: remoteSave.appendingPathComponent("slot1.sav"), encoding: .utf8) == "iphone-local-progress")

        let backupsRoot = CloudSaveSyncCheck.backupsRoot(in: appFolder, slot: 1)
        try Data("switch-newer-progress".utf8).write(to: remoteSave.appendingPathComponent("slot1.sav"))
        let startDir = backupsRoot.appendingPathComponent("2026-04-05 08.00.00 start", isDirectory: true)
        try FileManager.default.createDirectory(at: startDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: remoteSave, to: startDir.appendingPathComponent("save", isDirectory: true))
        let switchNewerHash = try #require(DMSyncArchive.scanLocal(save: remoteSave, includeDevice: true)?.snapshot.hash)
        #expect(PrePushSwitchBackup.recomputedHash(ofBackupDirectory: startDir, includeDevice: true) == switchNewerHash)
        try Data("iphone-after-reuse".utf8).write(to: localSaveDir.appendingPathComponent("slot1.sav"))
        transport.injectedPullError = SwitchSyncError.ioFailed("An identical local copy should be reused without pull")
        let reusedPush = await model.pushLocalToSwitchNow(for: Fixtures.orbit, deviceID: devID)
        if case .succeeded = reusedPush {} else { Issue.record("Expected push after local start backup reuse, got \(reusedPush)") }
        #expect(transport.pushCount == 2)
        let backups = CloudSaveSyncCheck.listBackups(in: appFolder, slot: 1)
        let swBackup = try #require(backups.first(where: { SwitchSaveBackup.isAutoBackupName($0.name, side: "switch") }))
        #expect(swBackup.label.contains("(Switch"))
        #expect(try String(contentsOf: swBackup.url.appendingPathComponent("save/slot1.sav"), encoding: .utf8) == "switch-newer-progress")
    }

    /// CODE-08 + CODE-01 + CODE-13:
    /// 1) Task A returning after background/foreground launches task B must not clear B's handle and must preserve per-device auth state.
    /// 2) Missing row rejects manual conflict resolution (never allows nil).
    /// 3) 12 same-second backups sort numerically (2 < 10) in both listBackups and pruning.
    @MainActor @Test func foregroundGenerationProtectsNewHandlePreservesErrorsAndNumericBackupOrder() async throws {
        let box = try Sandbox()
        let appFolder = try box.giveAppData(Fixtures.orbit)
        try FileManager.default.createDirectory(at: appFolder.appendingPathComponent("save"), withIntermediateDirectories: true)
        try Data("ios-local".utf8).write(to: appFolder.appendingPathComponent("save/slot1.sav"))

        let cloudFolder = box.root.appendingPathComponent("icloud-gen", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudFolder, withIntermediateDirectories: true)

        let devID = "fedcba9876543210"
        let transport = StubIOSSwitchTransport()
        transport.discovered = [
            DiscoveredSwitch(
                deviceID: devID,
                deviceName: "Switch Gen",
                model: "Switch OLED",
                host: "192.168.1.99",
                tcpPort: 45872,
                runningTitle: "",
                generation: 1,
                paused: false
            )
        ]

        let shellSettings = ShellSettingsStore(defaults: TestDefaults.make("ios-switch-fg-gen"))
        var config = box.config()
        config.switchSyncTransport = transport
        config.switchForegroundSyncDebounce = 0
        let model = ShellHostModel(
            config: config,
            launcher: RecordingLauncher(),
            picker: FakePicker(url: cloudFolder),
            shellSettings: shellSettings
        )
        await model.pickCloudSavesNow(Fixtures.orbit)
        let err = await model.saveSwitchDeviceNow(
            deviceID: devID,
            name: "Switch Gen",
            host: "192.168.1.99",
            linkKeyHex: LinkKey.generateRandom().hexString
        )
        #expect(err == nil)

        func waitSemaphore(_ sem: DispatchSemaphore) async -> Bool {
            await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    cont.resume(returning: sem.wait(timeout: .now() + 10.0) == .success)
                }
            }
        }

        // 1. Block task A in detached sync, simulate background -> foreground starting task B
        let enteredA = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)
        transport.relayBarrier = (enteredA, releaseA)
        let taskA = try #require(model.handleWillEnterForegroundForSwitchSync())
        let waitedA = await waitSemaphore(enteredA)
        #expect(waitedA)

        // Enter background: invalidate generation and cancel A
        model.handleDidEnterBackgroundForSwitchSync()
        #expect(model.switchForegroundAutoSyncTask == nil)

        // Return to foreground and start task B (blocked in discoverHook), then release old task A
        let enteredB = DispatchSemaphore(value: 0)
        let releaseB = DispatchSemaphore(value: 0)
        transport.discoverHook = {
            enteredB.signal()
            _ = releaseB.wait(timeout: .now() + 5.0)
        }
        let taskB = try #require(model.handleWillEnterForegroundForSwitchSync())
        let waitedB = await waitSemaphore(enteredB)
        #expect(waitedB)

        // Release A and wait for completion: A must never clear B's handle
        releaseA.signal()
        await taskA.value
        #expect(model.switchForegroundAutoSyncTask != nil, "CODE-08: stale task A must not clear active task B handle")

        // Release B with injected auth error: confirm per-device error and auth state are preserved
        transport.injectedRelayError = SwitchSyncError.unauthorized("Key mismatch")
        releaseB.signal()
        await taskB.value
        #expect(model.switchForegroundAutoSyncTask == nil)
        #expect(model.switchLastErrorByDevice[devID] != nil)
        #expect(model.switchAuthFailureByDevice[devID] != nil)

        // 2. CODE-01: Missing row without expectedSnapshots rejects manual conflict choice with zero writes
        let callsBefore = transport.relayCalls.count
        model.switchAuthFailureByDevice.removeAll()
        model.switchRowsByGame.removeAll()
        let missingRowOutcome = await model.relaySyncSwitchWithCloudNow(
            for: Fixtures.orbit,
            deviceID: devID,
            preferSwitch: true,
            expectedSnapshots: nil
        )
        if case .failed = missingRowOutcome {} else {
            Issue.record("Expected failure when no UI row snapshot exists, got \(missingRowOutcome)")
        }
        #expect(transport.relayCalls.count == callsBefore)

        // 3. CODE-13: 12 same-second backups sort numerically (2 < 10) in iOS listBackups and pruning
        let sameDate = Date(timeIntervalSince1970: 1_798_500_000)
        for _ in 1...12 {
            _ = try CloudSaveSyncCheck.backupLocalSave(in: appFolder, slot: 1, now: sameDate, prune: false)
        }
        let listedBeforePrune = CloudSaveSyncCheck.listBackups(in: appFolder, slot: 1)
        #expect(listedBeforePrune.count == 12)
        #expect(listedBeforePrune.first?.name.hasSuffix(" local 12") == true)
        #expect(listedBeforePrune.last?.name.hasSuffix(" local") == true)

        CloudSaveSyncCheck.pruneBackups(
            in: CloudSaveSyncCheck.backupsRoot(in: appFolder, slot: 1),
            side: "local",
            protectedNames: []
        )
        let listedAfterPrune = CloudSaveSyncCheck.listBackups(in: appFolder, slot: 1)
        #expect(listedAfterPrune.count == 10)
        #expect(listedAfterPrune.contains(where: { $0.name.hasSuffix(" local 10") }))
        #expect(!listedAfterPrune.contains(where: { $0.name.hasSuffix(" local 2") }))
    }

    /// R2-02 + R2-05 + R2-07 deterministic regressions:
    /// 1) R2-02: Frozen `SwitchManualActionRequest` (version A) writes nothing when remote drifts to version B; offline never falls back to `lastHost`.
    /// 2) R2-05: Invalidation token after backgrounding returns true at write points with zero publish/push calls.
    /// 3) R2-07: iOS `applyChoice(.local)` does not prune historical 10 cloud backups until `pruneCloudBackupsAfterPublish` runs.
    @MainActor @Test func r202FrozenAuthRejectsDriftR205TokenBlocksWritesAndR207LocalChoiceDefersCloudPrune() async throws {
        let box = try Sandbox()
        let appFolder = try box.giveAppData(Fixtures.orbit)
        let localSave = appFolder.appendingPathComponent("save", isDirectory: true)
        try FileManager.default.createDirectory(at: localSave, withIntermediateDirectories: true)
        try Data("ios-local-v1".utf8).write(to: localSave.appendingPathComponent("slot.sav"))

        let remoteSave = box.root.appendingPathComponent("r202-switch/save", isDirectory: true)
        try FileManager.default.createDirectory(at: remoteSave, withIntermediateDirectories: true)
        try Data("switch-version-A".utf8).write(to: remoteSave.appendingPathComponent("slot.sav"))

        let cloudFolder = box.root.appendingPathComponent("r202-cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudFolder, withIntermediateDirectories: true)

        let devID = "1234567890abcdef"
        let transport = StubIOSSwitchTransport()
        transport.remoteSaveDir = remoteSave
        transport.discovered = [
            DiscoveredSwitch(
                deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
                host: "192.168.1.202", tcpPort: 45872, runningTitle: "", generation: 1, paused: false
            )
        ]

        let shellSettings = ShellSettingsStore(defaults: TestDefaults.make("ios-switch-r202-r205-r207"))
        var config = box.config()
        config.switchSyncTransport = transport
        config.switchForegroundSyncDebounce = 0
        let model = ShellHostModel(
            config: config,
            launcher: RecordingLauncher(),
            picker: FakePicker(url: cloudFolder),
            shellSettings: shellSettings
        )
        await model.pickCloudSavesNow(Fixtures.orbit)
        #expect(await model.saveSwitchDeviceNow(deviceID: devID, name: "Switch Lite", host: "192.168.1.202", linkKeyHex: LinkKey.generateRandom().hexString) == nil)
        await model.discoverSwitchesNow(timeout: 0.1)
        await model.refreshSwitchSavesNow(for: Fixtures.orbit)

        // 1) R2-02: Freeze immutable request (version A) before presenting the confirmation sheet
        let rowA = try #require(model.details.first(where: { $0.id == Fixtures.orbit })?.switchSaves.first(where: { $0.deviceID == devID }))
        let frozenPushReq = SwitchManualActionRequest.freeze(kind: .directPushToSwitch, from: rowA)

        // Remote Switch moves to version B during confirm -> frozen request rejects with pushCount == 0
        try Data("switch-version-B-drifted".utf8).write(to: remoteSave.appendingPathComponent("slot.sav"))
        let driftOutcome = await model.executeSwitchManualActionNow(for: Fixtures.orbit, request: frozenPushReq)
        if case .failed = driftOutcome {} else {
            Issue.record("R2-02: expected frozen direct push rejection after Switch version drift, got \(driftOutcome)")
        }
        #expect(transport.pushCount == 0)

        // Offline state (online record removed, lastHost retained) must never fall back to lastHost
        model.evaluateSwitchPresenceTimeouts(at: Date().addingTimeInterval(60), ttl: 11.0)
        let offlineOutcome = await model.executeSwitchManualActionNow(for: Fixtures.orbit, request: frozenPushReq)
        if case .failed = offlineOutcome {} else {
            Issue.record("R2-02: offline Switch must never fall back to lastHost for write")
        }
        #expect(transport.pushCount == 0)

        // 2) R2-05: Backgrounding invalidates generation while blocked -> abort token blocks commit (relayWritesCommitted == 0)
        await model.discoverSwitchesNow(timeout: 0.1)
        let fgEntered = DispatchSemaphore(value: 0)
        let fgRelease = DispatchSemaphore(value: 0)
        transport.relayBarrier = (fgEntered, fgRelease)
        let writesBefore = transport.relayWritesCommitted

        let fgTask = try #require(model.handleWillEnterForegroundForSwitchSync())
        #expect(await awaitSemaphore(fgEntered) == .success)

        // Background to invalidate generation and foreground state before releasing worker
        model.handleDidEnterBackgroundForSwitchSync()
        fgRelease.signal()
        await fgTask.value

        #expect(transport.observedAbortTokenInRelay?() == true)
        #expect(transport.relayWritesCommitted == writesBefore, "R2-05: invalidated foreground sync must execute 0 cloud publish/push writes")

        // 3) R2-07: With 10 existing cloud backups, applyChoice(.local) defers pruning until publish succeeds
        let backupsRoot = CloudSaveSyncCheck.backupsRoot(in: appFolder, slot: 1)
        try FileManager.default.createDirectory(at: backupsRoot, withIntermediateDirectories: true)
        for i in 1...10 {
            let dirName = String(format: "2026-01-%02d 10.00.00 cloud", i)
            let dir = backupsRoot.appendingPathComponent(dirName, isDirectory: true)
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("save"), withIntermediateDirectories: true)
            try Data("old-cloud-\(i)".utf8).write(to: dir.appendingPathComponent("save/slot.sav"))
        }

        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: Fixtures.orbit, slot: 1)
        let cloudStage = box.root.appendingPathComponent("r207-cloud-stage/save", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudStage, withIntermediateDirectories: true)
        try Data("cloud-v-current".utf8).write(to: cloudStage.appendingPathComponent("slot.sav"))
        let packedCloud = try #require(DMSyncArchive.packSave(save: cloudStage, titleID: Fixtures.orbit, device: "Mac", to: cloudFile, includeDevice: false))
        let localHash = try #require(CloudSaveSyncCheck.localSave(save: localSave)?.hash)
        #expect(CloudSaveSyncCheck.writeBase(save: localSave, hash: "00000000000000000000000000000000"))

        let report = CloudSaveSyncCheck.Report(
            outcome: .bothChanged,
            local: CloudSaveSyncCheck.Save(hash: localHash, saved: Date(), device: "iPhone"),
            baseHash: "00000000000000000000000000000000",
            cloud: CloudSaveSyncCheck.Save(hash: packedCloud.snapshot.hash, saved: Date(), device: "Mac"),
            cloudFileURL: cloudFile
        )
        let env = try CloudSaveSyncCheck.applyChoice(
            .local,
            report: report,
            appFolder: appFolder,
            slot: 1,
            now: Date(timeIntervalSince1970: 1_798_600_000)
        )
        #expect(env["DM_SAVE_SYNC_CHOICE"]?.hasPrefix("local:") == true)
        let cloudBackupsBeforePublish = CloudSaveSyncCheck.listBackups(in: appFolder, slot: 1).filter { $0.name.hasSuffix(" cloud") }
        #expect(cloudBackupsBeforePublish.count == 11, "R2-07: applyChoice(.local) must not prune old cloud backups before publish succeeds")
        #expect(cloudBackupsBeforePublish.contains(where: { $0.name == "2026-01-01 10.00.00 cloud" }))
        let newBackup = try #require(cloudBackupsBeforePublish.first(where: { !$0.name.hasPrefix("2026-01-") }))

        // Run deferred prune only after publish succeeds, pruning back to 10 while protecting the new backup
        CloudSaveSyncCheck.pruneCloudBackupsAfterPublish(in: appFolder, slot: 1, protectedNames: [newBackup.name])
        let cloudBackupsAfterPublish = CloudSaveSyncCheck.listBackups(in: appFolder, slot: 1).filter { $0.name.hasSuffix(" cloud") }
        #expect(cloudBackupsAfterPublish.count == 10)
        #expect(cloudBackupsAfterPublish.contains(where: { $0.name == newBackup.name }))
        #expect(!cloudBackupsAfterPublish.contains(where: { $0.name == "2026-01-01 10.00.00 cloud" }))
    }

    /// R3-01 + R3-05 regressions:
    /// 1) R3-01: Turning off `autoSyncSwitchOnForeground` immediately invalidates the active foreground token and blocks writes.
    /// 2) R3-05: `applyChoice(.local)` throws stale when a reported cloud save disappears during confirmation.
    /// 3) R3-05: End-to-end `playNow` -> `.useDevice` -> unpruned (11) -> engine publish + new `save.sync` ->
    ///    `reconcilePendingCloudPublishPruneNow()` prunes back to 10 while protecting the new backup.
    @MainActor @Test func r301AutoSyncToggleInvalidatesInFlightTokenAndR305CloudMissingRejectsAndProductionReconcilePrunes() async throws {
        let box = try Sandbox()
        let appFolder = try box.giveAppData(Fixtures.orbit)
        let localSave = appFolder.appendingPathComponent("save", isDirectory: true)
        try FileManager.default.createDirectory(at: localSave, withIntermediateDirectories: true)
        try Data("ios-local-r305".utf8).write(to: localSave.appendingPathComponent("slot.sav"))

        let remoteSave = box.root.appendingPathComponent("r301-switch/save", isDirectory: true)
        try FileManager.default.createDirectory(at: remoteSave, withIntermediateDirectories: true)
        try Data("switch-r301".utf8).write(to: remoteSave.appendingPathComponent("slot.sav"))

        let cloudFolder = box.root.appendingPathComponent("r305-cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudFolder, withIntermediateDirectories: true)

        let devID = "aaaa301030103010"
        let transport = StubIOSSwitchTransport()
        transport.remoteSaveDir = remoteSave
        transport.discovered = [
            DiscoveredSwitch(
                deviceID: devID, deviceName: "Switch R301", model: "Switch OLED",
                host: "192.168.1.210", tcpPort: 45872, runningTitle: "", generation: 1, paused: false
            )
        ]

        let shellSettings = ShellSettingsStore(defaults: TestDefaults.make("ios-switch-r301-r305"))
        var config = box.config()
        config.switchSyncTransport = transport
        config.switchForegroundSyncDebounce = 0
        let launcher = RecordingLauncher()
        let model = ShellHostModel(
            config: config,
            launcher: launcher,
            picker: FakePicker(url: cloudFolder),
            shellSettings: shellSettings
        )
        await model.pickCloudSavesNow(Fixtures.orbit)
        #expect(await model.saveSwitchDeviceNow(deviceID: devID, name: "Switch R301", host: "192.168.1.210", linkKeyHex: LinkKey.generateRandom().hexString) == nil)
        await model.discoverSwitchesNow(timeout: 0.1)

        // 1) R3-01: Disabling autoSyncSwitchOnForeground via UI action mid-transfer invalidates token with zero writes
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        transport.relayBarrier = (entered, release)
        let writesBefore = transport.relayWritesCommitted

        let task = try #require(model.handleWillEnterForegroundForSwitchSync())
        #expect(await awaitSemaphore(entered) == .success)

        // Simulate turning off the settings toggle
        shellSettings.storeAutoSyncSwitchOnForeground(false)
        model.actions.onAutoSyncSwitchChanged?(false)
        release.signal()
        await task.value

        #expect(transport.observedAbortTokenInRelay?() == true)
        #expect(transport.relayWritesCommitted == writesBefore, "R3-01: disabling autoSyncSwitchOnForeground must abort in-flight sync with 0 writes")

        // 2) R3-05: applyChoice(.local) throws stale when the reported cloud file disappears on disk
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: Fixtures.orbit, slot: 1)
        let localHash = try #require(CloudSaveSyncCheck.localSave(save: localSave)?.hash)
        let missingCloudReport = CloudSaveSyncCheck.Report(
            outcome: .bothChanged,
            local: CloudSaveSyncCheck.Save(hash: localHash, saved: Date(), device: "iPhone"),
            baseHash: "00000000000000000000000000000000",
            cloud: CloudSaveSyncCheck.Save(hash: "11111111111111111111111111111111", saved: Date(), device: "Mac"),
            cloudFileURL: cloudFile
        )
        var threwMissing = false
        do {
            _ = try CloudSaveSyncCheck.applyChoice(.local, report: missingCloudReport, appFolder: appFolder, slot: 1)
        } catch {
            threwMissing = true
        }
        #expect(threwMissing, "R3-05: applyChoice(.local) must fail as stale when expected cloud archive disappeared")

        // 3) R3-05: End-to-end playNow -> .useDevice -> deferred prune -> engine publish -> prune back to 10
        let backupsRoot = CloudSaveSyncCheck.backupsRoot(in: appFolder, slot: 1)
        try FileManager.default.createDirectory(at: backupsRoot, withIntermediateDirectories: true)
        for i in 1...10 {
            let dirName = String(format: "2026-01-%02d 10.00.00 cloud", i)
            let dir = backupsRoot.appendingPathComponent(dirName, isDirectory: true)
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("save"), withIntermediateDirectories: true)
            try Data("old-cloud-\(i)".utf8).write(to: dir.appendingPathComponent("save/slot.sav"))
        }

        let cloudStage = box.root.appendingPathComponent("r305-cloud-stage/save", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudStage, withIntermediateDirectories: true)
        try Data("cloud-conflict-old".utf8).write(to: cloudStage.appendingPathComponent("slot.sav"))
        _ = try #require(DMSyncArchive.packSave(save: cloudStage, titleID: Fixtures.orbit, device: "Mac", to: cloudFile, includeDevice: false))
        #expect(CloudSaveSyncCheck.writeBase(save: localSave, hash: "00000000000000000000000000000000"))

        await model.playNow(Fixtures.orbit)
        #expect(model.cloudConflict != nil)
        await model.resolveCloudConflictNow(.useDevice)
        #expect(launcher.launched.count == 1)

        // Engine has not published yet, so reconcile must keep all 11 backups
        await model.reconcilePendingCloudPublishPruneNow()
        let beforeEnginePublish = CloudSaveSyncCheck.listBackups(in: appFolder, slot: 1).filter { $0.name.hasSuffix(" cloud") }
        #expect(beforeEnginePublish.count == 11)
        let createdBackup = try #require(beforeEnginePublish.first(where: { !$0.name.hasPrefix("2026-01-") }))

        // Simulate engine publishing the local save and updating save.sync baseline
        let published = try #require(DMSyncArchive.writeAtomically(save: localSave, titleID: Fixtures.orbit, device: "iPhone", to: cloudFile, includeDevice: true))
        let publishedHash = try #require(published.snapshot.hash)
        #expect(CloudSaveSyncCheck.writeBase(save: localSave, hash: publishedHash))

        // Returning to library verifies publish, prunes back to 10, protects the new backup, and removes oldest 2026-01-01
        await model.reconcilePendingCloudPublishPruneNow()
        let afterEnginePublish = CloudSaveSyncCheck.listBackups(in: appFolder, slot: 1).filter { $0.name.hasSuffix(" cloud") }
        #expect(afterEnginePublish.count == 10)
        #expect(afterEnginePublish.contains(where: { $0.name == createdBackup.name }))
        #expect(!afterEnginePublish.contains(where: { $0.name == "2026-01-01 10.00.00 cloud" }))
    }

    /// Multi-device sync regressions:
    /// 1) Without iCloud, consumes `Documents/.nxsync-seed.json`, imports Switch Lite, deletes seed, and starts discovery.
    /// 2) Corrupt seed never wipes local paired devices.
    /// 3) With iCloud, merges `nxsync-devices.json` with tombstones without overwriting local hotspot IP.
    /// 4) `SwitchDeviceSummary.maskedLinkKey` stays masked while `actions.onCopySwitchLinkKey` writes the full key.
    @MainActor @Test func iosDeviceSeedAndCloudManifestSyncAndCopyKey() async throws {
        let box = try Sandbox()
        _ = try box.giveAppData(Fixtures.orbit)
        let docsRoot = box.appData.deletingLastPathComponent()
        let seedURL = SwitchSyncedDeviceManifest.iosSeedURL(in: docsRoot)

        let devA = "1122334455667788"
        let keyA = String(LinkKey.generateRandom().hexString.dropLast(4)) + "abcd"
        let t1 = Date(timeIntervalSince1970: 1_800_020_000)
        let seedManifest = SwitchSyncedDeviceManifest(devices: [
            SwitchSyncedDeviceEntry(
                deviceID: devA,
                name: "Travel Switch",
                model: "Switch Lite",
                linkKeyHex: keyA,
                selectedUserID: "abcdef0123456789abcdef0123456789",
                selectedUserName: "Klaus",
                updatedAt: t1
            )
        ])
        _ = try SwitchDeviceManifestSync.writeManifestFile(seedManifest, to: seedURL)

        let transport = StubIOSSwitchTransport()
        transport.discovered = [
            DiscoveredSwitch(
                deviceID: devA,
                deviceName: "Switch Lite",
                model: "Switch Lite",
                host: "172.20.10.3",
                tcpPort: 45872,
                runningTitle: "",
                generation: 2,
                paused: false
            )
        ]

        var copiedText: String?
        let shellSettings = ShellSettingsStore(defaults: TestDefaults.make("ios-switch-devsync"))
        var config = box.config()
        config.switchSyncTransport = transport
        config.now = { t1 }
        config.copyToPasteboard = { text in copiedText = text }

        let cloudDir = box.root.appendingPathComponent("ios-icloud-devsync", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudDir, withIntermediateDirectories: true)

        let model = ShellHostModel(
            config: config,
            launcher: RecordingLauncher(),
            picker: FakePicker(url: cloudDir),
            shellSettings: shellSettings
        )

        // 1) No-iCloud flow: consume seed, import Switch Lite, delete seed, discover hotspot IP
        _ = await model.syncSwitchDevicesNow(triggerDiscoveryOnImport: true)
        #expect(!FileManager.default.fileExists(atPath: seedURL.path), "Seed must be removed after successful import")
        #expect(model.switchDevices.count == 1)
        let imported = try #require(model.switchDevices.first)
        #expect(imported.deviceID == devA)
        #expect(imported.linkKeyHex == keyA)
        #expect(imported.maskedLinkKey == "•••• •••• \(keyA.suffix(4).uppercased())")
        #expect(imported.host == "172.20.10.3")
        #expect(imported.isOnline == true)
        let registry = try model.switchDeviceRegistry()
        #expect(imported.name == "Travel Switch")
        #expect(registry.device(id: devA)?.deviceName == "Travel Switch")

        let renameError = await model.saveSwitchDeviceNow(deviceID: devA, name: "My Switch",
                                                             host: "172.20.10.3", linkKeyHex: keyA)
        #expect(renameError == nil)
        await model.discoverSwitchesNow(timeout: 0)
        var beacon = try #require(transport.discovered.first)
        beacon.generation += 1
        model.handleIncomingSwitchBeacon(beacon)
        #expect(registry.device(id: devA)?.deviceName == "My Switch")
        #expect(registry.device(id: devA)?.lastGeneration == beacon.generation)
        #expect(model.switchDevices.first?.name == "My Switch")

        // Verify copy-key callback receives the full key
        model.actions.onCopySwitchLinkKey?(imported.linkKeyHex)
        #expect(copiedText == keyA)

        // 2) Corrupt seed never clears paired devices
        try Data("{corrupt".utf8).write(to: seedURL)
        _ = await model.syncSwitchDevicesNow(triggerDiscoveryOnImport: false)
        #expect(model.switchDevices.count == 1)
        try? FileManager.default.removeItem(at: seedURL)

        // 3) Bind global iCloud folder with devB already in cloud -> merges both while preserving devA hotspot IP 172.20.10.3
        let devB = "9988776655443322"
        let keyB = LinkKey.generateRandom().hexString
        let cloudURL = SwitchSyncedDeviceManifest.cloudFileURL(in: cloudDir)
        let remoteManifest = SwitchSyncedDeviceManifest(devices: [
            SwitchSyncedDeviceEntry(
                deviceID: devB,
                name: "Switch OLED",
                model: "Switch OLED",
                linkKeyHex: keyB,
                updatedAt: t1.addingTimeInterval(30)
            )
        ])
        _ = try SwitchDeviceManifestSync.writeManifestFile(remoteManifest, to: cloudURL)

        await model.pickShellCloudNow()
        #expect(Set(model.switchDevices.map(\.deviceID)) == [devA, devB])
        #expect(model.switchDevices.first(where: { $0.deviceID == devA })?.host == "172.20.10.3")

        // Cloud file now holds merged A and B without hotspot IP
        let cloudAfter = try String(contentsOf: cloudURL, encoding: .utf8)
        #expect(!cloudAfter.contains("172.20.10.3"))
        let decodedCloud = try SwitchDeviceManifestSync.decodeManifest(Data(cloudAfter.utf8))
        #expect(Set(decodedCloud.devices.map(\.deviceID)) == [devA, devB])
    }

    @MainActor @Test func deferredCloudManifestRetriesWithoutReturningToForeground() async throws {
        let box = try Sandbox()
        let cloud = box.root.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let manifest = SwitchSyncedDeviceManifest.cloudFileURL(in: cloud)
        let placeholder = DMSyncArchive.iCloudPlaceholderURL(for: manifest)
        try Data().write(to: placeholder)
        var config = box.config()
        config.switchSyncTransport = StubIOSSwitchTransport()
        let model = ShellHostModel(config: config, launcher: RecordingLauncher(), picker: FakePicker(url: cloud),
                                   shellSettings: ShellSettingsStore(defaults: TestDefaults.make("ios-placeholder-retry")))

        await model.pickShellCloudNow()
        #expect(model.switchDevices.isEmpty)
        let entry = SwitchSyncedDeviceEntry(deviceID: "1122334455667788", name: "Downloaded Switch",
                                            linkKeyHex: LinkKey.generateRandom().hexString, updatedAt: Date())
        try SwitchDeviceManifestSync.writeManifestFile(.init(devices: [entry]), to: manifest)
        try FileManager.default.removeItem(at: placeholder)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while model.switchDevices.isEmpty && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.switchDevices.map(\.deviceID) == [entry.deviceID])
    }

    @MainActor @Test func repeatedInstallSeedFromLegacyMacPreservesLocalRenameAndDeletionWithoutCloud() async throws {
        struct LegacyRegistry: Encodable {
            let version = 1
            let devices: [SwitchDeviceRecord]
        }

        let box = try Sandbox()
        let renamedID = "1122334455667788"
        let deletedID = "9988776655443322"
        let renamedKey = LinkKey.generateRandom().hexString
        let uid = "abcdef0123456789abcdef0123456789"
        let macRoot = box.root.appendingPathComponent("mac-registry", isDirectory: true)
        let mac = try SwitchDeviceRegistry(rootDirectory: macRoot)
        let legacy = LegacyRegistry(devices: [
            .init(deviceID: renamedID, deviceName: "Switch A", model: "Switch", linkKeyHex: renamedKey,
                  preferredUserUID: uid, preferredUserName: "Player A"),
            .init(deviceID: deletedID, deviceName: "Switch B", model: "Switch", linkKeyHex: LinkKey.generateRandom().hexString)
        ])
        try JSONEncoder().encode(legacy).write(to: mac.registryFileURL)

        var config = box.config()
        config.switchSyncTransport = StubIOSSwitchTransport()
        let model = ShellHostModel(config: config, launcher: RecordingLauncher(),
                                   shellSettings: ShellSettingsStore(defaults: TestDefaults.make("ios-legacy-seed")))
        let seed = SwitchSyncedDeviceManifest.iosSeedURL(in: model.switchSyncRootDirectory)
        let firstExport = mac.exportSyncedManifest(now: Date().addingTimeInterval(-120))
        try SwitchDeviceManifestSync.writeManifestFile(firstExport, to: seed)
        _ = await model.syncSwitchDevicesNow(triggerDiscoveryOnImport: false)
        #expect(Set(model.switchDevices.map(\.deviceID)) == [renamedID, deletedID])

        #expect(await model.saveSwitchDeviceNow(deviceID: renamedID, name: "Phone name", host: "", linkKeyHex: renamedKey) == nil)
        await model.removeSwitchDeviceNow(deviceID: deletedID)

        let reopenedMac = try SwitchDeviceRegistry(rootDirectory: macRoot)
        let secondExport = reopenedMac.exportSyncedManifest(now: Date().addingTimeInterval(120))
        #expect(firstExport.devices.map(\.updatedAt) == secondExport.devices.map(\.updatedAt))
        try SwitchDeviceManifestSync.writeManifestFile(secondExport, to: seed)
        _ = await model.syncSwitchDevicesNow(triggerDiscoveryOnImport: false)

        #expect(model.resolvedCloudFoldersForDeviceSync().isEmpty)
        #expect(model.switchDevices.map(\.name) == ["Phone name"])
        let iphone = try model.switchDeviceRegistry()
        #expect(iphone.device(id: renamedID)?.preferredUserUID == uid)
        #expect(iphone.device(id: renamedID)?.preferredUserName == "Player A")
        #expect(iphone.allTombstones()[deletedID] != nil)
    }

    @MainActor @Test func refreshPublishesPinnedUserToCloudWithoutAnotherDeviceEdit() async throws {
        let box = try Sandbox()
        try box.giveAppData(Fixtures.orbit)
        let cloud = box.root.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let transport = StubIOSSwitchTransport()
        let uid = "1234567890abcdef1234567890abcdef"
        transport.resolvedUserUID = uid
        var config = box.config()
        config.switchSyncTransport = transport
        let model = ShellHostModel(config: config, launcher: RecordingLauncher(), picker: FakePicker(url: cloud),
                                   shellSettings: ShellSettingsStore(defaults: TestDefaults.make("ios-pin-uid")))
        await model.pickShellCloudNow()
        let device = "1122334455667788"
        #expect(await model.saveSwitchDeviceNow(deviceID: device, name: "Switch", host: "192.0.2.10",
                                                linkKeyHex: LinkKey.generateRandom().hexString) == nil)
        let manifest = SwitchSyncedDeviceManifest.cloudFileURL(in: cloud)
        func cloudUID() -> String? {
            (try? SwitchDeviceManifestSync.decodeManifest(Data(contentsOf: manifest)))?.devices.first?.selectedUserID
        }
        #expect(cloudUID() == nil)
        await model.refreshSwitchSavesNow(for: Fixtures.orbit)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while cloudUID() == nil && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(cloudUID() == uid)
    }

    /// Regression: iOS foreground detects Switch game exits (`runningTitle: <TID> -> ""`) and idle `generation` bumps,
    /// debouncing safe `.bidirectional` sync to iCloud without re-triggering on duplicate heartbeats.
    @MainActor @Test func foregroundBeaconGameExitAndIdleGenerationBumpTriggerAutoBidirectionalSync() async throws {
        let box = try Sandbox()
        _ = try box.giveAppData(Fixtures.orbit)
        let cloudFolder = box.root.appendingPathComponent("beacon-auto-cloud", isDirectory: true)
        let remoteSave = box.root.appendingPathComponent("beacon-auto-switch/save", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remoteSave, withIntermediateDirectories: true)
        try Data("switch-v1-after-exit".utf8).write(to: remoteSave.appendingPathComponent("slot.sav"))

        let devID = "91711d68b265b52a"
        let transport = StubIOSSwitchTransport()
        transport.remoteSaveDir = remoteSave

        let shellSettings = ShellSettingsStore(defaults: TestDefaults.make("ios-beacon-autosync"))
        var config = box.config()
        config.switchSyncTransport = transport
        config.switchForegroundSyncDebounce = 0
        config.switchBeaconSyncDebounce = 0.05

        let model = ShellHostModel(
            config: config,
            launcher: RecordingLauncher(),
            picker: FakePicker(url: cloudFolder),
            shellSettings: shellSettings
        )
        await model.pickCloudSavesNow(Fixtures.orbit)
        #expect(await model.saveSwitchDeviceNow(
            deviceID: devID,
            name: "Switch Lite",
            host: "172.20.10.6",
            linkKeyHex: LinkKey.generateRandom().hexString
        ) == nil)

        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: Fixtures.orbit, slot: 1)
        #expect(!FileManager.default.fileExists(atPath: cloudFile.path))

        // 1) Beacon showing an active game does not trigger sync
        model.handleIncomingSwitchBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "172.20.10.6", tcpPort: 45872, runningTitle: Fixtures.orbit, generation: 10, paused: false
        ))
        try await Task.sleep(for: .milliseconds(120))
        #expect(transport.relayWritesCommitted == 0)

        // 2) Game exit transition (runningTitle -> "") debounces and pulls to iCloud
        model.handleIncomingSwitchBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "172.20.10.6", tcpPort: 45872, runningTitle: "", generation: 10, paused: false
        ))
        let clock = ContinuousClock()
        var deadline = clock.now + .seconds(3)
        while transport.relayWritesCommitted < 1 && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(transport.relayWritesCommitted == 1, "Exiting a game on Switch must auto-sync to iCloud while iOS app is in foreground")
        let firstCloudHash = try #require(DMSyncArchive.readArchive(at: cloudFile, into: nil)?.snapshot.hash)

        // 3) Duplicate unchanged idle heartbeats do not trigger new syncs
        for _ in 0..<4 {
            model.handleIncomingSwitchBeacon(DiscoveredSwitch(
                deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
                host: "172.20.10.6", tcpPort: 45872, runningTitle: "", generation: 10, paused: false
            ))
        }
        try await Task.sleep(for: .milliseconds(150))
        #expect(transport.relayWritesCommitted == 1)

        // 4) Idle generation bump (Switch produced v2, gen 10 -> 12) debounces and pulls to iCloud
        try Data("switch-v2-after-gen-bump".utf8).write(to: remoteSave.appendingPathComponent("slot.sav"))
        model.handleIncomingSwitchBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "172.20.10.6", tcpPort: 45872, runningTitle: "", generation: 12, paused: false
        ))
        deadline = clock.now + .seconds(3)
        while transport.relayWritesCommitted < 2 && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(transport.relayWritesCommitted == 2, "Idle generation bump must auto-sync new Switch save to iCloud")
        let secondCloudHash = try #require(DMSyncArchive.readArchive(at: cloudFile, into: nil)?.snapshot.hash)
        #expect(secondCloudHash != firstCloudHash)
    }

    @Test @MainActor func exitAndIdleBumpsTargetOnlyThePlayedGameAndItsDevice() async throws {
        let box = try Sandbox()
        for id in [Fixtures.orbit, Fixtures.chain] { _ = try box.giveAppData(id) }
        let cloud = box.root.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let transport = StubIOSSwitchTransport()
        var config = box.config()
        config.switchSyncTransport = transport
        config.switchBeaconSyncDebounce = 0
        let model = ShellHostModel(config: config, launcher: RecordingLauncher(), picker: FakePicker(url: cloud),
                                   shellSettings: ShellSettingsStore(defaults: TestDefaults.make("targeted-exit")))
        await model.pickCloudSavesNow(Fixtures.orbit)
        await model.pickCloudSavesNow(Fixtures.chain)
        let first = "aaaaaaaaaaaaaaaa", other = "bbbbbbbbbbbbbbbb"
        for id in [first, other] {
            #expect(await model.saveSwitchDeviceNow(deviceID: id, name: "Mine", host: "172.20.10.6",
                                                   linkKeyHex: LinkKey.generateRandom().hexString) == nil)
        }
        var item = DiscoveredSwitch(deviceID: other, deviceName: "Switch", model: "Switch",
                                    host: "172.20.10.7", tcpPort: 45872, runningTitle: "", generation: 0, paused: false)
        model.handleIncomingSwitchBeacon(item)
        item.deviceID = first
        item.runningTitle = Fixtures.orbit
        model.handleIncomingSwitchBeacon(item)
        item.runningTitle = ""
        item.generation = 1
        item.host = "192.168.1.33"
        model.handleIncomingSwitchBeacon(item)
        await model.switchBeaconAutoSyncTask?.value
        #expect(transport.relayCalls.map(\.titleID) == [Fixtures.orbit])
        #expect(transport.relayCalls.map(\.deviceID) == [first])
        item.generation = 2
        model.handleIncomingSwitchBeacon(item)
        for _ in 0..<30 { model.handleIncomingSwitchBeacon(item) }
        await model.switchBeaconAutoSyncTask?.value
        #expect(transport.relayCalls.map(\.titleID) == [Fixtures.orbit, Fixtures.orbit, Fixtures.chain])
        #expect(transport.relayCalls.map(\.deviceID) == [first, first, first])
        #expect(model.switchDeviceRecords.first { $0.deviceID == first }?.lastHost == item.host)
        item.deviceID = other
        item.generation = 8
        model.handleIncomingSwitchBeacon(item)
        await model.switchBeaconAutoSyncTask?.value
        #expect(transport.relayCalls.suffix(2).map(\.deviceID) == [other, other])
    }

    @Test @MainActor func pausedExitSurvivesSleepAndOldQueryCannotReplaceNewEndpoint() async throws {
        let box = try Sandbox()
        _ = try box.giveAppData(Fixtures.orbit)
        let cloud = box.root.appendingPathComponent("cloud")
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let transport = StubIOSSwitchTransport()
        var config = box.config()
        config.switchSyncTransport = transport
        config.switchBeaconSyncDebounce = 0
        let model = ShellHostModel(config: config, launcher: RecordingLauncher(), picker: FakePicker(url: cloud),
                                   shellSettings: ShellSettingsStore(defaults: TestDefaults.make("paused-exit")))
        await model.pickCloudSavesNow(Fixtures.orbit)
        let id = "aaaa1111aaaa1111"
        #expect(await model.saveSwitchDeviceNow(deviceID: id, name: "Mine", host: "172.20.10.8",
                                               linkKeyHex: LinkKey.generateRandom().hexString) == nil)
        var item = DiscoveredSwitch(deviceID: id, deviceName: "Switch", model: "Switch",
                                    host: "172.20.10.8", tcpPort: 45872, runningTitle: Fixtures.orbit,
                                    generation: 3, paused: false)
        model.handleIncomingSwitchBeacon(item)
        item.paused = true
        item.runningTitle = ""
        model.handleIncomingSwitchBeacon(item)
        #expect(model.switchBeaconAutoSyncTask == nil)
        model.markSwitchDeviceOffline(deviceID: id)
        item.paused = false
        model.handleIncomingSwitchBeacon(item)
        await model.switchBeaconAutoSyncTask?.value
        #expect(transport.relayCalls.map(\.titleID) == [Fixtures.orbit])

        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        transport.queryBarrier = (entered, release)
        let query = Task { await model.refreshSwitchSavesNow(for: Fixtures.orbit) }
        #expect(await awaitSemaphore(entered, timeout: 2) == .success)
        item.host = "192.168.1.10"
        item.tcpPort = 45874
        item.runningTitle = Fixtures.chain
        model.handleIncomingSwitchBeacon(item)
        release.signal()
        await query.value
        #expect(model.onlineSwitchByID[id]?.host == item.host)
        #expect(model.onlineSwitchByID[id]?.activeTitle == Fixtures.chain)
        model.handleDidEnterBackgroundForSwitchSync()
        item.host = "192.168.1.11"
        model.handleIncomingSwitchBeacon(item)
        #expect(model.onlineSwitchByID[id]?.host == "192.168.1.10")
    }

    @Test @MainActor func multiDeviceRefreshKeepsHealthyDeviceWhenOtherDeviceChangesMidFlight() async throws {
        let box = try Sandbox()
        _ = try box.giveAppData(Fixtures.orbit)
        let remoteDir = box.root.appendingPathComponent("remote-save", isDirectory: true)
        try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)
        try Data("v1".utf8).write(to: remoteDir.appendingPathComponent("slot.sav"))
        let transport = StubIOSSwitchTransport()
        transport.remoteSaveDir = remoteDir
        var config = box.config()
        config.switchSyncTransport = transport
        let model = ShellHostModel(config: config, launcher: RecordingLauncher(), picker: FakePicker(url: box.root),
                                   shellSettings: ShellSettingsStore(defaults: TestDefaults.make("multi-dev-refresh")))
        let devA = "aaaa1111aaaa1111"
        let devB = "bbbb2222bbbb2222"
        #expect(await model.saveSwitchDeviceNow(deviceID: devA, name: "Switch A", host: "192.168.1.10",
                                               linkKeyHex: LinkKey.generateRandom().hexString) == nil)
        #expect(await model.saveSwitchDeviceNow(deviceID: devB, name: "Switch B", host: "172.20.10.6",
                                               linkKeyHex: LinkKey.generateRandom().hexString) == nil)
        let itemA = DiscoveredSwitch(deviceID: devA, deviceName: "Switch A", model: "Switch OLED",
                                     host: "192.168.1.10", tcpPort: 45872, runningTitle: "", generation: 2, paused: false)
        var itemB = DiscoveredSwitch(deviceID: devB, deviceName: "Switch B", model: "Switch Lite",
                                     host: "172.20.10.6", tcpPort: 45872, runningTitle: "", generation: 2, paused: false)
        model.handleIncomingSwitchBeacon(itemA)
        model.handleIncomingSwitchBeacon(itemB)

        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        transport.queryBarrierByDevice[devA] = (entered, release)
        let query = Task { await model.refreshSwitchSavesNow(for: Fixtures.orbit) }
        #expect(await awaitSemaphore(entered, timeout: 2) == .success)
        itemB.host = "192.168.1.99"
        itemB.tcpPort = 45874
        model.handleIncomingSwitchBeacon(itemB)
        release.signal()
        await query.value

        let rowA = try #require(model.switchRows(for: Fixtures.orbit).first(where: { $0.deviceID == devA }))
        #expect(rowA.isOnline)
        #expect(rowA.isFreshQuery)
        #expect(model.onlineSwitchByID[devB]?.host == "192.168.1.99")
        #expect(model.onlineSwitchByID[devB]?.tcpPort == 45874)
    }

    @Test @MainActor func offlineReconnectWithHigherGenerationSyncsNonLastPlayedGame() async throws {
        let box = try Sandbox()
        for id in [Fixtures.orbit, Fixtures.chain] { _ = try box.giveAppData(id) }
        let cloud = box.root.appendingPathComponent("reconnect-cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let transport = StubIOSSwitchTransport()
        var config = box.config()
        config.switchSyncTransport = transport
        config.switchBeaconSyncDebounce = 0
        let model = ShellHostModel(config: config, launcher: RecordingLauncher(), picker: FakePicker(url: cloud),
                                   shellSettings: ShellSettingsStore(defaults: TestDefaults.make("offline-reconnect-gen")))
        await model.pickCloudSavesNow(Fixtures.orbit)
        await model.pickCloudSavesNow(Fixtures.chain)
        let id = "cccc3333cccc3333"
        #expect(await model.saveSwitchDeviceNow(deviceID: id, name: "Mine", host: "192.168.1.40",
                                               linkKeyHex: LinkKey.generateRandom().hexString) == nil)
        var item = DiscoveredSwitch(deviceID: id, deviceName: "Switch", model: "Switch",
                                    host: "192.168.1.40", tcpPort: 45872, runningTitle: Fixtures.orbit,
                                    generation: 1, paused: false)
        model.handleIncomingSwitchBeacon(item)
        item.runningTitle = ""
        item.generation = 2
        model.handleIncomingSwitchBeacon(item)
        await model.switchBeaconAutoSyncTask?.value
        #expect(transport.relayCalls.map(\.titleID) == [Fixtures.orbit], "Observed exit stays targeted")

        // Simulate offline TTL expiration while the user plays another game (Fixtures.chain) on Switch.
        model.markSwitchDeviceOffline(deviceID: id)
        transport.relayCalls.removeAll()
        item.generation = 5
        model.handleIncomingSwitchBeacon(item)
        await model.switchBeaconAutoSyncTask?.value
        #expect(transport.relayCalls.map(\.titleID) == [Fixtures.orbit, Fixtures.chain],
                "Reconnect with bumped persisted generation must prioritize lastPlayed and include other cloud games")
        #expect(transport.relayCalls.map(\.deviceID) == [id, id])
    }

    @Test @MainActor func deletedSwitchReappearsInNearbyListAndCanBeRenamedAndShowsIntuitiveTags() async throws {
        let box = try Sandbox()
        var config = box.config()
        let transport = StubIOSSwitchTransport()
        config.switchSyncTransport = transport
        let model = ShellHostModel(
            config: config,
            launcher: RecordingLauncher(),
            picker: FakePicker(url: box.root),
            shellSettings: ShellSettingsStore(defaults: TestDefaults.make("ios-nearby-repair"))
        )
        let id = "dddd4444dddd4444"
        let keyHex = LinkKey.generateRandom().hexString
        #expect(await model.saveSwitchDeviceNow(deviceID: id, name: "Bedroom Switch", host: "172.20.10.5", linkKeyHex: keyHex) == nil)
        #expect(model.switchDevices.count == 1)

        // Rename updates summary and registry
        #expect(await model.renameSwitchDeviceNow(deviceID: id, newName: "Dock Switch") == nil)
        #expect(model.switchDevices.first?.name == "Dock Switch")

        // Remove creates tombstone, then receiving a beacon must place it in nearbySwitches so user can re-pair
        await model.removeSwitchDeviceNow(deviceID: id)
        #expect(model.switchDevices.isEmpty)
        let reg = try model.switchDeviceRegistry()
        #expect(reg.allTombstones()[id] != nil)

        let beacon = DiscoveredSwitch(
            deviceID: id,
            deviceName: "Switch OLED",
            model: "Switch OLED",
            host: "172.20.10.6",
            tcpPort: 45872,
            runningTitle: "",
            generation: 3,
            paused: false
        )
        model.handleIncomingSwitchBeacon(beacon)
        #expect(model.nearbySwitches.count == 1)
        #expect(model.nearbySwitches.first?.deviceID == id)
        #expect(model.nearbySwitches.first?.host == "172.20.10.6")

        // Intuitive tags never contain relative pairwise comparison jargon
        #expect(SwitchSaveConsistencyTag.synced.localizedLabel == ShellStrings.text("Latest"))
        #expect(SwitchSaveConsistencyTag.localOrCloudNewer.localizedLabel == ShellStrings.text("Older save"))
        #expect(SwitchSaveConsistencyTag.conflict.localizedLabel == ShellStrings.text("Conflict"))
        #expect(SwitchSaveConsistencyTag.noSave.localizedLabel == ShellStrings.text("No save"))
        #expect(ShellSwitchSettingsDetailView.formatPinSpaced("123456") == "123 456")
    }

    @Test @MainActor func cloudTombstoneRemovalPublishesUserNotice() async throws {
        let box = try Sandbox()
        let cloud = box.root.appendingPathComponent("tomb-cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        _ = try box.giveAppData(Fixtures.orbit)
        let model = ShellHostModel(
            config: box.config(),
            launcher: RecordingLauncher(),
            picker: FakePicker(url: cloud),
            shellSettings: ShellSettingsStore(defaults: TestDefaults.make("ios-tomb-notice"))
        )
        await model.pickCloudSavesNow(Fixtures.orbit)
        let id = "eeee5555eeee5555"
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        #expect(await model.saveSwitchDeviceNow(deviceID: id, name: "Living Switch", host: "192.168.1.33", linkKeyHex: LinkKey.generateRandom().hexString) == nil)
        #expect(model.switchDevices.count == 1)

        // Write a newer remote tombstone into cloud nxsync-devices.json
        let manifest = SwitchSyncedDeviceManifest(
            schemaVersion: SwitchSyncedDeviceManifest.currentSchemaVersion,
            devices: [],
            tombstones: [SwitchSyncedDeviceTombstone(deviceID: id, deletedAt: Date().addingTimeInterval(600))]
        )
        _ = t0
        try SwitchDeviceManifestSync.writeManifestFile(manifest, to: SwitchSyncedDeviceManifest.cloudFileURL(in: cloud))

        await model.syncSwitchDevicesNow(triggerDiscoveryOnImport: false)
        #expect(model.switchDevices.isEmpty)
        let noticeText = try #require(model.notice)
        #expect(noticeText.contains("Living Switch"))
    }

    @Test @MainActor func v2PairingValidatesDeviceIDAndPreservesModelAndPort() async throws {
        final class FakePairingTransport: ShellSwitchSyncTransport, @unchecked Sendable {
            let serverSK = Curve25519.KeyAgreement.PrivateKey()
            let deviceID: String
            let model: String
            let port: UInt16
            let linkKeyHex: String
            var overrideApprovedDeviceID: String?
            var lastClientPK: Data?
            var lastTH: Data?

            init(deviceID: String, model: String, port: UInt16, linkKeyHex: String) {
                self.deviceID = deviceID
                self.model = model
                self.port = port
                self.linkKeyHex = linkKeyHex
            }

            func discover(knownHosts: [String], timeout: TimeInterval) -> [DiscoveredSwitch] { [] }
            func queryTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool) throws -> (QuerySavesResponse, SaveStatusItem) {
                throw SwitchSyncError.protocolError("unused")
            }
            func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, to destinationURL: URL) throws -> (DMSyncArchiveResult, PullSaveDone) {
                throw SwitchSyncError.protocolError("unused")
            }
            func pushTitle(device: SwitchDeviceRecord, host: String, titleID: String, archiveURL: URL, expectedHash: String, includeDevice: Bool) throws -> PushSaveOK {
                throw SwitchSyncError.protocolError("unused")
            }
            func relaySyncWithCloud(device: SwitchDeviceRecord, host: String, titleID: String, registry: SwitchDeviceRegistry, cloudFolder: URL, slot: Int, includeDevice: Bool, resolution: SwitchSyncConflictResolution?, expectedSnapshots: SwitchSyncExpectedSnapshots?, authorization: SwitchManualWriteAuthorization?, directionPolicy: SwitchSyncDirectionPolicy, backupHooks: SwitchSyncBackupHooks?) throws -> SwitchTitleSyncOutcome {
                throw SwitchSyncError.protocolError("unused")
            }

            func requestPairing(host: String, port: UInt16, clientName: String, clientPlatform: String, requestID: String, clientPubkeyHex: String) throws -> PairRequestResponse {
                let cpk = try #require(LinkAuth.data(fromHex: clientPubkeyHex))
                lastClientPK = cpk
                lastTH = PairingCrypto.computeTranscriptHash(
                    requestID: requestID,
                    deviceID: deviceID,
                    clientPublicKey: cpk,
                    serverPublicKey: serverSK.publicKey.rawRepresentation,
                    clientName: clientName,
                    clientPlatform: clientPlatform
                )
                return PairRequestResponse(
                    status: "pending",
                    protocol: 2,
                    serverPubkeyHex: LinkAuth.lowerHex(from: serverSK.publicKey.rawRepresentation),
                    deviceID: deviceID,
                    deviceName: "Custom OLED",
                    model: model,
                    tcpPort: self.port,
                    expiresInSec: 90
                )
            }

            func pollPairingStatus(host: String, port: UInt16, requestID: String) throws -> PairStatusResponse {
                let cpk = try #require(lastClientPK)
                let th = try #require(lastTH)
                let shared = try serverSK.sharedSecretFromKeyAgreement(with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: cpk))
                let encKey = PairingCrypto.deriveEncryptionKey(sharedSecret: shared, transcriptHash: th)
                let creds = VerifiedPairingCredentials(
                    deviceID: overrideApprovedDeviceID ?? deviceID,
                    deviceName: "Custom OLED",
                    model: model,
                    tcpPort: self.port,
                    linkKeyHex: linkKeyHex
                )
                let pt = try JSONEncoder().encode(creds)
                let nonce = ChaChaPoly.Nonce()
                let sealed = try ChaChaPoly.seal(pt, using: SymmetricKey(data: encKey), nonce: nonce, authenticating: th)
                return PairStatusResponse(
                    status: "approved",
                    protocol: 2,
                    deviceID: overrideApprovedDeviceID ?? deviceID,
                    nonceHex: LinkAuth.lowerHex(from: Data(nonce)),
                    ciphertextHex: LinkAuth.lowerHex(from: sealed.ciphertext + sealed.tag)
                )
            }
        }

        let box = try Sandbox()
        let devID = "1122334455667788"
        let keyHex = LinkKey.generateRandom().hexString
        let fake = FakePairingTransport(deviceID: devID, model: "Switch OLED", port: 49999, linkKeyHex: keyHex)
        var config = box.config()
        config.switchSyncTransport = fake
        let model = ShellHostModel(
            config: config,
            launcher: RecordingLauncher(),
            picker: FakePicker(url: box.root),
            shellSettings: ShellSettingsStore(defaults: TestDefaults.make("ios-v2-pair-test"))
        )
        let target = SwitchNearbySummary(deviceID: devID, name: "Nearby", model: "Switch", host: "172.20.10.4", port: 49999)

        // Mismatched device_id must be rejected and NOT saved (H-3)
        fake.overrideApprovedDeviceID = "9999999999999999"
        let start1 = await model.startSwitchPairingNow(target: target)
        guard case .pending(let req1, let pin1, _) = start1 else {
            Issue.record("Expected pending, got \(start1)"); return
        }
        #expect(pin1.count == 6)
        let poll1 = await model.pollSwitchPairingNow(target: target, requestID: req1)
        if case .approved = poll1 { Issue.record("Mismatched deviceID must not approve") }
        #expect(model.switchDevices.isEmpty)

        // Matching device_id saves full model & custom tcp_port (H-3)
        fake.overrideApprovedDeviceID = nil
        let start2 = await model.startSwitchPairingNow(target: target)
        guard case .pending(let req2, _, _) = start2 else {
            Issue.record("Expected pending, got \(start2)"); return
        }
        let poll2 = await model.pollSwitchPairingNow(target: target, requestID: req2)
        #expect(poll2 == .approved(deviceName: "Custom OLED"))
        let saved = try #require(model.switchDevices.first(where: { $0.deviceID == devID }))
        #expect(saved.model == "Switch OLED")
        #expect(saved.port == 49999)
        #expect(saved.linkKeyHex == keyHex)
    }

    @Test @MainActor func defaultBeaconSyncDebounceIsOneSecondAndDelaysGameExit() async throws {
        let box = try Sandbox()
        _ = try box.giveAppData(Fixtures.orbit)
        let defaultConfig = box.config()
        #expect(defaultConfig.switchBeaconSyncDebounce == 1.0)

        let cloud = box.root.appendingPathComponent("cloud")
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let transport = StubIOSSwitchTransport()
        var config = box.config()
        config.switchSyncTransport = transport
        config.switchBeaconSyncDebounce = 0.35
        let model = ShellHostModel(
            config: config,
            launcher: RecordingLauncher(),
            picker: FakePicker(url: cloud),
            shellSettings: ShellSettingsStore(defaults: TestDefaults.make("ios-r10-beacon-delay"))
        )
        await model.pickCloudSavesNow(Fixtures.orbit)
        let devID = "aaaa1111bbbb2222"
        #expect(await model.saveSwitchDeviceNow(
            deviceID: devID,
            name: "Switch Lite",
            host: "192.168.31.12",
            linkKeyHex: LinkKey.generateRandom().hexString
        ) == nil)

        let t0 = Date()
        model.handleIncomingSwitchBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.31.12", tcpPort: 45872, runningTitle: Fixtures.orbit,
            generation: 5, paused: false, discoveredAt: t0
        ), at: t0)
        model.handleIncomingSwitchBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.31.12", tcpPort: 45872, runningTitle: "",
            generation: 6, paused: false, discoveredAt: t0.addingTimeInterval(0.01)
        ), at: t0.addingTimeInterval(0.01))

        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(transport.relayCalls.isEmpty)

        await model.switchBeaconAutoSyncTask?.value
        #expect(transport.relayCalls.map(\.titleID) == [Fixtures.orbit])
    }

    @Test @MainActor func transientIOFailureRetriesInlineAndSucceedsWithoutDropping() async throws {
        let box = try Sandbox()
        _ = try box.giveAppData(Fixtures.orbit)
        let cloud = box.root.appendingPathComponent("cloud-r12-retry")
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let transport = StubIOSSwitchTransport()
        transport.injectedRelayErrorQueue = [
            SwitchSyncError.ioFailed("send() stalled: no progress for 18s"),
            SwitchSyncError.ioFailed("Connection closed by peer.")
        ]
        transport.relayOutcomeOverride = .alreadyInStep(hash: "r12-ok")

        var config = box.config()
        config.switchSyncTransport = transport
        config.switchBeaconSyncDebounce = 0
        let model = ShellHostModel(
            config: config,
            launcher: RecordingLauncher(),
            picker: FakePicker(url: cloud),
            shellSettings: ShellSettingsStore(defaults: TestDefaults.make("ios-r12-inline-retry"))
        )
        #expect(model.switchAutoSyncTransientRetryDelays == [1.0, 2.0])
        model.switchAutoSyncTransientRetryDelays = [0.02, 0.03]
        await model.pickCloudSavesNow(Fixtures.orbit)
        let devID = "57a7cbe7b1ab87c2"
        #expect(await model.saveSwitchDeviceNow(
            deviceID: devID, name: "Switch Lite", host: "192.168.31.12",
            linkKeyHex: LinkKey.generateRandom().hexString
        ) == nil)

        let t0 = Date()
        model.handleIncomingSwitchBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.31.12", tcpPort: 45872, runningTitle: Fixtures.orbit,
            generation: 41, paused: false, discoveredAt: t0
        ), at: t0)
        model.handleIncomingSwitchBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.31.12", tcpPort: 45872, runningTitle: "",
            generation: 42, paused: false, discoveredAt: t0.addingTimeInterval(0.01)
        ), at: t0.addingTimeInterval(0.01))

        await model.switchBeaconAutoSyncTask?.value
        #expect(transport.relayCalls.count == 3)
        #expect(model.switchPendingBeaconSyncTitles[devID] == nil)
        #expect(model.switchPendingTransientRecoveryTitles[devID] == nil)
        #expect(model.switchTransientRecoveryCountByDeviceTitle["\(devID):\(Fixtures.orbit)"] == nil)
    }

    @Test @MainActor func transientFailureExhaustedPreservesPendingAndRecoversOnSameGenBeacon() async throws {
        let box = try Sandbox()
        _ = try box.giveAppData(Fixtures.orbit)
        let cloud = box.root.appendingPathComponent("cloud-r12-recover")
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let transport = StubIOSSwitchTransport()
        transport.injectedRelayErrorQueue = [
            SwitchSyncError.ioFailed("Connection closed by peer."),
            SwitchSyncError.ioFailed("recv() stalled: no progress for 6s")
        ]
        transport.relayOutcomeOverride = .alreadyInStep(hash: "r12-recovered")

        let clock = ClockBox(Date(timeIntervalSince1970: 1_800_000_000))
        var config = box.config()
        config.switchSyncTransport = transport
        config.switchBeaconSyncDebounce = 0
        config.now = { clock.now() }
        let model = ShellHostModel(
            config: config,
            launcher: RecordingLauncher(),
            picker: FakePicker(url: cloud),
            shellSettings: ShellSettingsStore(defaults: TestDefaults.make("ios-r12-same-gen-recover"))
        )
        model.switchAutoSyncTransientRetryDelays = [0.02]
        model.switchTransientRecoveryCooldownSeconds = 0.5
        model.switchMaxTransientRecoveryRetries = 2
        await model.pickCloudSavesNow(Fixtures.orbit)
        let devID = "57a7cbe7b1ab87c2"
        #expect(await model.saveSwitchDeviceNow(
            deviceID: devID, name: "Switch Lite", host: "192.168.31.12",
            linkKeyHex: LinkKey.generateRandom().hexString
        ) == nil)

        let t0 = clock.now()
        let busy = DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.31.12", tcpPort: 45872, runningTitle: Fixtures.orbit,
            generation: 41, paused: false, discoveredAt: t0
        )
        let idleSameGen = DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.31.12", tcpPort: 45872, runningTitle: "",
            generation: 42, paused: false, discoveredAt: t0.addingTimeInterval(0.01)
        )
        model.handleIncomingSwitchBeacon(busy, at: t0)
        clock.advance(0.01)
        model.handleIncomingSwitchBeacon(idleSameGen, at: clock.now())
        await model.switchBeaconAutoSyncTask?.value

        // Two inline attempts (1 initial + 1 retry) failed -> retain pending intent
        #expect(transport.relayCalls.count == 2)
        #expect(model.switchPendingBeaconSyncTitles[devID]?.contains(Fixtures.orbit) == true)
        #expect(model.switchPendingTransientRecoveryTitles[devID]?.contains(Fixtures.orbit) == true)

        // Same-gen heartbeat inside cooldown is blocked by spam guard
        clock.advance(0.1)
        model.handleIncomingSwitchBeacon(idleSameGen, at: clock.now())
        #expect(model.switchBeaconAutoSyncTask == nil)

        // Same-gen heartbeat after cooldown automatically recovers sync and clears pending state
        clock.advance(0.5)
        model.handleIncomingSwitchBeacon(idleSameGen, at: clock.now())
        await model.switchBeaconAutoSyncTask?.value
        #expect(transport.relayCalls.count == 3)
        #expect(model.switchPendingBeaconSyncTitles[devID] == nil)
        #expect(model.switchPendingTransientRecoveryTitles[devID] == nil)
        #expect(model.switchTransientRecoveryCountByDeviceTitle["\(devID):\(Fixtures.orbit)"] == nil)
    }

    @Test @MainActor func authFailureNeverRetriesOrQueuesTransientRecovery() async throws {
        let box = try Sandbox()
        _ = try box.giveAppData(Fixtures.orbit)
        let cloud = box.root.appendingPathComponent("cloud-r12-auth")
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let transport = StubIOSSwitchTransport()
        transport.injectedRelayError = SwitchSyncError.unauthorized("HMAC mismatch")

        var config = box.config()
        config.switchSyncTransport = transport
        config.switchBeaconSyncDebounce = 0
        let model = ShellHostModel(
            config: config,
            launcher: RecordingLauncher(),
            picker: FakePicker(url: cloud),
            shellSettings: ShellSettingsStore(defaults: TestDefaults.make("ios-r12-auth-no-retry"))
        )
        model.switchAutoSyncTransientRetryDelays = [0.02, 0.03]
        await model.pickCloudSavesNow(Fixtures.orbit)
        let devID = "57a7cbe7b1ab87c2"
        #expect(await model.saveSwitchDeviceNow(
            deviceID: devID, name: "Switch Lite", host: "192.168.31.12",
            linkKeyHex: LinkKey.generateRandom().hexString
        ) == nil)

        let t0 = Date()
        model.handleIncomingSwitchBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.31.12", tcpPort: 45872, runningTitle: Fixtures.orbit,
            generation: 41, paused: false, discoveredAt: t0
        ), at: t0)
        model.handleIncomingSwitchBeacon(DiscoveredSwitch(
            deviceID: devID, deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.31.12", tcpPort: 45872, runningTitle: "",
            generation: 42, paused: false, discoveredAt: t0.addingTimeInterval(0.01)
        ), at: t0.addingTimeInterval(0.01))
        await model.switchBeaconAutoSyncTask?.value

        #expect(transport.relayCalls.count == 1)
        #expect(model.switchAuthFailureByDevice[devID] != nil)
        #expect(model.switchPendingTransientRecoveryTitles[devID] == nil)
    }
}
