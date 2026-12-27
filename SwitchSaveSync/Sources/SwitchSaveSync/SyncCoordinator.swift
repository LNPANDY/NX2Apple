import Foundation

/// Outcome of syncing one TitleID across Switch <-> isolated local relay <-> single-file iCloud `save.dmsync`.
public enum SwitchTitleSyncOutcome: Equatable, Sendable {
    /// `cloudRawHash` records the verified raw cloud archive hash measured by the coordinator (R3-06: nil when unknown so callers do not cache stale prefetches).
    case alreadyInStep(hash: String?, cloudRawHash: String? = nil)
    case pulledFromSwitchToCloud(hash: String, files: Int)
    /// `frozenCloudHash` records the exact raw cloud archive hash frozen and verified prior to pushing (R2-09: used for accurate deduplication).
    case pushedFromCloudToSwitch(hash: String, generation: UInt64, frozenCloudHash: String? = nil)
    case skippedBusy(runningTitle: String)
    case skippedRemoteMissingContainer(titleID: String)
    case skippedLocalNewer(cloudHash: String?, switchHash: String?)
    case skippedRemoteNewer(cloudHash: String?, switchHash: String?)
    case conflict(cloudHash: String?, switchHash: String?)
}

/// Sync direction policy:
/// - `bidirectional`: manual sync, post-game-exit Switch relay, and iOS foreground relay (auto-transfers single-side changes, reports conflicts on bothChanged).
/// - `pullOnlyFromSwitch`: allows pulling from Switch to iCloud only.
/// - `pushOnlyToSwitch`: safely pushes newer iCloud saves to Switch on iCloud change or Switch wake.
public enum SwitchSyncDirectionPolicy: Equatable, Sendable {
    case bidirectional
    case pullOnlyFromSwitch
    case pushOnlyToSwitch
}

/// Explicit user resolution choice on a conflict.
public enum SwitchSyncConflictResolution: Equatable, Sendable {
    case preferSwitch
    case preferCloud
}

/// Snapshot pair bound to the user's conflict choice (CR-09: any change on either side during confirmation forces re-confirmation).
public struct SwitchSyncExpectedSnapshots: Equatable, Sendable {
    public var cloudHash: String?
    public var switchHash: String?

    public init(cloudHash: String?, switchHash: String?) {
        self.cloudHash = cloudHash
        self.switchHash = switchHash
    }
}

/// Coordinates safe transfers between Switch LAN sync and single-file iCloud `save.dmsync`.
public enum SwitchSyncCoordinator {
    /// CR-10: Resolves and pins the active Switch user UID:
    /// - Rejects empty user lists from `GET_INFO`.
    /// - Never silently switches away if the pinned UID disappears from the Switch.
    /// - Throws on persistence failure instead of swallowing errors with `try?`.
    public static func resolvePinnedUserUID(
        explicitUID: String,
        deviceID: String,
        client: SwitchSyncClient,
        registry: SwitchDeviceRegistry?
    ) throws -> String {
        let trimmedExplicit = explicitUID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let storedPinned = registry?.device(id: deviceID)?.preferredUserUID?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let pinnedCandidate = !trimmedExplicit.isEmpty ? trimmedExplicit : (storedPinned ?? "")

        let info = try client.getInfo()
        let validUsers = info.users.compactMap { user -> String? in
            let u = user.uid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return u.isEmpty ? nil : u
        }
        guard !validUsers.isEmpty else {
            throw SwitchSyncError.notFound("No Switch user profiles available on Switch.")
        }

        if !pinnedCandidate.isEmpty {
            guard validUsers.contains(pinnedCandidate) else {
                throw SwitchSyncError.notFound("Pinned Switch user \(pinnedCandidate) no longer exists on Switch; please re-select a Switch user.")
            }
            if storedPinned == nil || storedPinned?.isEmpty == true {
                try registry?.updatePreferredUserUID(pinnedCandidate, forDeviceID: deviceID)
            }
            return pinnedCandidate
        }

        let firstUID = validUsers[0]
        try registry?.updatePreferredUserUID(firstUID, forDeviceID: deviceID)
        return firstUID
    }

    /// Resolve the account and query its status on the same authenticated connection.
    public static func queryTitle(
        device: SwitchDeviceRecord, titleID: String, includeDevice: Bool,
        client: SwitchSyncClient, registry: SwitchDeviceRegistry?
    ) throws -> (resolvedUID: String, response: QuerySavesResponse, item: SaveStatusItem) {
        let uid = try resolvePinnedUserUID(explicitUID: device.preferredUserUID ?? "", deviceID: device.deviceID,
                                           client: client, registry: registry)
        let response = try client.querySaves(titleIDs: [titleID.uppercased()], userUID: uid, includeDevice: includeDevice)
        guard let item = response.items.first(where: { $0.titleID.caseInsensitiveCompare(titleID) == .orderedSame }) else {
            throw SwitchSyncError.protocolError("Missing title status for \(titleID).")
        }
        return (uid, response, item)
    }

    public static func syncTitle(
        deviceID: String,
        titleID: String,
        client: SwitchSyncClient,
        registry: SwitchDeviceRegistry,
        cloudFolder: URL,
        slot: Int = 1,
        userUID: String = "",
        includeDevice: Bool = true,
        resolution: SwitchSyncConflictResolution? = nil,
        expectedSnapshots: SwitchSyncExpectedSnapshots? = nil,
        authorization: SwitchManualWriteAuthorization? = nil,
        directionPolicy: SwitchSyncDirectionPolicy = .bidirectional,
        backupHooks: SwitchSyncBackupHooks? = nil,
        shouldAbortBeforeWrite: (@Sendable () -> Bool)? = nil,
        cloudDownloadTimeout: TimeInterval = 4.0,
        diagLog: SyncDiagnosticLog? = nil,
        allowSkippingRoutineWirelessBackup: Bool = false,
        fileManager fm: FileManager = .default
    ) throws -> SwitchTitleSyncOutcome {
        let upperTitle = titleID.uppercased()
        if let auth = authorization {
            guard auth.deviceID.caseInsensitiveCompare(deviceID) == .orderedSame,
                  auth.titleID.caseInsensitiveCompare(upperTitle) == .orderedSame,
                  auth.slot == max(1, slot),
                  auth.includeDevice == includeDevice else {
                throw SwitchSyncError.authorizationStale("Manual sync target changed after confirmation.")
            }
            guard auth.direction == .switchToCloud || auth.direction == .cloudToSwitch else {
                throw SwitchSyncError.authorizationStale("Manual authorization direction does not match cloud relay.")
            }
        }
        let effectiveUserUID = try resolvePinnedUserUID(
            explicitUID: userUID,
            deviceID: deviceID,
            client: client,
            registry: registry
        )
        if let auth = authorization, let expectedUID = auth.expectedUserUID, !expectedUID.isEmpty,
           expectedUID.caseInsensitiveCompare(effectiveUserUID) != .orderedSame {
            throw SwitchSyncError.authorizationStale("Switch user profile changed after confirmation.")
        }
        let query = try client.querySaves(titleIDs: [upperTitle], userUID: effectiveUserUID, includeDevice: includeDevice)
        guard let item = query.items.first(where: { $0.titleID.caseInsensitiveCompare(upperTitle) == .orderedSame }) else {
            throw SwitchSyncError.protocolError("Switch response did not include \(upperTitle).")
        }
        if item.busy || query.paused == true || !query.runningTitle.isEmpty {
            return .skippedBusy(runningTitle: query.runningTitle)
        }
        if !item.error.isEmpty {
            throw SwitchSyncError.remoteError(code: "ERR_QUERY", message: item.error)
        }

        let missPolicy: PrePushSwitchBackup.MissPolicy =
            (allowSkippingRoutineWirelessBackup && resolution != .preferCloud)
            ? .skipWirelessPull
            : .pullFromSwitch

        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: upperTitle, slot: slot)
        if let auth = authorization, let expectedCloudPath = auth.cloudFilePath,
           cloudFile.standardizedFileURL.path != expectedCloudPath {
            throw SwitchSyncError.authorizationStale("Cloud save path changed after confirmation.")
        }
        let scope = SwitchSyncScope(
            deviceID: deviceID,
            titleID: upperTitle,
            userUID: effectiveUserUID,
            slot: slot,
            includeDevice: includeDevice,
            cloudFileURL: cloudFile
        )
        let switchSnapshot = item.snapshot
        let existingMeta = registry.loadRelayMetadata(scope: scope)
        let baseHash = existingMeta?.lastSyncedHash

        // CR-07 + CODE-02: Reuse iCloud placeholder detection and bounded download; unreachable, unreadable, or evicted files abort instead of acting as empty.
        let cloudInspection = DMSyncArchive.inspectCloudArchive(
            in: cloudFolder,
            cloudFile: cloudFile,
            expectedTitleID: upperTitle,
            downloadTimeout: cloudDownloadTimeout,
            fileManager: fm
        )

        let cloudSnapshot: DMSyncSnapshot
        let cloudCanonicalSnapshot: DMSyncSnapshot
        let cloudVersion: DMSyncCloudVersion
        let cloudCorrupt: Bool
        let actualCloudState: SwitchExpectedEntityState

        switch cloudInspection {
        case .placeholder(let reason), .unreadable(let reason):
            throw SwitchSyncError.ioFailed(reason)
        case .absent(let version):
            cloudSnapshot = .empty
            cloudCanonicalSnapshot = .empty
            cloudVersion = version
            cloudCorrupt = false
            actualCloudState = .absent
        case .corrupt(let version):
            cloudSnapshot = .empty
            cloudCanonicalSnapshot = .empty
            cloudVersion = version
            cloudCorrupt = true
            actualCloudState = .corrupt(rawFileSHA256: version.rawFileSHA256)
        case .valid(let result, let version):
            cloudSnapshot = result.snapshot
            cloudCanonicalSnapshot = DMSyncSnapshot(
                hash: result.canonicalNativeHash ?? result.snapshot.hash,
                saved: result.snapshot.saved,
                device: result.snapshot.device,
                titleID: result.snapshot.titleID
            )
            cloudVersion = version
            cloudCorrupt = false
            actualCloudState = result.snapshot.hash.map { .present(hash: $0) } ?? .absent
        }

        let actualSwitchState: SwitchExpectedEntityState = switchSnapshot.hash.map { .present(hash: $0) } ?? .absent

        // CODE-01: Manual write paths must strictly verify the immutable authorization snapshot (direction, device, slot, path, existence, version/corrupt hash).
        // Any drift throws authorizationStale with zero writes and never flips direction.
        if let auth = authorization {
            guard auth.expectedSwitchState == actualSwitchState else {
                throw SwitchSyncError.authorizationStale("Switch save state changed after confirmation.")
            }
            guard let expectedCloud = auth.expectedCloudState, expectedCloud == actualCloudState else {
                throw SwitchSyncError.authorizationStale("Cloud save state changed after confirmation.")
            }
            switch auth.direction {
            case .switchToCloud:
                guard switchSnapshot.hash != nil else {
                    throw SwitchSyncError.authorizationStale("Switch save is missing; refusing to write cloud.")
                }
                if !cloudCorrupt, cloudCanonicalSnapshot.hash == switchSnapshot.hash {
                    return try recordAlreadyInStep(
                        scope: scope,
                        item: item,
                        canonicalHash: cloudCanonicalSnapshot.hash,
                        rawCloudHash: cloudSnapshot.hash,
                        switchSnapshot: switchSnapshot,
                        registry: registry
                    )
                }
                return try guardedPullSwitchToCloud(
                    scope: scope,
                    item: item,
                    expectedCloudVersion: cloudVersion,
                    cloudHash: cloudSnapshot.hash,
                    switchHash: switchSnapshot.hash,
                    client: client,
                    registry: registry,
                    cloudFolder: cloudFolder,
                    cloudFile: cloudFile,
                    directionPolicy: directionPolicy,
                    backupHooks: backupHooks,
                    shouldAbortBeforeWrite: shouldAbortBeforeWrite,
                    diagLog: diagLog,
                    fileManager: fm
                )

            case .cloudToSwitch:
                if cloudCorrupt {
                    throw SwitchSyncError.corruptArchive("Cloud save.dmsync is corrupted.")
                }
                guard cloudSnapshot.hash != nil else {
                    throw SwitchSyncError.authorizationStale("Cloud save is missing; refusing to overwrite Switch.")
                }
                if cloudCanonicalSnapshot.hash == switchSnapshot.hash {
                    return try recordAlreadyInStep(
                        scope: scope,
                        item: item,
                        canonicalHash: cloudCanonicalSnapshot.hash,
                        rawCloudHash: cloudSnapshot.hash,
                        switchSnapshot: switchSnapshot,
                        registry: registry
                    )
                }
                return try guardedPushCloudToSwitch(
                    scope: scope,
                    expectedSwitchHash: switchSnapshot.hash ?? "",
                    cloudHash: cloudSnapshot.hash,
                    switchHash: switchSnapshot.hash,
                    cloudFile: cloudFile,
                    client: client,
                    registry: registry,
                    directionPolicy: directionPolicy,
                    backupHooks: backupHooks,
                    shouldAbortBeforeWrite: shouldAbortBeforeWrite,
                    diagLog: diagLog,
                    missPolicy: missPolicy,
                    fileManager: fm
                )

            case .switchToLocal, .localToSwitch:
                throw SwitchSyncError.authorizationStale("Direct transfer authorization cannot execute cloud relay.")
            }
        }

        // CR-09 + CODE-01: Honor explicit `expectedSnapshots` even when resolution is nil.
        if let expected = expectedSnapshots {
            if cloudCorrupt && expected.cloudHash != nil {
                return .conflict(cloudHash: nil, switchHash: switchSnapshot.hash)
            }
            if expected.cloudHash != cloudSnapshot.hash || expected.switchHash != switchSnapshot.hash {
                return .conflict(cloudHash: cloudSnapshot.hash, switchHash: switchSnapshot.hash)
            }
        }

        // CR-09: Disallow reversing direction when an explicit conflict resolution is supplied.
        if let resolution {
            switch resolution {
            case .preferSwitch:
                guard switchSnapshot.hash != nil else {
                    return .conflict(cloudHash: cloudSnapshot.hash, switchHash: nil)
                }
                if !cloudCorrupt, cloudCanonicalSnapshot.hash == switchSnapshot.hash {
                    return try recordAlreadyInStep(
                        scope: scope,
                        item: item,
                        canonicalHash: cloudCanonicalSnapshot.hash,
                        rawCloudHash: cloudSnapshot.hash,
                        switchSnapshot: switchSnapshot,
                        registry: registry
                    )
                }
                return try guardedPullSwitchToCloud(
                    scope: scope,
                    item: item,
                    expectedCloudVersion: cloudVersion,
                    cloudHash: cloudSnapshot.hash,
                    switchHash: switchSnapshot.hash,
                    client: client,
                    registry: registry,
                    cloudFolder: cloudFolder,
                    cloudFile: cloudFile,
                    directionPolicy: directionPolicy,
                    backupHooks: backupHooks,
                    shouldAbortBeforeWrite: shouldAbortBeforeWrite,
                    diagLog: diagLog,
                    fileManager: fm
                )

            case .preferCloud:
                if cloudCorrupt {
                    throw SwitchSyncError.corruptArchive("Cloud save.dmsync is corrupted.")
                }
                guard cloudSnapshot.hash != nil else {
                    // Never upload the Switch save to the cloud when the cloud copy is absent (CR-09).
                    return .conflict(cloudHash: nil, switchHash: switchSnapshot.hash)
                }
                if cloudCanonicalSnapshot.hash == switchSnapshot.hash {
                    return try recordAlreadyInStep(
                        scope: scope,
                        item: item,
                        canonicalHash: cloudCanonicalSnapshot.hash,
                        rawCloudHash: cloudSnapshot.hash,
                        switchSnapshot: switchSnapshot,
                        registry: registry
                    )
                }
                return try guardedPushCloudToSwitch(
                    scope: scope,
                    expectedSwitchHash: switchSnapshot.hash ?? "",
                    cloudHash: cloudSnapshot.hash,
                    switchHash: switchSnapshot.hash,
                    cloudFile: cloudFile,
                    client: client,
                    registry: registry,
                    directionPolicy: directionPolicy,
                    backupHooks: backupHooks,
                    shouldAbortBeforeWrite: shouldAbortBeforeWrite,
                    diagLog: diagLog,
                    missPolicy: missPolicy,
                    fileManager: fm
                )
            }
        }

        if cloudCorrupt {
            return .conflict(cloudHash: nil, switchHash: switchSnapshot.hash)
        }

        // CR-06b: Compare the cloud canonicalNativeHash with the Switch native hash in the same domain while keeping raw cloudSnapshot.hash for CAS/freeze checks.
        // Ensures archives containing guest-name aliases converge immediately after push without false bothChanged conflicts.
        let decision = ThreeWaySync.decide(local: cloudCanonicalSnapshot, baseHash: baseHash, remote: switchSnapshot)

        switch decision {
        case .same:
            return try recordAlreadyInStep(
                scope: scope,
                item: item,
                canonicalHash: cloudCanonicalSnapshot.hash,
                rawCloudHash: cloudSnapshot.hash,
                switchSnapshot: switchSnapshot,
                registry: registry
            )

        case .onlyRemoteChanged:
            return try guardedPullSwitchToCloud(
                scope: scope,
                item: item,
                expectedCloudVersion: cloudVersion,
                cloudHash: cloudSnapshot.hash,
                switchHash: switchSnapshot.hash,
                client: client,
                registry: registry,
                cloudFolder: cloudFolder,
                cloudFile: cloudFile,
                directionPolicy: directionPolicy,
                backupHooks: backupHooks,
                shouldAbortBeforeWrite: shouldAbortBeforeWrite,
                diagLog: diagLog,
                fileManager: fm
            )

        case .onlyLocalChanged, .noRemoteSave:
            // Auto-sync guard aligned with switch_save.cpp (res.exists = meta.files > 0):
            // Skip when the Switch has no save files (no container or empty container) instead of blind-pushing or reporting ERR_NOT_FOUND.
            if !item.exists && authorization == nil && resolution == nil {
                return .skippedRemoteMissingContainer(titleID: scope.titleID)
            }
            return try guardedPushCloudToSwitch(
                scope: scope,
                expectedSwitchHash: switchSnapshot.hash ?? "",
                cloudHash: cloudSnapshot.hash,
                switchHash: switchSnapshot.hash,
                cloudFile: cloudFile,
                client: client,
                registry: registry,
                directionPolicy: directionPolicy,
                backupHooks: backupHooks,
                shouldAbortBeforeWrite: shouldAbortBeforeWrite,
                diagLog: diagLog,
                missPolicy: missPolicy,
                fileManager: fm
            )

        case .bothChanged, .missingRemoteSave, .missingLocalSave, .unreadable:
            return .conflict(cloudHash: cloudSnapshot.hash, switchHash: switchSnapshot.hash)
        }
    }

    private static func recordAlreadyInStep(
        scope: SwitchSyncScope,
        item: SaveStatusItem,
        canonicalHash: String?,
        rawCloudHash: String?,
        switchSnapshot: DMSyncSnapshot,
        registry: SwitchDeviceRegistry
    ) throws -> SwitchTitleSyncOutcome {
        try registry.updateRelayMetadata(scope: scope) { meta in
            // EXT-01: Save the previous hash before updating lastSwitchHash so a new zero-mtime save never inherits an older date.
            let previous = meta
            let previousSwitchHash = meta.lastSwitchHash
            meta.lastSyncedHash = canonicalHash
            meta.lastSwitchHash = switchSnapshot.hash
            meta.lastCloudHash = rawCloudHash
            meta.switchSaved = switchSnapshot.saved ?? (previousSwitchHash == switchSnapshot.hash ? meta.switchSaved : nil)
            meta.files = Int(item.files)
            meta.bytes = item.size
            meta.hasDeviceSave = item.hasDeviceSave
            meta.hasSizeRecord = item.hasSizeRecord
            if meta != previous || meta.lastSyncDate == nil { meta.lastSyncDate = Date() }
        }
        return .alreadyInStep(hash: canonicalHash, cloudRawHash: rawCloudHash)
    }

    /// Guards all PULL paths against `directionPolicy` (prevents `pushOnlyToSwitch` from pulling to cloud; R3-01 requires passing the abort token explicitly).
    private static func guardedPullSwitchToCloud(
        scope: SwitchSyncScope,
        item: SaveStatusItem,
        expectedCloudVersion: DMSyncCloudVersion,
        cloudHash: String?,
        switchHash: String?,
        client: SwitchSyncClient,
        registry: SwitchDeviceRegistry,
        cloudFolder: URL,
        cloudFile: URL,
        directionPolicy: SwitchSyncDirectionPolicy,
        backupHooks: SwitchSyncBackupHooks?,
        shouldAbortBeforeWrite: (@Sendable () -> Bool)?,
        diagLog: SyncDiagnosticLog? = nil,
        fileManager fm: FileManager = .default
    ) throws -> SwitchTitleSyncOutcome {
        guard directionPolicy == .bidirectional || directionPolicy == .pullOnlyFromSwitch else {
            // When a push-only check observes a newer Switch save, update trusted observation metadata without touching baselines.
            if let switchHash, !switchHash.isEmpty {
                _ = try? registry.updateRelayMetadata(scope: scope) { meta in
                    let previousSwitchHash = meta.lastSwitchHash
                    meta.lastSwitchHash = switchHash
                    meta.switchSaved = item.saved > 0
                        ? Date(timeIntervalSince1970: TimeInterval(item.saved))
                        : (previousSwitchHash == switchHash ? meta.switchSaved : nil)
                    meta.files = Int(item.files)
                    meta.bytes = item.size
                    meta.hasDeviceSave = item.hasDeviceSave
                    meta.hasSizeRecord = item.hasSizeRecord
                }
            }
            return .skippedRemoteNewer(cloudHash: cloudHash, switchHash: switchHash)
        }
        return try pullSwitchToCloud(
            scope: scope,
            item: item,
            expectedCloudVersion: expectedCloudVersion,
            client: client,
            registry: registry,
            cloudFolder: cloudFolder,
            cloudFile: cloudFile,
            backupHooks: backupHooks,
            shouldAbortBeforeWrite: shouldAbortBeforeWrite,
            diagLog: diagLog,
            fileManager: fm
        )
    }

    /// Guards all PUSH paths against `directionPolicy` (CR-09; R3-01 requires passing the abort token explicitly).
    private static func guardedPushCloudToSwitch(
        scope: SwitchSyncScope,
        expectedSwitchHash: String,
        cloudHash: String?,
        switchHash: String?,
        cloudFile: URL,
        client: SwitchSyncClient,
        registry: SwitchDeviceRegistry,
        directionPolicy: SwitchSyncDirectionPolicy,
        backupHooks: SwitchSyncBackupHooks?,
        shouldAbortBeforeWrite: (@Sendable () -> Bool)?,
        diagLog: SyncDiagnosticLog? = nil,
        missPolicy: PrePushSwitchBackup.MissPolicy = .pullFromSwitch,
        fileManager fm: FileManager = .default
    ) throws -> SwitchTitleSyncOutcome {
        guard directionPolicy == .bidirectional || directionPolicy == .pushOnlyToSwitch else {
            return .skippedLocalNewer(cloudHash: cloudHash, switchHash: switchHash)
        }
        return try pushCloudToSwitch(
            scope: scope,
            expectedSwitchHash: expectedSwitchHash,
            expectedCloudHash: cloudHash,
            cloudFile: cloudFile,
            client: client,
            registry: registry,
            backupHooks: backupHooks,
            shouldAbortBeforeWrite: shouldAbortBeforeWrite,
            missPolicy: missPolicy,
            fileManager: fm,
            diagLog: diagLog
        )
    }

    private static func pullSwitchToCloud(
        scope: SwitchSyncScope,
        item: SaveStatusItem,
        expectedCloudVersion: DMSyncCloudVersion,
        client: SwitchSyncClient,
        registry: SwitchDeviceRegistry,
        cloudFolder: URL,
        cloudFile: URL,
        backupHooks: SwitchSyncBackupHooks?,
        shouldAbortBeforeWrite: (@Sendable () -> Bool)?,
        diagLog: SyncDiagnosticLog? = nil,
        fileManager fm: FileManager
    ) throws -> SwitchTitleSyncOutcome {
        let tPullFlowStart = Date()
        // R2-05: Check the lifecycle abort token before starting network pull and cloud publish.
        if shouldAbortBeforeWrite?() == true {
            throw SwitchSyncError.operationCancelled("Sync cancelled before pulling from Switch.")
        }
        // Pull first into the scope-isolated relay path switch-saves/<device_id>/<TitleID>/scopes/<scopeKey>/relay.dmsync
        let relayURL = registry.relayArchiveURL(scope: scope)
        let tPullTransferStart = Date()
        let (archiveResult, _) = try client.pullSave(
            titleID: scope.titleID,
            userUID: scope.userUID,
            includeDevice: scope.includeDevice,
            to: relayURL,
            fileManager: fm
        )
        let pullTransferMs = Int((Date().timeIntervalSince(tPullTransferStart) * 1000).rounded())

        // CR-09: Verify the pulled archive hash matches item.hash from decision time; abort with conflict if the Switch changed meanwhile.
        if !item.hash.isEmpty, archiveResult.snapshot.hash != item.hash {
            _ = try? registry.updateRelayMetadata(scope: scope) { meta in
                let previousSwitchHash = meta.lastSwitchHash
                meta.lastSwitchHash = archiveResult.snapshot.hash
                meta.switchSaved = archiveResult.snapshot.saved
                    ?? (previousSwitchHash == archiveResult.snapshot.hash ? meta.switchSaved : nil)
                meta.files = archiveResult.files
                meta.bytes = archiveResult.bytes
                meta.hasDeviceSave = item.hasDeviceSave || archiveResult.hasDeviceSave
                meta.hasSizeRecord = archiveResult.hasSizeRecord
            }
            return .conflict(cloudHash: expectedCloudVersion.archiveHash, switchHash: archiveResult.snapshot.hash)
        }

        // Back up the old cloud archive under `<save>-backups/<timestamp> cloud` inside NSFileCoordinator before overwriting (CODE-13: explicit or scope-isolated).
        // Abort on backup failure and prune to 10 `cloud` backups only after publish succeeds.
        let effectiveBackupsRoot: URL
        if let explicitRoot = backupHooks?.backupsRoot {
            effectiveBackupsRoot = explicitRoot
        } else if backupHooks?.requireExplicitBackupsRoot == true {
            throw SwitchSyncError.ioFailed("Slot backup directory could not be resolved; refusing to overwrite cloud save.")
        } else {
            effectiveBackupsRoot = registry.relayBackupsRoot(scope: scope)
        }
        let nowDate = backupHooks?.now() ?? Date()
        let backupMeta = SwitchBackupMetadata(
            side: "cloud",
            deviceID: backupHooks?.deviceID ?? scope.deviceID,
            deviceName: backupHooks?.deviceName,
            playerSlot: backupHooks?.playerSlot ?? scope.slot,
            savedAt: nowDate
        )
        var createdCloudBackup: URL?
        var backupUnpackMs = 0

        // R2-05: Re-check the lifecycle abort token right before coordinated publish (once rename commits, finish cleanly).
        if shouldAbortBeforeWrite?() == true {
            throw SwitchSyncError.operationCancelled("Sync cancelled before publishing cloud save.")
        }
        // CR-08: Re-verify cloud version and existence inside NSFileCoordinator; preserve both copies and return conflict on concurrent writes.
        let tPublishStart = Date()
        var abortedBeforePublish = false
        let conflictBackupURL = registry.conflictArchiveURL(scope: scope)
        let publishOutcome = DMSyncArchive.publishVerifiedArchiveCoordinated(
            from: relayURL,
            to: cloudFile,
            cloudFolder: cloudFolder,
            expectedTitleID: scope.titleID,
            expectedVersion: expectedCloudVersion,
            conflictCopyDestination: conflictBackupURL,
            shouldAbortBeforeWrite: shouldAbortBeforeWrite,
            beforeReplace: { coordinatedCloudURL in
                if shouldAbortBeforeWrite?() == true {
                    abortedBeforePublish = true
                    throw SwitchSyncError.operationCancelled("Sync cancelled before replacing cloud save.")
                }
                try backupHooks?.beforeCloudBackupWrite?(coordinatedCloudURL)
                let tBackupStart = Date()
                createdCloudBackup = try SwitchSaveBackup.backupArchive(
                    at: coordinatedCloudURL,
                    toBackupsRoot: effectiveBackupsRoot,
                    side: "cloud",
                    now: nowDate,
                    prune: false,
                    metadata: backupMeta,
                    allowCorruptRescue: true,
                    fileManager: fm
                )
                backupUnpackMs = Int((Date().timeIntervalSince(tBackupStart) * 1000).rounded())
            },
            fileManager: fm
        )
        let publishMs = Int((Date().timeIntervalSince(tPublishStart) * 1000).rounded())
        if abortedBeforePublish {
            throw SwitchSyncError.operationCancelled("Sync cancelled before replacing cloud save.")
        }

        switch publishOutcome {
        case .published(let published):
            guard let hash = published.snapshot.hash else {
                throw SwitchSyncError.ioFailed("Published save.dmsync has no hash.")
            }
            if let createdCloudBackup {
                SwitchSaveBackup.pruneBackups(
                    in: effectiveBackupsRoot,
                    side: "cloud",
                    keep: SwitchSaveBackup.keepBackups,
                    protectedNames: [createdCloudBackup.lastPathComponent],
                    fileManager: fm
                )
            }
            try registry.updateRelayMetadata(scope: scope) { meta in
                meta.lastSyncedHash = hash
                meta.lastSwitchHash = hash
                meta.lastCloudHash = hash
                meta.lastSyncDate = Date()
                meta.switchSaved = published.snapshot.saved
                meta.files = archiveResult.files
                meta.bytes = archiveResult.bytes
                meta.hasDeviceSave = item.hasDeviceSave || archiveResult.hasDeviceSave
                meta.hasSizeRecord = archiveResult.hasSizeRecord
            }
            let totalPullMs = Int((Date().timeIntervalSince(tPullFlowStart) * 1000).rounded())
            diagLog?.record(
                component: "sync.coordinator",
                event: "pull_phase_timing",
                trigger: "switch_to_cloud",
                durationMs: totalPullMs,
                fields: [
                    "titleID": scope.titleID,
                    "bytes": String(archiveResult.bytes),
                    "files": String(archiveResult.files),
                    "pullTransferMs": String(pullTransferMs),
                    "backupUnpackMs": String(backupUnpackMs),
                    "publishMs": String(publishMs)
                ]
            )
            return .pulledFromSwitchToCloud(hash: hash, files: archiveResult.files)

        case .conflict(let currentCloudHash):
            // Keep the latest cloud copy and local relay/conflict copy; refresh observed hashes without changing baselines.
            _ = try? registry.updateRelayMetadata(scope: scope) { meta in
                meta.lastSwitchHash = archiveResult.snapshot.hash
                meta.lastCloudHash = currentCloudHash
                meta.switchSaved = archiveResult.snapshot.saved
                meta.files = archiveResult.files
                meta.bytes = archiveResult.bytes
                meta.hasDeviceSave = item.hasDeviceSave || archiveResult.hasDeviceSave
                meta.hasSizeRecord = archiveResult.hasSizeRecord
            }
            return .conflict(cloudHash: currentCloudHash, switchHash: archiveResult.snapshot.hash)

        case .failed(let reason):
            if shouldAbortBeforeWrite?() == true {
                throw SwitchSyncError.operationCancelled("Sync cancelled before replacing cloud save.")
            }
            throw SwitchSyncError.ioFailed(reason)
        }
    }

    private static func pushCloudToSwitch(
        scope: SwitchSyncScope,
        expectedSwitchHash: String,
        expectedCloudHash: String?,
        cloudFile: URL,
        client: SwitchSyncClient,
        registry: SwitchDeviceRegistry,
        backupHooks: SwitchSyncBackupHooks?,
        shouldAbortBeforeWrite: (@Sendable () -> Bool)?,
        missPolicy: PrePushSwitchBackup.MissPolicy = .pullFromSwitch,
        fileManager fm: FileManager,
        diagLog: SyncDiagnosticLog? = nil
    ) throws -> SwitchTitleSyncOutcome {
        let tPushStart = Date()
        if shouldAbortBeforeWrite?() == true {
            throw SwitchSyncError.operationCancelled("Sync cancelled before snapshotting cloud save for push.")
        }
        // CR-09: Freeze the outgoing copy and verify its hash immediately after confirmation so A->B edits never reach the Switch.
        let tSnapshotStart = Date()
        let stagingDir = registry.relayDirectory(scope: scope)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let frozenURL = stagingDir.appendingPathComponent("push-frozen-\(UUID().uuidString).dmsync", isDirectory: false)
        defer { try? fm.removeItem(at: frozenURL) }

        var copyError: Error?
        var coordError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: cloudFile, options: [], error: &coordError) { coordURL in
            do {
                try fm.copyItem(at: coordURL, to: frozenURL)
            } catch {
                copyError = error
            }
        }
        if let err = coordError ?? copyError {
            throw SwitchSyncError.ioFailed("Failed to snapshot cloud save before push: \(err.localizedDescription)")
        }

        guard let verified = DMSyncArchive.readArchive(at: frozenURL, into: nil),
              let frozenHash = verified.snapshot.hash, !frozenHash.isEmpty else {
            throw SwitchSyncError.corruptArchive("Cloud save.dmsync is unreadable or corrupted before push.")
        }
        let snapshotMs = Int((Date().timeIntervalSince(tSnapshotStart) * 1000).rounded())
        if let expectedCloudHash, !expectedCloudHash.isEmpty, frozenHash != expectedCloudHash {
            // Source cloud file drifted (A -> B) after confirmation; refuse to send B and return conflict for re-confirmation.
            return .conflict(
                cloudHash: frozenHash,
                switchHash: expectedSwitchHash.isEmpty ? nil : expectedSwitchHash
            )
        }

        // Before overwriting an existing Switch save, try reusing a matching local copy first.
        // Force/conflict overwrites must pull wirelessly on a miss and abort on failure; routine pushes skip purpose=backup.
        // Keep CAS `expected_hash` set to `expectedSwitchHash` to reject concurrent changes.
        let effectiveBackupsRoot: URL
        if let explicitRoot = backupHooks?.backupsRoot {
            effectiveBackupsRoot = explicitRoot
        } else if backupHooks?.requireExplicitBackupsRoot == true {
            throw SwitchSyncError.ioFailed("Slot backup directory could not be resolved; refusing to overwrite Switch save.")
        } else {
            effectiveBackupsRoot = registry.relayBackupsRoot(scope: scope)
        }
        let nowDate = backupHooks?.now() ?? Date()
        let backupMeta = SwitchBackupMetadata(
            side: "switch",
            deviceID: backupHooks?.deviceID ?? scope.deviceID,
            deviceName: backupHooks?.deviceName,
            playerSlot: backupHooks?.playerSlot ?? scope.slot,
            savedAt: nowDate
        )
        var createdSwitchBackup: URL?
        var backupPullMs = 0
        var backupUnpackMs = 0
        var backupSource = "none"
        if !expectedSwitchHash.isEmpty {
            do {
                let backup = try PrePushSwitchBackup.acquire(
                    expectedSwitchHash: expectedSwitchHash,
                    includeDevice: scope.includeDevice,
                    titleID: scope.titleID,
                    backupsRoot: effectiveBackupsRoot,
                    cloudFile: cloudFile,
                    relayArchive: registry.relayArchiveURL(scope: scope),
                    pullBackup: { dest in
                        let (pulledOld, _) = try client.pullSave(
                            titleID: scope.titleID,
                            userUID: scope.userUID,
                            includeDevice: scope.includeDevice,
                            purpose: "backup",
                            to: dest,
                            fileManager: fm
                        )
                        return pulledOld.snapshot.hash ?? ""
                    },
                    backupMeta: backupMeta,
                    now: nowDate,
                    beforeWrite: backupHooks?.beforeSwitchBackupWrite,
                    missPolicy: missPolicy,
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
            } catch SwitchSyncError.hashMismatch(let currentHash, _) {
                _ = try? registry.updateRelayMetadata(scope: scope) { meta in
                    meta.lastSwitchHash = currentHash
                }
                return .conflict(cloudHash: frozenHash, switchHash: currentHash)
            }
            let requery = try client.querySaves(
                titleIDs: [scope.titleID],
                userUID: scope.userUID,
                includeDevice: scope.includeDevice
            )
            let latestHash = requery.items.first(where: { $0.titleID.caseInsensitiveCompare(scope.titleID) == .orderedSame })?.hash ?? ""
            if latestHash != expectedSwitchHash {
                return .conflict(cloudHash: frozenHash, switchHash: latestHash.isEmpty ? nil : latestHash)
            }
        }

        // R2-05: Re-check the lifecycle abort token before pushing to the Switch so stale background generations never write.
        if shouldAbortBeforeWrite?() == true {
            throw SwitchSyncError.operationCancelled("Sync cancelled before pushing save to Switch.")
        }
        let tTransferStart = Date()
        let ok = try client.pushSave(
            archiveURL: frozenURL,
            titleID: scope.titleID,
            userUID: scope.userUID,
            expectedHash: expectedSwitchHash,
            includeDevice: scope.includeDevice
        )
        let pushTransferMs = Int((Date().timeIntervalSince(tTransferStart) * 1000).rounded())
        let totalPushMs = Int((Date().timeIntervalSince(tPushStart) * 1000).rounded())
        diagLog?.record(
            component: "sync.coordinator",
            event: "push_phase_timing",
            trigger: "cloud_to_switch",
            durationMs: totalPushMs,
            fields: [
                "titleID": scope.titleID,
                "bytes": String(verified.bytes),
                "files": String(verified.files),
                "snapshotMs": String(snapshotMs),
                "backupPullMs": String(backupPullMs),
                "backupUnpackMs": String(backupUnpackMs),
                "backupSource": backupSource,
                "pushTransferMs": String(pushTransferMs)
            ]
        )
        // CR-06: Verify ok.hash == frozenHash for guest-free archives, or ok.hash == canonicalNativeHash when guest-name aliases are present.
        let expectedSwitchPostHash = verified.canonicalNativeHash ?? frozenHash
        if ok.hash != expectedSwitchPostHash {
            _ = try? registry.updateRelayMetadata(scope: scope) { meta in
                meta.lastSwitchHash = ok.hash
                meta.lastCloudHash = frozenHash
                meta.switchSaved = verified.snapshot.saved
                meta.files = verified.files
                meta.bytes = verified.bytes
                meta.hasDeviceSave = verified.hasDeviceSave
                meta.hasSizeRecord = verified.hasSizeRecord
            }
            throw SwitchSyncError.protocolError("Switch post-commit hash (\(ok.hash)) disagreed with expected canonical hash (\(expectedSwitchPostHash)).")
        }
        if let createdSwitchBackup {
            SwitchSaveBackup.pruneBackups(
                in: effectiveBackupsRoot,
                side: "switch",
                keep: SwitchSaveBackup.keepBackups,
                protectedNames: [createdSwitchBackup.lastPathComponent],
                fileManager: fm
            )
        }
        try registry.updateRelayMetadata(scope: scope) { meta in
            // CR-06b: Advance the shared baseline to the canonical native hash ok.hash while keeping raw cloud hash in lastCloudHash,
            // ensuring guest-name archives converge immediately and later single-side edits resolve cleanly.
            meta.lastSyncedHash = ok.hash
            meta.lastSwitchHash = ok.hash
            meta.lastCloudHash = frozenHash
            meta.lastSyncDate = Date()
            meta.switchSaved = verified.snapshot.saved
            meta.files = verified.files
            meta.bytes = verified.bytes
            meta.hasDeviceSave = verified.hasDeviceSave
            meta.hasSizeRecord = verified.hasSizeRecord
        }
        _ = PrePushSwitchBackup.rememberPushedArchive(
            at: frozenURL,
            relayArchive: registry.relayArchiveURL(scope: scope),
            expectedHash: ok.hash,
            titleID: scope.titleID,
            includeDevice: scope.includeDevice,
            fileManager: fm
        )
        return .pushedFromCloudToSwitch(hash: ok.hash, generation: ok.generation, frozenCloudHash: frozenHash)
    }
}
