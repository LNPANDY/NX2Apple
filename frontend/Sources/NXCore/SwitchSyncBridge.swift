import Darwin
import Foundation
import SwitchSaveSync

/// Consistency classification comparing one Switch against Mac local or iCloud saves.
package enum SwitchSaveConsistency: String, Equatable, Sendable {
    case synced
    case switchNewer
    case localNewer
    case conflict
    case noSave

    package var labelKey: String {
        switch self {
        case .synced: return "switchSync.consistency.synced"
        case .switchNewer: return "switchSync.consistency.switchNewer"
        case .localNewer: return "switchSync.consistency.localNewer"
        case .conflict: return "switchSync.consistency.conflict"
        case .noSave: return "switchSync.consistency.noSave"
        }
    }
}

/// Live or offline-cached status of one game on one Switch.
package struct SwitchGameDeviceStatus: Equatable, Sendable, Identifiable {
    package var id: String { deviceID }
    package var deviceID: String
    package var deviceName: String
    package var model: String
    package var host: String?
    package var port: UInt16
    package var isOnline: Bool
    package var isGameBusy: Bool
    package var isPaused: Bool
    package var runningTitle: String
    package var switchHash: String?
    package var cloudHash: String?
    package var cloudCanonicalHash: String?
    package var cloudState: SwitchCloudState
    package var cloudSaved: Date?
    package var localHash: String?
    package var localSaved: Date?
    package var switchSaved: Date?
    package var switchBytes: UInt64
    package var switchFiles: Int
    package var consistency: SwitchSaveConsistency
    package var lastSyncDate: Date?
    package var isFromOfflineCache: Bool
    package var isFreshQuery: Bool
    package var hasBase: Bool
    package var resolvedUID: String?
    package var authFailed: Bool
    package var authFailureReason: SwitchAuthFailureReason?
    package var errorMessage: String?

    package init(
        deviceID: String,
        deviceName: String,
        model: String,
        host: String?,
        port: UInt16,
        isOnline: Bool,
        isGameBusy: Bool,
        isPaused: Bool = false,
        runningTitle: String,
        switchHash: String?,
        cloudHash: String? = nil,
        cloudCanonicalHash: String? = nil,
        cloudState: SwitchCloudState = .disabled,
        cloudSaved: Date? = nil,
        localHash: String? = nil,
        localSaved: Date? = nil,
        switchSaved: Date?,
        switchBytes: UInt64,
        switchFiles: Int,
        consistency: SwitchSaveConsistency,
        lastSyncDate: Date?,
        isFromOfflineCache: Bool,
        isFreshQuery: Bool? = nil,
        hasBase: Bool = false,
        resolvedUID: String? = nil,
        authFailed: Bool = false,
        authFailureReason: SwitchAuthFailureReason? = nil,
        errorMessage: String? = nil
    ) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.model = model
        self.host = host
        self.port = port
        self.isOnline = isOnline
        self.isGameBusy = isGameBusy
        self.isPaused = isPaused
        self.runningTitle = runningTitle
        self.switchHash = switchHash
        self.cloudHash = cloudHash
        self.cloudCanonicalHash = cloudCanonicalHash ?? cloudHash
        self.cloudState = cloudState
        self.cloudSaved = cloudSaved
        self.localHash = localHash
        self.localSaved = localSaved
        self.switchSaved = switchSaved
        self.switchBytes = switchBytes
        self.switchFiles = switchFiles
        self.consistency = consistency
        self.lastSyncDate = lastSyncDate
        self.isFromOfflineCache = isFromOfflineCache
        self.isFreshQuery = isFreshQuery ?? (isOnline && !isFromOfflineCache && !authFailed)
        self.hasBase = hasBase
        self.resolvedUID = resolvedUID
        self.authFailed = authFailed
        self.authFailureReason = authFailureReason
        self.errorMessage = errorMessage
    }

    package var shortDeviceID: String {
        String(deviceID.suffix(4)).uppercased()
    }

    /// Treats any valid hash, file count, or byte count as an existing save on Switch (HOS saves may omit POSIX mtime).
    package var hasSwitchSave: Bool {
        !(switchHash ?? "").isEmpty || switchFiles > 0 || switchBytes > 0
    }

    package var hasCloudSave: Bool {
        if case .valid = cloudState { return true }
        return !(cloudHash ?? "").isEmpty
    }

    package var expectedSwitchState: SwitchExpectedEntityState {
        if let hash = switchHash, !hash.isEmpty {
            return .present(hash: hash)
        }
        return .absent
    }

    package var expectedLocalState: SwitchExpectedEntityState {
        if let hash = localHash, !hash.isEmpty {
            return .present(hash: hash)
        }
        return .absent
    }
}

/// Per-game context needed for automatic relay sync to iCloud after a Switch game exits.
package struct SwitchAutoSyncContext: Sendable {
    package let titleID: String
    package let localSave: URL
    package let cloudFolder: URL?
    package let slot: Int
    package let includeDevice: Bool
    package let configGeneration: UInt64
    package let isMacGameRunning: @Sendable () -> Bool
    package let hasPendingMacCloudConflict: @Sendable () -> Bool

    package init(
        titleID: String,
        localSave: URL,
        cloudFolder: URL?,
        slot: Int,
        includeDevice: Bool,
        configGeneration: UInt64 = 0,
        isMacGameRunning: @escaping @Sendable () -> Bool,
        hasPendingMacCloudConflict: @escaping @Sendable () -> Bool = { false }
    ) {
        self.titleID = titleID
        self.localSave = localSave
        self.cloudFolder = cloudFolder
        self.slot = slot
        self.includeDevice = includeDevice
        self.configGeneration = configGeneration
        self.isMacGameRunning = isMacGameRunning
        self.hasPendingMacCloudConflict = hasPendingMacCloudConflict
    }
}

package enum SwitchBridgeFailure: Error, Equatable, Sendable {
    case gameRunningOnMac
    case gameRunningOnSwitch(String)
    case pendingPullJournal
    case saveLocked
    case missingHostOrKey
    case emptyLocalSave
    case switchSaveNotFound
    case conflict(currentSwitchHash: String?)
    case authorizationStale(String)
    case deviceNotReady(String)
    case corruptArchive
    case ioFailed(String)
}

/// Process-wide non-blocking `<save>.lock` handle (aligned with `save_store_acquire_temp` in `engine/dm/host/save_sync.c`).
package final class SaveStoreLockHandle {
    private var fd: Int32

    private init(fd: Int32) {
        self.fd = fd
    }

    deinit {
        release()
    }

    package func release() {
        if fd >= 0 {
            _ = flock(fd, LOCK_UN)
            close(fd)
            fd = -1
        }
    }

    package static func acquire(save: URL) -> SaveStoreLockHandle? {
        let parent = save.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let lockPath = save.path + ".lock"
        let fd = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { return nil }
        while flock(fd, LOCK_EX | LOCK_NB) < 0 {
            if errno == EINTR { continue }
            close(fd)
            return nil
        }
        return SaveStoreLockHandle(fd: fd)
    }
}

/// R2-06: Unified Mac local <-> iCloud `save.dmsync` relation shared by UI and the auto-sync pause guard
/// (uses raw hashes and `<save>.sync` only, never mixing in Switch `canonicalNativeHash`).
package enum MacCloudRelation: Equatable, Sendable {
    case pendingPullJournal
    case disabled
    case configInvalid
    case placeholder
    case unreadable
    case corrupt
    case bothEmpty
    case onlyLocal
    case onlyCloud
    case inStep
    case macNewer
    case cloudNewer
    case conflict

    /// Pause automatic writes to Switch whenever the Mac baseline has an unresolved conflict, corrupt cloud save, or pending `.pull` journal.
    package var pausesSwitchAutoWrite: Bool {
        switch self {
        case .conflict, .corrupt, .pendingPullJournal:
            return true
        case .disabled, .configInvalid, .placeholder, .unreadable, .bothEmpty, .onlyLocal, .onlyCloud, .inStep, .macNewer, .cloudNewer:
            return false
        }
    }
}

/// Mac-side Switch sync bridge enforcing `<save>.lock`, `<save>.pull`, `<save>-backups/`, `<save>.sync`, and running-game guards.
package enum SwitchSyncBridge {
    /// R2-06: Shared Mac <-> iCloud decision helper called by both `UnifiedDeviceSavesModel.macBaseline` and `SwitchAutoSyncContext.hasPendingMacCloudConflict`.
    /// - Uses `cloudState.rawHash` (same domain as `save_sync.c` and `<save>.sync`) to avoid guest-name false positives.
    /// - Any one-sided absence with a baseline (`baseHash != nil`) is classified as `.conflict`.
    package static func evaluateMacCloudRelation(
        localHash: String?,
        baseHash: String?,
        cloudState: SwitchCloudState,
        hasPendingPullJournal: Bool
    ) -> MacCloudRelation {
        if hasPendingPullJournal { return .pendingPullJournal }
        let hasLocal = !(localHash ?? "").isEmpty
        let hasBase = !(baseHash ?? "").isEmpty

        switch cloudState {
        case .disabled:
            return .disabled
        case .configInvalid:
            return .configInvalid
        case .placeholder:
            return .placeholder
        case .unreadable:
            return .unreadable
        case .corrupt:
            return .corrupt
        case .absent:
            if !hasLocal { return .bothEmpty }
            return hasBase ? .conflict : .onlyLocal
        case .valid(let rawCloudHash, _, _, _, _, _):
            if !hasLocal {
                return hasBase ? .conflict : .onlyCloud
            }
            let localSnap = DMSyncSnapshot(hash: localHash)
            let cloudSnap = DMSyncSnapshot(hash: rawCloudHash)
            switch ThreeWaySync.decide(local: localSnap, baseHash: baseHash, remote: cloudSnap) {
            case .same:
                return .inStep
            case .onlyLocalChanged, .noRemoteSave:
                return .macNewer
            case .onlyRemoteChanged:
                return .cloudNewer
            case .bothChanged, .missingRemoteSave, .missingLocalSave, .unreadable:
                return .conflict
            }
        }
    }

    package static func classifyConsistency(
        localOrCloudHash: String?,
        baseHash: String?,
        switchHash: String?
    ) -> SwitchSaveConsistency {
        let local = DMSyncSnapshot(hash: localOrCloudHash)
        let remote = DMSyncSnapshot(hash: switchHash)
        let l = local.hash ?? ""
        let r = remote.hash ?? ""
        if l.isEmpty && r.isEmpty { return .noSave }
        switch ThreeWaySync.decide(local: local, baseHash: baseHash, remote: remote) {
        case .same: return .synced
        case .onlyRemoteChanged: return .switchNewer
        case .onlyLocalChanged, .noRemoteSave: return .localNewer
        case .bothChanged, .missingRemoteSave, .missingLocalSave, .unreadable: return .conflict
        }
    }

    /// CODE-02: Unified cloud check sharing `DMSyncArchive.inspectCloudArchive` (never falls back to header hash or localHash).
    package static func inspectCloudState(
        cloudFolder: URL?,
        cloudConfigInvalidReason: String? = nil,
        titleID: String,
        slot: Int,
        downloadTimeout: TimeInterval = 0.0,
        fileManager fm: FileManager = .default
    ) -> SwitchCloudState {
        if let invalid = cloudConfigInvalidReason, !invalid.isEmpty {
            return .configInvalid(reason: invalid)
        }
        guard let cloudFolder else {
            return .disabled
        }
        let upper = titleID.uppercased()
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: upper, slot: slot)
        switch DMSyncArchive.inspectCloudArchive(
            in: cloudFolder,
            cloudFile: cloudFile,
            expectedTitleID: upper,
            downloadTimeout: downloadTimeout,
            fileManager: fm
        ) {
        case .absent:
            return .absent
        case .placeholder(let reason):
            return .placeholder(reason: reason)
        case .unreadable(let reason):
            return .unreadable(reason: reason)
        case .corrupt(let version):
            return .corrupt(rawFileSHA256: version.rawFileSHA256)
        case .valid(let result, _):
            guard let rawHash = result.snapshot.hash, !rawHash.isEmpty else {
                return .absent
            }
            return .valid(
                rawHash: rawHash,
                canonicalHash: result.canonicalNativeHash ?? rawHash,
                saved: result.snapshot.saved,
                device: result.snapshot.device,
                files: result.files,
                bytes: result.bytes
            )
        }
    }

    package static func pullSwitchToMacLocal(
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
        fileManager fm: FileManager = .default
    ) throws -> (hash: String, files: Int, backupURL: URL?) {
        let detailed = try pullSwitchToMacLocalDetailed(
            device: device,
            host: host,
            titleID: titleID,
            localSave: localSave,
            slot: slot,
            includeDevice: includeDevice,
            cloudFile: cloudFile,
            authorization: authorization,
            registry: registry,
            transport: transport,
            isMacGameRunning: isMacGameRunning,
            now: now,
            fileManager: fm
        )
        return (detailed.hash, detailed.files, detailed.backupURL)
    }

    /// Manual direct pull (B02): single pre-check session with safe same-content short-circuit keeping full conflict and authorization guards.
    package static func pullSwitchToMacLocalDetailed(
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
        opID: String? = nil
    ) throws -> (hash: String, files: Int, backupURL: URL?, skipped: Bool, switchSaved: Date?, switchBytes: UInt64) {
        let tStart = Date()
        let upperTitle = titleID.uppercased()
        if let auth = authorization {
            guard auth.direction == .switchToLocal,
                  auth.deviceID.caseInsensitiveCompare(device.deviceID) == .orderedSame,
                  auth.titleID.caseInsensitiveCompare(upperTitle) == .orderedSame,
                  auth.slot == max(1, slot),
                  auth.includeDevice == includeDevice else {
                throw SwitchBridgeFailure.authorizationStale("Direct pull target changed after confirmation.")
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

        let currentLocalHash = CloudSaveCheck.localSave(save: localSave, includeDevice: includeDevice)?.hash
        let actualLocalState: SwitchExpectedEntityState = currentLocalHash.map { .present(hash: $0) } ?? .absent
        if let auth = authorization, let expectedLocal = auth.expectedLocalState, expectedLocal != actualLocalState {
            throw SwitchBridgeFailure.authorizationStale("Local save changed after confirmation.")
        }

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
        if queried.item.busy || queried.response.paused == true || !queried.response.runningTitle.isEmpty {
            throw SwitchBridgeFailure.gameRunningOnSwitch(queried.response.runningTitle)
        }
        if !queried.item.error.isEmpty {
            throw SwitchBridgeFailure.ioFailed(queried.item.error)
        }
        guard queried.item.exists, !queried.item.hash.isEmpty else {
            throw SwitchBridgeFailure.switchSaveNotFound
        }
        let queriedSwitchHash = queried.item.hash
        if let auth = authorization, auth.expectedSwitchState != .present(hash: queriedSwitchHash) {
            throw SwitchBridgeFailure.authorizationStale("Switch save changed after confirmation.")
        }

        let scope = SwitchSyncScope(
            deviceID: effectiveDevice.deviceID,
            titleID: upperTitle,
            userUID: effectiveDevice.preferredUserUID ?? "",
            slot: slot,
            includeDevice: includeDevice,
            cloudFileURL: cloudFile
        )
        let queriedSavedDate: Date? = queried.item.saved > 0
            ? Date(timeIntervalSince1970: TimeInterval(queried.item.saved))
            : nil

        // B02: Same-content short-circuit avoids redundant transfer, unpack, backup, and local overwrite.
        if let currentLocalHash, !currentLocalHash.isEmpty, currentLocalHash == queriedSwitchHash {
            try registry.updateRelayMetadata(scope: scope) { meta in
                meta.lastLocalSyncedHash = queriedSwitchHash
                meta.lastSwitchHash = queriedSwitchHash
                if let queriedSavedDate {
                    meta.switchSaved = queriedSavedDate
                } else if let prev = meta.switchSaved, prev.timeIntervalSince1970 <= 0 {
                    meta.switchSaved = nil
                }
                meta.files = Int(queried.item.files)
                meta.bytes = queried.item.size
                meta.hasDeviceSave = queried.item.hasDeviceSave
                meta.hasSizeRecord = queried.item.hasSizeRecord
            }
            let totalMs = Int((Date().timeIntervalSince(tStart) * 1000).rounded())
            diagLog?.record(
                component: "mac.bridge",
                event: "direct_pull_skipped_same_hash",
                opID: opID,
                trigger: "manual_direct_pull",
                durationMs: totalMs,
                fields: [
                    "deviceID": effectiveDevice.deviceID,
                    "titleID": upperTitle,
                    "hash": queriedSwitchHash,
                    "queryMs": String(queryMs),
                    "files": String(queried.item.files)
                ]
            )
            return (queriedSwitchHash, Int(queried.item.files), nil, true, queriedSavedDate, queried.item.size)
        }

        let relayURL = registry.relayArchiveURL(scope: scope)
        let tPullStart = Date()
        let pulled: (result: DMSyncArchiveResult, done: PullSaveDone)
        do {
            pulled = try transport.pullTitle(
                device: effectiveDevice,
                host: host,
                titleID: upperTitle,
                includeDevice: includeDevice,
                to: relayURL
            )
        } catch SwitchSyncError.gameBusy(let msg) {
            throw SwitchBridgeFailure.gameRunningOnSwitch(msg)
        } catch SwitchSyncError.notFound {
            throw SwitchBridgeFailure.switchSaveNotFound
        }
        let pullMs = Int((Date().timeIntervalSince(tPullStart) * 1000).rounded())

        guard let pulledHash = pulled.result.snapshot.hash else {
            throw SwitchBridgeFailure.corruptArchive
        }
        if let auth = authorization, auth.expectedSwitchState != .present(hash: pulledHash) {
            throw SwitchBridgeFailure.authorizationStale("Switch save changed after confirmation.")
        }

        let staging = URL(fileURLWithPath: localSave.path + ".switch-stage-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        guard let unpacked = CloudSaveArchive.readArchive(at: relayURL, into: staging, fileManager: fm),
              unpacked.save.hash == pulledHash else {
            throw SwitchBridgeFailure.corruptArchive
        }

        guard !isMacGameRunning() else { throw SwitchBridgeFailure.gameRunningOnMac }
        if let auth = authorization, let expectedLocal = auth.expectedLocalState {
            let recheckLocal = CloudSaveCheck.localSave(save: localSave, includeDevice: includeDevice)?.hash
            let recheckState: SwitchExpectedEntityState = recheckLocal.map { .present(hash: $0) } ?? .absent
            guard expectedLocal == recheckState else {
                throw SwitchBridgeFailure.authorizationStale("Local save changed while pulling from Switch.")
            }
        }

        var backupURL: URL?
        if CloudSaveArchive.hasLocalSaveEntries(save: localSave, includeDevice: includeDevice) {
            backupURL = try CloudSaveArchive.backupLocalSave(
                save: localSave,
                now: now,
                side: "local",
                prune: false,
                includeDevice: includeDevice,
                fileManager: fm
            )
        }

        try CloudSaveArchive.replaceSaveFolders(
            save: localSave,
            from: staging,
            includeDevice: includeDevice,
            fileManager: fm
        )
        if let backupURL {
            CloudSaveArchive.pruneBackups(
                for: localSave,
                side: "local",
                protectedNames: [backupURL.lastPathComponent],
                fileManager: fm
            )
        }
        // Never overwrite `<save>.sync` or `lastSyncedHash` (the Switch <-> iCloud relay baseline);
        // atomically update only `lastLocalSyncedHash` for this scope (CR-10 + CR-17).
        try registry.updateRelayMetadata(scope: scope) { meta in
            meta.lastLocalSyncedHash = pulledHash
            meta.lastSwitchHash = pulledHash
            meta.lastSyncDate = now
            meta.switchSaved = pulled.result.snapshot.saved
            meta.files = pulled.result.files
            meta.bytes = pulled.result.bytes
            meta.hasDeviceSave = pulled.result.hasDeviceSave
            meta.hasSizeRecord = pulled.result.hasSizeRecord
        }
        let totalMs = Int((Date().timeIntervalSince(tStart) * 1000).rounded())
        diagLog?.record(
            component: "mac.bridge",
            event: "direct_pull_applied",
            opID: opID,
            trigger: "manual_direct_pull",
            durationMs: totalMs,
            fields: [
                "deviceID": effectiveDevice.deviceID,
                "titleID": upperTitle,
                "hash": pulledHash,
                "queryMs": String(queryMs),
                "transferMs": String(pullMs),
                "files": String(pulled.result.files),
                "bytes": String(pulled.result.bytes)
            ]
        )
        return (pulledHash, pulled.result.files, backupURL, false, pulled.result.snapshot.saved, pulled.result.bytes)
    }

    package static func relaySyncWithCloud(
        device: SwitchDeviceRecord,
        host: String,
        titleID: String,
        localSave: URL,
        cloudFolder: URL,
        slot: Int,
        includeDevice: Bool,
        registry: SwitchDeviceRegistry,
        transport: any SwitchSyncClientTransport,
        isMacGameRunning: @Sendable () -> Bool,
        resolution: SwitchSyncConflictResolution? = nil,
        expectedSnapshots: SwitchSyncExpectedSnapshots? = nil,
        authorization: SwitchManualWriteAuthorization? = nil,
        directionPolicy: SwitchSyncDirectionPolicy = .bidirectional,
        backupsRoot: URL? = nil,
        now: Date = Date(),
        diagLog: SyncDiagnosticLog? = nil,
        fileManager fm: FileManager = .default
    ) throws -> SwitchTitleSyncOutcome {
        guard !isMacGameRunning() else { throw SwitchBridgeFailure.gameRunningOnMac }
        guard !CloudSaveCheck.hasPendingPullJournal(save: localSave, fm: fm) else {
            throw SwitchBridgeFailure.pendingPullJournal
        }
        guard let lock = SaveStoreLockHandle.acquire(save: localSave) else {
            throw SwitchBridgeFailure.saveLocked
        }
        defer { lock.release() }

        // Backup creation is mandatory before replacement. An unchanged query needs no directory.
        let resolvedBackupsRoot = backupsRoot ?? CloudSaveArchive.backupsRoot(for: localSave)
        let hooks = SwitchSyncBackupHooks(
            backupsRoot: resolvedBackupsRoot,
            requireExplicitBackupsRoot: true,
            deviceID: device.deviceID,
            deviceName: device.deviceName,
            playerSlot: slot,
            now: { now }
        )

        return try transport.relaySyncWithCloud(
            device: device,
            host: host,
            titleID: titleID.uppercased(),
            registry: registry,
            cloudFolder: cloudFolder,
            slot: slot,
            includeDevice: includeDevice,
            resolution: resolution,
            expectedSnapshots: expectedSnapshots,
            authorization: authorization,
            directionPolicy: directionPolicy,
            backupHooks: hooks,
            diagLog: diagLog
        )
    }
}
