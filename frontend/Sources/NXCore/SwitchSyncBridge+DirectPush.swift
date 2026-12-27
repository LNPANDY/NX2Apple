import Foundation
import SwitchSaveSync

extension SwitchSyncBridge {
    package static func pushMacLocalToSwitch(
        device: SwitchDeviceRecord,
        host: String,
        titleID: String,
        localSave: URL,
        slot: Int = 1,
        includeDevice: Bool,
        cloudFile: URL? = nil,
        authorization: SwitchManualWriteAuthorization? = nil,
        registry: SwitchDeviceRegistry,
        transport: any SwitchSyncClientTransport,
        isMacGameRunning: @Sendable () -> Bool,
        now: Date = Date(),
        fileManager fm: FileManager = .default,
        diagLog: SyncDiagnosticLog? = nil,
        opID: String? = nil,
        requireStrictPrePushBackup: Bool = false
    ) throws -> (hash: String, generation: UInt64) {
        let tStart = Date()
        let upperTitle = titleID.uppercased()
        if let auth = authorization {
            guard auth.direction == .localToSwitch,
                  auth.deviceID.caseInsensitiveCompare(device.deviceID) == .orderedSame,
                  auth.titleID.caseInsensitiveCompare(upperTitle) == .orderedSame,
                  auth.slot == max(1, slot),
                  auth.includeDevice == includeDevice else {
                throw SwitchBridgeFailure.authorizationStale("Direct push target changed after confirmation.")
            }
            if let expectedLocalPath = auth.localSavePath,
               localSave.standardizedFileURL.path != expectedLocalPath {
                throw SwitchBridgeFailure.authorizationStale("Local save path changed after confirmation.")
            }
        }
        guard !isMacGameRunning() else { throw SwitchBridgeFailure.gameRunningOnMac }
        guard !CloudSaveCheck.hasPendingPullJournal(save: localSave, fm: fm) else {
            throw SwitchBridgeFailure.pendingPullJournal
        }
        guard let lock = SaveStoreLockHandle.acquire(save: localSave) else {
            throw SwitchBridgeFailure.saveLocked
        }
        defer { lock.release() }

        let tQueryStart = Date()
        let queried = try transport.queryTitleResolvingUID(
            device: device, host: host, titleID: upperTitle, includeDevice: includeDevice, registry: registry
        )
        let queryMs = Int((Date().timeIntervalSince(tQueryStart) * 1000).rounded())
        let effectiveUID = queried.resolvedUID
        if let auth = authorization, let expectedUID = auth.expectedUserUID, !expectedUID.isEmpty,
           expectedUID.caseInsensitiveCompare(effectiveUID) != .orderedSame {
            throw SwitchBridgeFailure.authorizationStale("Switch user profile changed after confirmation.")
        }
        var effectiveDevice = device
        if !effectiveUID.isEmpty {
            effectiveDevice.preferredUserUID = effectiveUID
            try registry.updatePreferredUserUID(effectiveUID, forDeviceID: device.deviceID)
        }
        let scope = SwitchSyncScope(
            deviceID: effectiveDevice.deviceID,
            titleID: upperTitle,
            userUID: effectiveDevice.preferredUserUID ?? "",
            slot: slot,
            includeDevice: includeDevice,
            cloudFileURL: cloudFile
        )
        let relayURL = registry.relayArchiveURL(scope: scope)
        let stagingArchive = URL(fileURLWithPath: relayURL.path + ".push-\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: stagingArchive) }

        let tPackStart = Date()
        guard let packed = DMSyncArchive.packSave(
            save: localSave,
            titleID: upperTitle,
            device: CloudSaveCheck.currentDeviceModel(),
            to: stagingArchive,
            includeDevice: includeDevice,
            fileManager: fm
        ), let packedHash = packed.snapshot.hash, packed.files > 0 else {
            throw SwitchBridgeFailure.emptyLocalSave
        }
        let packMs = Int((Date().timeIntervalSince(tPackStart) * 1000).rounded())
        if let auth = authorization, let expectedLocal = auth.expectedLocalState,
           expectedLocal != .present(hash: packedHash) {
            throw SwitchBridgeFailure.authorizationStale("Local save changed after confirmation.")
        }

        if queried.item.busy || queried.response.paused == true || !queried.response.runningTitle.isEmpty {
            throw SwitchBridgeFailure.gameRunningOnSwitch(queried.response.runningTitle)
        }
        if !queried.item.error.isEmpty {
            throw SwitchBridgeFailure.ioFailed(queried.item.error)
        }
        let expectedSwitchHash = queried.item.hash
        let actualSwitchState: SwitchExpectedEntityState = expectedSwitchHash.isEmpty ? .absent : .present(hash: expectedSwitchHash)
        if let auth = authorization, auth.expectedSwitchState != actualSwitchState {
            throw SwitchBridgeFailure.authorizationStale("Switch save changed after confirmation.")
        }

        guard let expectedNativeHash = DMSyncArchive.readArchive(at: stagingArchive, into: nil)?.canonicalNativeHash else {
            throw SwitchBridgeFailure.ioFailed("Could not verify the staged save.")
        }
        if queried.item.exists && expectedNativeHash == expectedSwitchHash {
            try registry.updateRelayMetadata(scope: scope) { meta in
                meta.lastLocalSyncedHash = expectedSwitchHash
                meta.lastSwitchHash = expectedSwitchHash
            }
            return (expectedSwitchHash, queried.response.generation)
        }
        let backupsRoot = CloudSaveArchive.backupsRoot(for: localSave)
        var createdSwitchBackup: URL?
        var backupPullMs = 0
        var backupUnpackMs = 0
        var backupSource = "none"
        if queried.item.exists && !expectedSwitchHash.isEmpty {
            do {
                let backup = try PrePushSwitchBackup.acquire(
                    expectedSwitchHash: expectedSwitchHash,
                    includeDevice: includeDevice,
                    titleID: upperTitle,
                    backupsRoot: backupsRoot,
                    cloudFile: cloudFile,
                    relayArchive: relayURL,
                    pullBackup: { dest in
                        let pulledOld = try transport.pullTitle(
                            device: effectiveDevice,
                            host: host,
                            titleID: upperTitle,
                            includeDevice: includeDevice,
                            purpose: "backup",
                            to: dest
                        )
                        return pulledOld.result.snapshot.hash ?? ""
                    },
                    backupMeta: SwitchBackupMetadata(
                        side: "switch",
                        deviceID: effectiveDevice.deviceID,
                        deviceName: effectiveDevice.deviceName,
                        playerSlot: slot,
                        savedAt: now
                    ),
                    now: now,
                    beforeWrite: nil,
                    missPolicy: requireStrictPrePushBackup ? .pullFromSwitch : .skipWirelessPull,
                    fileManager: fm
                )
                if let backup {
                    createdSwitchBackup = backup.backupDirectory
                    backupPullMs = backup.acquireMs
                    backupUnpackMs = backup.unpackMs
                    backupSource = backup.source.rawValue
                } else {
                    backupSource = PrePushSwitchBackup.Source.skippedRoutinePull.rawValue
                }
            } catch SwitchSyncError.gameBusy(let msg) {
                throw SwitchBridgeFailure.gameRunningOnSwitch(msg)
            } catch SwitchSyncError.hashMismatch(let currentHash, _) {
                throw SwitchBridgeFailure.conflict(currentSwitchHash: currentHash)
            }
        }

        let tPushTransferStart = Date()
        let pushOK: PushSaveOK
        do {
            pushOK = try transport.pushTitle(
                device: effectiveDevice,
                host: host,
                titleID: upperTitle,
                archiveURL: stagingArchive,
                expectedHash: expectedSwitchHash,
                includeDevice: includeDevice
            )
        } catch SwitchSyncError.gameBusy(let msg) {
            throw SwitchBridgeFailure.gameRunningOnSwitch(msg)
        } catch SwitchSyncError.hashMismatch(let currentHash, _) {
            throw SwitchBridgeFailure.conflict(currentSwitchHash: currentHash)
        }
        let pushTransferMs = Int((Date().timeIntervalSince(tPushTransferStart) * 1000).rounded())
        guard pushOK.hash == expectedNativeHash else {
            _ = try? registry.updateRelayMetadata(scope: scope) { meta in
                meta.lastSwitchHash = pushOK.hash
            }
            throw SwitchSyncError.protocolError("Switch post-commit hash (\(pushOK.hash)) disagreed with expected save hash (\(expectedNativeHash)).")
        }

        if let createdSwitchBackup {
            SwitchSaveBackup.pruneBackups(
                in: backupsRoot,
                side: "switch",
                keep: SwitchSaveBackup.keepBackups,
                protectedNames: [createdSwitchBackup.lastPathComponent],
                fileManager: fm
            )
        }

        _ = DMSyncArchive.publishVerifiedArchive(from: stagingArchive, to: relayURL, expectedTitleID: upperTitle, fileManager: fm)
        try registry.updateRelayMetadata(scope: scope) { meta in
            meta.lastLocalSyncedHash = pushOK.hash
            meta.lastSwitchHash = pushOK.hash
            meta.lastSyncDate = now
            meta.switchSaved = packed.snapshot.saved
            meta.files = packed.files
            meta.bytes = packed.bytes
            meta.hasDeviceSave = packed.hasDeviceSave
            meta.hasSizeRecord = packed.hasSizeRecord
        }
        let totalMs = Int((Date().timeIntervalSince(tStart) * 1000).rounded())
        diagLog?.record(
            component: "mac.bridge",
            event: "direct_push_applied",
            opID: opID,
            trigger: "manual_direct_push",
            durationMs: totalMs,
            fields: [
                "deviceID": effectiveDevice.deviceID,
                "titleID": upperTitle,
                "hash": pushOK.hash,
                "queryMs": String(queryMs),
                "packMs": String(packMs),
                "backupPullMs": String(backupPullMs),
                "backupUnpackMs": String(backupUnpackMs),
                "backupSource": backupSource,
                "pushTransferMs": String(pushTransferMs),
                "files": String(packed.files),
                "bytes": String(packed.bytes)
            ]
        )
        return (pushOK.hash, pushOK.generation)
    }
}
