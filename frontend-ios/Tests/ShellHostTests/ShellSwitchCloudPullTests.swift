import Foundation
import SwitchSaveSync
import Testing
@testable import ShellHost
@testable import ShellUI

private final class MultiTitleSwitchPullTransport: ShellSwitchSyncTransport, @unchecked Sendable {
    private let lock = NSLock()
    var discovered: [DiscoveredSwitch] = []
    var remoteSaveDirByTitle: [String: URL] = [:]
    var busyTitles: Set<String> = []
    var pushBusyTitles: Set<String> = []
    var pushErrorByTitle: [String: Error] = [:]
    var remotePaused: Bool? = false
    var resolvedUserUID: String = "00000000000000010000000000000001"
    var queriedTitleBatches: [[String]] = []
    var pulledBackupTitles: [String] = []
    var pushedTitles: [String] = []
    var pushedExpectedHashes: [String: String] = [:]
    var relayCallCount = 0

    func discover(knownHosts: [String], timeout: TimeInterval) -> [DiscoveredSwitch] {
        lock.withLock { discovered }
    }

    func resolveUserUID(device: SwitchDeviceRecord, host: String, registry: SwitchDeviceRegistry?) throws -> String {
        lock.withLock { resolvedUserUID }
    }

    func queryTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool) throws -> (QuerySavesResponse, SaveStatusItem) {
        let upper = titleID.uppercased()
        lock.lock()
        let busy = busyTitles.contains(upper)
        let paused = remotePaused
        let dir = remoteSaveDirByTitle[upper]
        lock.unlock()

        if busy {
            let item = SaveStatusItem(titleID: upper, exists: true, busy: true, hash: "", saved: 0, size: 0, files: 0)
            return (QuerySavesResponse(runningTitle: upper, generation: 2, paused: paused, items: [item]), item)
        }
        guard let dir else {
            let item = SaveStatusItem(titleID: upper, exists: false, busy: false, hash: "", saved: 0, size: 0, files: 0)
            return (QuerySavesResponse(runningTitle: "", generation: 2, paused: paused, items: [item]), item)
        }
        let scanned = DMSyncArchive.scanLocal(save: dir, includeDevice: includeDevice)
        let hash = scanned?.snapshot.hash ?? ""
        let exists = (scanned?.files ?? 0) > 0 && !hash.isEmpty
        let item = SaveStatusItem(
            titleID: upper,
            exists: exists,
            busy: false,
            hash: hash,
            saved: Int64(scanned?.snapshot.saved?.timeIntervalSince1970 ?? 0),
            size: scanned?.bytes ?? 0,
            files: UInt32(scanned?.files ?? 0)
        )
        return (QuerySavesResponse(runningTitle: "", generation: 2, paused: paused, items: [item]), item)
    }

    func queryTitlesResolvingUID(
        device: SwitchDeviceRecord,
        host: String,
        titleIDs: [String],
        includeDevice: Bool,
        registry: SwitchDeviceRegistry?
    ) throws -> (resolvedUID: String, response: QuerySavesResponse) {
        lock.lock()
        queriedTitleBatches.append(titleIDs.map { $0.uppercased() })
        let uid = resolvedUserUID
        let paused = remotePaused
        lock.unlock()

        var items: [SaveStatusItem] = []
        var running = ""
        for tid in titleIDs {
            let (resp, item) = try queryTitle(device: device, host: host, titleID: tid, includeDevice: includeDevice)
            if !resp.runningTitle.isEmpty { running = resp.runningTitle }
            items.append(item)
        }
        return (uid, QuerySavesResponse(runningTitle: running, generation: 2, paused: paused, items: items))
    }

    func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, to destinationURL: URL) throws -> (DMSyncArchiveResult, PullSaveDone) {
        try pullTitle(device: device, host: host, titleID: titleID, includeDevice: includeDevice, purpose: nil, to: destinationURL)
    }

    func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, purpose: String?, to destinationURL: URL) throws -> (DMSyncArchiveResult, PullSaveDone) {
        let upper = titleID.uppercased()
        lock.lock()
        if purpose == "backup" { pulledBackupTitles.append(upper) }
        let busy = busyTitles.contains(upper)
        let dir = remoteSaveDirByTitle[upper]
        lock.unlock()
        if busy { throw SwitchSyncError.gameBusy("Running") }
        guard let dir,
              let packed = DMSyncArchive.packSave(save: dir, titleID: upper, device: device.deviceName, to: destinationURL, includeDevice: includeDevice),
              let hash = packed.snapshot.hash else {
            throw SwitchSyncError.notFound("No save")
        }
        return (packed, PullSaveDone(hash: hash, archiveBytes: packed.bytes, generation: 2))
    }

    func pushTitle(device: SwitchDeviceRecord, host: String, titleID: String, archiveURL: URL, expectedHash: String, includeDevice: Bool) throws -> PushSaveOK {
        let upper = titleID.uppercased()
        lock.lock()
        let busy = busyTitles.contains(upper) || pushBusyTitles.contains(upper)
        let injectedErr = pushErrorByTitle[upper]
        let dir = remoteSaveDirByTitle[upper]
        lock.unlock()
        if busy { throw SwitchSyncError.gameBusy("Running") }
        if let injectedErr { throw injectedErr }
        guard let dir else { throw SwitchSyncError.notFound("No dir") }
        let currentHash = DMSyncArchive.scanLocal(save: dir, includeDevice: includeDevice)?.snapshot.hash ?? ""
        guard currentHash == expectedHash else {
            throw SwitchSyncError.hashMismatch(currentHash: currentHash, message: "CAS mismatch")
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
        lock.lock()
        pushedTitles.append(upper)
        pushedExpectedHashes[upper] = expectedHash
        lock.unlock()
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
        lock.withLock { relayCallCount += 1 }
        throw SwitchSyncError.protocolError("relaySyncWithCloud must never be called during one-way pull.")
    }
}

private func writeSaveDirectory(at saveURL: URL, fileName: String = "slot.sav", content: String) throws {
    try FileManager.default.createDirectory(at: saveURL, withIntermediateDirectories: true)
    try Data(content.utf8).write(to: saveURL.appendingPathComponent(fileName))
    try Data("33554432 4194304\n".utf8).write(to: URL(fileURLWithPath: saveURL.path + ".size"))
}

@discardableResult
private func writeCloudArchive(
    in cloudRoot: URL,
    stagingRoot: URL,
    titleID: String,
    slot: Int = 1,
    content: String
) throws -> (url: URL, canonicalHash: String) {
    let tempSave = stagingRoot.appendingPathComponent("\(titleID)-s\(slot)-\(UUID().uuidString)/save", isDirectory: true)
    try writeSaveDirectory(at: tempSave, content: content)
    let dest = SwitchDeviceRegistry.cloudArchiveURL(in: cloudRoot, titleID: titleID, slot: slot)
    try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let packed = DMSyncArchive.packSave(save: tempSave, titleID: titleID, device: "Mac", to: dest, includeDevice: slot == 1),
          let verified = DMSyncArchive.readArchive(at: dest, into: nil),
          let hash = verified.canonicalNativeHash ?? packed.snapshot.hash else {
        throw CocoaError(.fileWriteUnknown)
    }
    return (dest, hash)
}

@Suite struct ShellSwitchCloudPullTests {
    private let deviceID = "0123456789abcdef"
    private let titleSharedUninstalled = "0100AAA000000001"
    private let titleCloudOnly = "0100BBB000000002"
    private let titleSwitchOnly = "0100CCC000000003"
    private let titleIdentical = "0100DDD000000004"
    private let titleUserSlot2 = "0100EEE000000005"

    @MainActor private func makeHost(
        box: Sandbox,
        transport: MultiTitleSwitchPullTransport,
        cloudRoot: URL?,
        suiteName: String
    ) async throws -> ShellHostModel {
        let shell = ShellSettingsStore(defaults: TestDefaults.make(suiteName))
        if let cloudRoot {
            let store = BookmarkStore(defaults: shell.defaults, key: ShellSettingsStore.cloudSavesKey)
            #expect(store.store(cloudRoot))
        }
        var config = box.config()
        config.switchSyncTransport = transport
        let model = ShellHostModel(config: config, launcher: RecordingLauncher(), shellSettings: shell)
        let key = LinkKey.generateRandom().hexString
        #expect(await model.saveSwitchDeviceNow(deviceID: deviceID, name: "Travel Switch", host: "172.20.10.4", linkKeyHex: key) == nil)
        model.handleIncomingSwitchBeacon(
            DiscoveredSwitch(
                deviceID: deviceID,
                deviceName: "Travel Switch",
                model: "OLED",
                host: "172.20.10.4",
                tcpPort: 45872,
                runningTitle: "",
                generation: 2,
                paused: false
            )
        )
        return model
    }

    @MainActor @Test func strictIntersectionIncludesUninstalledGamesAndSkipsOneSidedOrIdenticalTitles() async throws {
        let box = try Sandbox()
        // Intentionally do NOT install any games in box.catalogue.
        let cloudRoot = box.root.appendingPathComponent("icloud", isDirectory: true)
        let staging = box.root.appendingPathComponent("staging", isDirectory: true)
        let switchRoot = box.root.appendingPathComponent("switch", isDirectory: true)

        // 1. Shared, NOT installed on iPhone, differs -> MUST be included in pending.
        let (sharedCloudURL, sharedCloudHash) = try writeCloudArchive(
            in: cloudRoot, stagingRoot: staging, titleID: titleSharedUninstalled, content: "mac-newer-v2"
        )
        let sharedSwitchDir = switchRoot.appendingPathComponent("\(titleSharedUninstalled)/save", isDirectory: true)
        try writeSaveDirectory(at: sharedSwitchDir, content: "switch-older-v1")

        // 2. Cloud-only -> MUST be skipped.
        _ = try writeCloudArchive(
            in: cloudRoot, stagingRoot: staging, titleID: titleCloudOnly, content: "cloud-only"
        )

        // 3. Switch-only -> MUST be skipped and never uploaded to iCloud.
        let switchOnlyDir = switchRoot.appendingPathComponent("\(titleSwitchOnly)/save", isDirectory: true)
        try writeSaveDirectory(at: switchOnlyDir, content: "switch-only")

        // 4. Shared, identical hash -> MUST be skipped as up to date.
        _ = try writeCloudArchive(
            in: cloudRoot, stagingRoot: staging, titleID: titleIdentical, content: "same-progress"
        )
        let identicalSwitchDir = switchRoot.appendingPathComponent("\(titleIdentical)/save", isDirectory: true)
        try writeSaveDirectory(at: identicalSwitchDir, content: "same-progress")

        // 5. Shared on save_user2.dmsync (slot 2, includeDevice: false), differs -> MUST be discovered and included.
        _ = try writeCloudArchive(
            in: cloudRoot, stagingRoot: staging, titleID: titleUserSlot2, slot: 2, content: "mac-slot2-new"
        )
        let slot2SwitchDir = switchRoot.appendingPathComponent("\(titleUserSlot2)/save", isDirectory: true)
        try writeSaveDirectory(at: slot2SwitchDir, content: "switch-slot2-old")

        // 6. Placeholder-only file check: ensure discovery normalizes .save.dmsync.icloud.
        let placeholderDir = cloudRoot.appendingPathComponent("0100FFF000000006", isDirectory: true)
        try FileManager.default.createDirectory(at: placeholderDir, withIntermediateDirectories: true)
        try Data("placeholder".utf8).write(to: placeholderDir.appendingPathComponent(".save.dmsync.icloud"))
        let discovered = ShellHostModel.discoverCloudSaveEntries(in: cloudRoot)
        #expect(discovered.contains { $0.titleID == "0100FFF000000006" && $0.slot == 1 && $0.includeDevice })
        try? FileManager.default.removeItem(at: placeholderDir)

        let transport = MultiTitleSwitchPullTransport()
        transport.discovered = [
            DiscoveredSwitch(deviceID: deviceID, deviceName: "Travel Switch", model: "OLED", host: "172.20.10.4", tcpPort: 45872, runningTitle: "", generation: 2, paused: false)
        ]
        transport.remoteSaveDirByTitle = [
            titleSharedUninstalled: sharedSwitchDir,
            titleSwitchOnly: switchOnlyDir,
            titleIdentical: identicalSwitchDir,
            titleUserSlot2: slot2SwitchDir
        ]

        let model = try await makeHost(box: box, transport: transport, cloudRoot: cloudRoot, suiteName: "cloud-pull-intersect")
        #expect(!model.entries.contains { $0.id == titleSharedUninstalled })
        #expect(!model.entries.contains { $0.id == titleUserSlot2 })

        let preview = await model.previewPullCloudSavesToSwitch(deviceID: deviceID)
        guard case .readyToConfirm(let plan) = preview else {
            Issue.record("Expected readyToConfirm, got \(preview)")
            return
        }

        #expect(plan.pending.count == 2)
        #expect(plan.upToDateCount == 1)
        #expect(plan.skippedBusyTitles.isEmpty)
        #expect(plan.skippedFailedCount == 0)

        let slot1Candidate = try #require(plan.pending.first { $0.titleID == titleSharedUninstalled })
        #expect(slot1Candidate.displayName == titleSharedUninstalled)
        #expect(slot1Candidate.slot == 1)
        #expect(slot1Candidate.includeDevice == true)
        #expect(slot1Candidate.expectedCloudHash == sharedCloudHash)

        let slot2Candidate = try #require(plan.pending.first { $0.titleID == titleUserSlot2 })
        #expect(slot2Candidate.slot == 2)
        #expect(slot2Candidate.includeDevice == false)

        #expect(!plan.pending.contains { $0.titleID == titleCloudOnly })
        #expect(!plan.pending.contains { $0.titleID == titleSwitchOnly })
        #expect(!plan.pending.contains { $0.titleID == titleIdentical })

        // Switch-only title must never appear in iCloud.
        let switchOnlyCloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudRoot, titleID: titleSwitchOnly, slot: 1)
        #expect(!FileManager.default.fileExists(atPath: switchOnlyCloudFile.path))
        // Cloud-only title must never be pushed.
        #expect(FileManager.default.fileExists(atPath: sharedCloudURL.path))
    }

    @MainActor @Test func identicalHashesReturnUpToDateWithoutOverwritePrompt() async throws {
        let box = try Sandbox()
        let cloudRoot = box.root.appendingPathComponent("icloud", isDirectory: true)
        let staging = box.root.appendingPathComponent("staging", isDirectory: true)
        let switchDir = box.root.appendingPathComponent("switch/\(titleIdentical)/save", isDirectory: true)

        _ = try writeCloudArchive(in: cloudRoot, stagingRoot: staging, titleID: titleIdentical, content: "same-data")
        try writeSaveDirectory(at: switchDir, content: "same-data")

        let transport = MultiTitleSwitchPullTransport()
        transport.remoteSaveDirByTitle = [titleIdentical: switchDir]

        let model = try await makeHost(box: box, transport: transport, cloudRoot: cloudRoot, suiteName: "cloud-pull-uptodate")
        let preview = await model.previewPullCloudSavesToSwitch(deviceID: deviceID)
        guard case .upToDate(let message) = preview else {
            Issue.record("Expected upToDate, got \(preview)")
            return
        }
        #expect(!message.isEmpty)
        #expect(transport.pushedTitles.isEmpty)
        #expect(transport.relayCallCount == 0)
    }

    @MainActor @Test func oneWayPushBacksUpSwitchSaveUpdatesMetadataAndNeverUploadsToCloud() async throws {
        let box = try Sandbox()
        let cloudRoot = box.root.appendingPathComponent("icloud", isDirectory: true)
        let staging = box.root.appendingPathComponent("staging", isDirectory: true)
        let switchDir = box.root.appendingPathComponent("switch/\(titleSharedUninstalled)/save", isDirectory: true)

        let (cloudFile, cloudHash) = try writeCloudArchive(
            in: cloudRoot, stagingRoot: staging, titleID: titleSharedUninstalled, content: "mac-progress-v5"
        )
        let originalCloudBytes = try Data(contentsOf: cloudFile)
        try writeSaveDirectory(at: switchDir, content: "switch-progress-v4")
        let originalSwitchHash = try #require(DMSyncArchive.scanLocal(save: switchDir, includeDevice: true)?.snapshot.hash)

        let transport = MultiTitleSwitchPullTransport()
        transport.remoteSaveDirByTitle = [titleSharedUninstalled: switchDir]

        let model = try await makeHost(box: box, transport: transport, cloudRoot: cloudRoot, suiteName: "cloud-pull-oneway")
        let preview = await model.previewPullCloudSavesToSwitch(deviceID: deviceID)
        guard case .readyToConfirm(let plan) = preview else {
            Issue.record("Expected readyToConfirm, got \(preview)")
            return
        }

        var progressEvents: [(Int, Int, String)] = []
        let result = await model.executePullCloudSavesToSwitch(plan: plan) { done, total, name in
            progressEvents.append((done, total, name))
        }

        #expect(result.updatedTitles == [titleSharedUninstalled])
        #expect(result.failedItems.isEmpty)
        #expect(result.skippedBusyTitles.isEmpty)
        #expect(progressEvents.count == 1)
        #expect(progressEvents[0].0 == 1 && progressEvents[0].1 == 1)

        // Verified CAS push & pre-overwrite backup pull occurred.
        #expect(transport.pulledBackupTitles == [titleSharedUninstalled])
        #expect(transport.pushedTitles == [titleSharedUninstalled])
        #expect(transport.pushedExpectedHashes[titleSharedUninstalled] == originalSwitchHash)
        #expect(transport.relayCallCount == 0)

        // Switch save now has iCloud content.
        let updatedSwitchText = try String(contentsOf: switchDir.appendingPathComponent("slot.sav"), encoding: .utf8)
        #expect(updatedSwitchText == "mac-progress-v5")

        // Local backup preserved the previous Switch save.
        let backupsRoot = CloudSaveSyncCheck.backupsRoot(in: model.appFolder(for: titleSharedUninstalled), slot: 1)
        let backupDirs = try FileManager.default.contentsOfDirectory(at: backupsRoot, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains(" switch") }
        #expect(backupDirs.count == 1)
        let backedUpText = try String(
            contentsOf: backupDirs[0].appendingPathComponent("save/slot.sav"),
            encoding: .utf8
        )
        #expect(backedUpText == "switch-progress-v4")

        // iCloud file is strictly untouched.
        let finalCloudBytes = try Data(contentsOf: cloudFile)
        #expect(finalCloudBytes == originalCloudBytes)

        // Local Switch sync metadata updated so future syncs stay consistent.
        let reg = try model.switchDeviceRegistry()
        let scope = SwitchSyncScope(
            deviceID: deviceID,
            titleID: titleSharedUninstalled,
            userUID: transport.resolvedUserUID,
            slot: 1,
            includeDevice: true,
            cloudFileURL: cloudFile
        )
        let meta = try #require(reg.loadRelayMetadata(scope: scope))
        #expect(meta.lastSyncedHash == cloudHash)
        #expect(meta.lastSwitchHash == cloudHash)
    }

    @MainActor @Test func runningGameAndIndividualFailureDoNotAbortRemainingTitles() async throws {
        let box = try Sandbox()
        let cloudRoot = box.root.appendingPathComponent("icloud", isDirectory: true)
        let staging = box.root.appendingPathComponent("staging", isDirectory: true)
        let titleRunning = "0100111000000001"
        let titleFail = "0100222000000002"
        let titleOK = "0100333000000003"

        for (tid, cloudContent, switchContent) in [
            (titleRunning, "cloud-run", "switch-run"),
            (titleFail, "cloud-fail", "switch-fail"),
            (titleOK, "cloud-ok", "switch-ok")
        ] {
            _ = try writeCloudArchive(in: cloudRoot, stagingRoot: staging, titleID: tid, content: cloudContent)
            let dir = box.root.appendingPathComponent("switch/\(tid)/save", isDirectory: true)
            try writeSaveDirectory(at: dir, content: switchContent)
        }

        let transport = MultiTitleSwitchPullTransport()
        transport.remoteSaveDirByTitle = [
            titleRunning: box.root.appendingPathComponent("switch/\(titleRunning)/save", isDirectory: true),
            titleFail: box.root.appendingPathComponent("switch/\(titleFail)/save", isDirectory: true),
            titleOK: box.root.appendingPathComponent("switch/\(titleOK)/save", isDirectory: true)
        ]
        // Simulate game starting after preview (during execute) and another game failing push.
        let model = try await makeHost(box: box, transport: transport, cloudRoot: cloudRoot, suiteName: "cloud-pull-partial")
        let preview = await model.previewPullCloudSavesToSwitch(deviceID: deviceID)
        guard case .readyToConfirm(let plan) = preview else {
            Issue.record("Expected readyToConfirm, got \(preview)")
            return
        }
        #expect(plan.pending.count == 3)

        transport.pushBusyTitles = [titleRunning]
        transport.pushErrorByTitle = [titleFail: SwitchSyncError.ioFailed("disk full")]

        let result = await model.executePullCloudSavesToSwitch(plan: plan)
        #expect(result.updatedTitles == [titleOK])
        #expect(result.skippedBusyTitles == [titleRunning])
        #expect(result.failedItems.count == 1)
        #expect(result.failedItems[0].titleID == titleFail)

        // Running & failed Switch saves remain unchanged; succeeding title is updated.
        #expect(try String(contentsOf: transport.remoteSaveDirByTitle[titleRunning]!.appendingPathComponent("slot.sav"), encoding: .utf8) == "switch-run")
        #expect(try String(contentsOf: transport.remoteSaveDirByTitle[titleFail]!.appendingPathComponent("slot.sav"), encoding: .utf8) == "switch-fail")
        #expect(try String(contentsOf: transport.remoteSaveDirByTitle[titleOK]!.appendingPathComponent("slot.sav"), encoding: .utf8) == "cloud-ok")
    }

    @MainActor @Test func missingCloudFolderAndOfflineSwitchFailGracefully() async throws {
        let box = try Sandbox()
        let transport = MultiTitleSwitchPullTransport()

        let noCloudModel = try await makeHost(box: box, transport: transport, cloudRoot: nil, suiteName: "cloud-pull-nocloud")
        guard case .failed = await noCloudModel.previewPullCloudSavesToSwitch(deviceID: deviceID) else {
            Issue.record("Expected failure when cloud folder is missing")
            return
        }

        let cloudRoot = box.root.appendingPathComponent("icloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudRoot, withIntermediateDirectories: true)
        let offlineModel = try await makeHost(box: box, transport: transport, cloudRoot: cloudRoot, suiteName: "cloud-pull-offline")
        offlineModel.markSwitchDeviceOffline(deviceID: deviceID)
        guard case .failed = await offlineModel.previewPullCloudSavesToSwitch(deviceID: deviceID) else {
            Issue.record("Expected failure when Switch is offline")
            return
        }
    }

    @MainActor @Test func multipleSlotsForSameTitleNeverOverwriteSwitchWithPlayer2() async throws {
        let box = try Sandbox()
        let cloudRoot = box.root.appendingPathComponent("icloud", isDirectory: true)
        let staging = box.root.appendingPathComponent("staging", isDirectory: true)
        let tid = titleSharedUninstalled
        let switchDir = box.root.appendingPathComponent("switch/\(tid)/save", isDirectory: true)

        // Both slot 1 (save.dmsync) and slot 2 (save_user2.dmsync) exist in iCloud for the same title.
        _ = try writeCloudArchive(in: cloudRoot, stagingRoot: staging, titleID: tid, slot: 1, content: "player1-same")
        _ = try writeCloudArchive(in: cloudRoot, stagingRoot: staging, titleID: tid, slot: 2, content: "player2-different")
        try writeSaveDirectory(at: switchDir, content: "player1-same")

        let transport = MultiTitleSwitchPullTransport()
        transport.remoteSaveDirByTitle = [tid: switchDir]

        let model = try await makeHost(box: box, transport: transport, cloudRoot: cloudRoot, suiteName: "cloud-pull-multislot-same")
        // Slot 1 matches Switch, so slot 2 must NEVER be selected to overwrite player 1.
        let samePreview = await model.previewPullCloudSavesToSwitch(deviceID: deviceID)
        guard case .upToDate = samePreview else {
            Issue.record("Expected upToDate when slot 1 matches and slot 2 differs, got \(samePreview)")
            return
        }

        // Even when both slot 1 and slot 2 differ from Switch, only slot 1 is included.
        try writeSaveDirectory(at: switchDir, content: "player1-older-on-switch")
        let diffPreview = await model.previewPullCloudSavesToSwitch(deviceID: deviceID)
        guard case .readyToConfirm(let plan) = diffPreview else {
            Issue.record("Expected readyToConfirm, got \(diffPreview)")
            return
        }
        #expect(plan.pending.count == 1)
        #expect(plan.pending[0].slot == 1)
        #expect(plan.pending[0].includeDevice == true)

        // Verify execute writes player 1 save and leaves library entries free of uninstalled backup-only folders.
        let result = await model.executePullCloudSavesToSwitch(plan: plan)
        #expect(result.updatedTitles == [tid])
        #expect(result.failedItems.isEmpty)
        #expect(try String(contentsOf: switchDir.appendingPathComponent("slot.sav"), encoding: .utf8) == "player1-same")
        model.reload()
        #expect(!model.entries.contains { $0.id == tid })
    }

    @MainActor @Test func previewFlagsSwitchNewerThanCloudAndFailureOnlyReturnsFailed() async throws {
        let box = try Sandbox()
        let cloudRoot = box.root.appendingPathComponent("icloud", isDirectory: true)
        let staging = box.root.appendingPathComponent("staging", isDirectory: true)
        let tid = titleSharedUninstalled
        let switchDir = box.root.appendingPathComponent("switch/\(tid)/save", isDirectory: true)

        let (cloudFile, _) = try writeCloudArchive(in: cloudRoot, stagingRoot: staging, titleID: tid, content: "cloud-older")
        try writeSaveDirectory(at: switchDir, content: "switch-newer")
        let futureDate = Date(timeIntervalSince1970: 1_900_000_000)
        try FileManager.default.setAttributes([.modificationDate: futureDate], ofItemAtPath: switchDir.appendingPathComponent("slot.sav").path)

        let transport = MultiTitleSwitchPullTransport()
        transport.remoteSaveDirByTitle = [tid: switchDir]
        let model = try await makeHost(box: box, transport: transport, cloudRoot: cloudRoot, suiteName: "cloud-pull-newer-warn")
        let preview = await model.previewPullCloudSavesToSwitch(deviceID: deviceID)
        guard case .readyToConfirm(let plan) = preview else {
            Issue.record("Expected readyToConfirm, got \(preview)")
            return
        }
        #expect(plan.switchNewerCount == 1)
        #expect(plan.pending[0].switchSavedAt != nil)
        #expect(plan.pending[0].isSwitchNewer)

        // Corrupt the cloud archive so preview sees only a failure -> must return .failed, not .upToDate.
        try Data("not-a-dmsync-archive".utf8).write(to: cloudFile)
        let failedPreview = await model.previewPullCloudSavesToSwitch(deviceID: deviceID)
        guard case .failed = failedPreview else {
            Issue.record("Expected failed when only corrupt entries exist, got \(failedPreview)")
            return
        }
    }
}
