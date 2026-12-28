import Foundation
import NXCore
import OSLog
import SwitchSaveSync

private let switchSyncActionLog = Logger(subsystem: "com.nx2apple.app", category: "SwitchSync")

extension SwitchSyncStore {
    /// CODE-01 + CODE-09 + R2-04: Guards all manual writes for online state, auth generation, running/paused state, fresh row, and config generation.
    /// - Requires a non-optional authorization snapshot.
    /// - `requireFreshRow` rejects `nil` rows explicitly.
    /// - Re-checking after lock acquisition verifies `expectedAuthGeneration` and `expectedHost`, returning `.authorizationStale` on any drift.
    private func validateManualWriteEligibility(
        deviceID: String,
        titleID upper: String,
        authorization: SwitchManualWriteAuthorization,
        requireFreshRow: Bool,
        expectedAuthGeneration: UInt64? = nil,
        expectedHost: String? = nil
    ) -> Result<(device: SwitchDeviceRecord, host: String, authGeneration: UInt64), Error> {
        let lower = deviceID.lowercased()
        guard let dev = devices.first(where: { $0.deviceID.lowercased() == lower }) else {
            return .failure(SwitchBridgeFailure.authorizationStale("Switch device is no longer paired."))
        }
        guard authorization.deviceID.lowercased() == lower,
              authorization.titleID.uppercased() == upper else {
            return .failure(SwitchBridgeFailure.authorizationStale("Manual authorization target mismatch."))
        }
        if authorization.configGeneration != 0 && authorization.configGeneration != configGeneration {
            return .failure(SwitchBridgeFailure.authorizationStale("Sync configuration changed after confirmation."))
        }
        let currentAuthGen = authGenerationByDevice[lower] ?? 0
        if let expectedAuthGeneration, currentAuthGen != expectedAuthGeneration {
            return .failure(SwitchBridgeFailure.authorizationStale("Switch authentication state changed while queued."))
        }
        if authFailureMessageByID[lower] != nil {
            let reason = authFailureReasonByID[lower]
            switch reason {
            case .deviceIDMismatch:
                return .failure(SwitchSyncError.unauthorized("Connected Switch device_id mismatch."))
            case .missingLinkKey:
                return .failure(SwitchSyncError.unauthorized("Switch link key is not configured."))
            case .serverProofMismatch:
                return .failure(SwitchSyncError.serverAuthenticationFailed)
            default:
                return .failure(SwitchSyncError.unauthorized("Switch link key mismatch."))
            }
        }
        guard let online = onlineByID[lower] else {
            return .failure(SwitchBridgeFailure.deviceNotReady(localizer.t("switchSync.offlineCache")))
        }
        if online.paused {
            return .failure(SwitchSyncError.paused("Sync is paused on Switch."))
        }
        if !online.runningTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failure(SwitchBridgeFailure.gameRunningOnSwitch(online.runningTitle))
        }
        let matchedRow = titleStatuses[upper]?.first(where: { $0.deviceID.lowercased() == lower })
        if requireFreshRow {
            guard let row = matchedRow else {
                return .failure(SwitchBridgeFailure.authorizationStale("Switch status row is missing; refresh and confirm again."))
            }
            if row.authFailed {
                return .failure(SwitchSyncError.unauthorized("Switch authentication failed."))
            }
            if !row.isFreshQuery || row.isFromOfflineCache {
                return .failure(SwitchBridgeFailure.deviceNotReady(localizer.t("switchSync.errStaleCache")))
            }
        } else if let row = matchedRow, row.authFailed {
            return .failure(SwitchSyncError.unauthorized("Switch authentication failed."))
        }
        let host = online.host.isEmpty ? (dev.lastHost ?? "") : online.host
        guard !host.isEmpty else {
            return .failure(SwitchBridgeFailure.missingHostOrKey)
        }
        if let expectedHost, host != expectedHost {
            return .failure(SwitchBridgeFailure.authorizationStale("Switch host changed while queued."))
        }
        return .success((dev, host, currentAuthGen))
    }

    // MARK: - Path A: Manual direct multi-device transfer (Pull / Push)

    @discardableResult
    package func pullToMac(
        deviceID: String,
        titleID: String,
        localSave: URL,
        cloudFile: URL?,
        slot: Int = 1,
        includeDevice: Bool,
        authorization: SwitchManualWriteAuthorization,
        isMacGameRunning: @escaping @Sendable () -> Bool
    ) -> Task<Void, Never> {
        let upper = titleID.uppercased()
        let lower = deviceID.lowercased()
        let key = "\(lower):\(upper)"
        guard !busyKeys.contains(key) else { return Task {} }

        let initialCheck = validateManualWriteEligibility(
            deviceID: deviceID,
            titleID: upper,
            authorization: authorization,
            requireFreshRow: true
        )
        let queuedSnapshot: (device: SwitchDeviceRecord, host: String, authGeneration: UInt64)
        switch initialCheck {
        case .success(let ok):
            queuedSnapshot = ok
        case .failure(let err):
            lastSyncMessageByTitle[upper] = (describeError(err), false)
            return Task {}
        }

        busyKeys.insert(key)
        invalidateReadRefresh(for: upper)
        lastSyncMessageByTitle.removeValue(forKey: upper)
        let rootDir = rootDirectory
        let transport = self.transport
        let nowDate = self.now()
        let resourceKeys = ["local:\(localSave.standardizedFileURL.path)"]

        return Task { @MainActor [weak self] in
            guard let self else { return }
            await self.acquireResourceLocks(keys: resourceKeys)
            defer {
                self.releaseResourceLocks(keys: resourceKeys)
                self.busyKeys.remove(key)
                self.flushPendingAutoRelayIfIdle(deviceID: lower)
            }
            // R2-04: Re-verify device, fresh row, auth generation, host, pause, and running state after acquiring the lock.
            let postLockCheck = self.validateManualWriteEligibility(
                deviceID: deviceID,
                titleID: upper,
                authorization: authorization,
                requireFreshRow: true,
                expectedAuthGeneration: queuedSnapshot.authGeneration,
                expectedHost: queuedSnapshot.host
            )
            let target: (device: SwitchDeviceRecord, host: String, authGeneration: UInt64)
            switch postLockCheck {
            case .success(let ok):
                target = ok
            case .failure(let err):
                self.lastSyncMessageByTitle[upper] = (self.describeError(err), false)
                return
            }

            let opID = "pull-\(UUID().uuidString.prefix(8))"
            let opStart = self.now()
            let diag = self.diagLog
            let result: Result<(hash: String, files: Int, backupURL: URL?, skipped: Bool, switchSaved: Date?, switchBytes: UInt64), Error> = await Task.detached(priority: .userInitiated) {
                do {
                    let res = try await self.runSerializedDeviceSession(
                        deviceID: lower,
                        reason: "action.pull.\(upper)"
                    ) {
                        let reg = try self.registryForSaveOperations(at: rootDir)
                        return try SwitchSyncBridge.pullSwitchToMacLocalDetailed(
                            device: target.device,
                            host: target.host,
                            titleID: upper,
                            localSave: localSave,
                            slot: slot,
                            includeDevice: includeDevice,
                            cloudFile: cloudFile,
                            authorization: authorization,
                            registry: reg,
                            transport: transport,
                            isMacGameRunning: isMacGameRunning,
                            now: nowDate,
                            diagLog: diag,
                            opID: opID
                        )
                    }
                    return .success(res)
                } catch {
                    return .failure(error)
                }
            }.value
            let elapsedMs = Int((self.now().timeIntervalSince(opStart) * 1000).rounded())

            switch result {
            case .success(let ok):
                self.recordAuthenticatedReachability(deviceID: lower, host: target.host)
                if ok.skipped {
                    // B02: Same-content short-circuit skips change echo and a redundant third TCP refresh session.
                    self.updateRowAfterNoOpDirectPull(
                        deviceID: lower,
                        titleID: upper,
                        hash: ok.hash,
                        files: ok.files,
                        bytes: ok.switchBytes,
                        saved: ok.switchSaved
                    )
                    self.recordSyncSuccessMessage(
                        titleID: upper,
                        text: String(format: self.localizer.t("switchSync.pulledSame"), target.device.deviceName)
                    )
                    self.diagLog.record(
                        component: "mac.actions",
                        event: "pull_to_mac_skipped_same_content",
                        opID: opID,
                        trigger: "manual_direct_pull",
                        durationMs: elapsedMs,
                        fields: ["deviceID": lower, "titleID": upper, "hash": ok.hash]
                    )
                } else {
                    self.notifySaveChangedWithoutEcho()
                    self.recordSyncSuccessMessage(
                        titleID: upper,
                        text: String(format: self.localizer.t("switchSync.pulled"), target.device.deviceName, ok.files)
                    )
                    self.diagLog.record(
                        component: "mac.actions",
                        event: "pull_to_mac_ok",
                        opID: opID,
                        trigger: "manual_direct_pull",
                        durationMs: elapsedMs,
                        fields: ["deviceID": lower, "titleID": upper, "hash": ok.hash, "files": String(ok.files)]
                    )
                    _ = self.refreshTitle(upper, localSave: localSave, cloudFile: cloudFile, slot: slot, includeDevice: includeDevice)
                }
            case .failure(let err):
                if let syncErr = err as? SwitchSyncError, let reason = syncErr.authFailureReason {
                    self.recordDeviceAuthFailure(deviceID: lower, message: self.describeError(err), reason: reason)
                }
                self.diagLog.record(
                    level: "error",
                    component: "mac.actions",
                    event: "pull_to_mac_failed",
                    opID: opID,
                    trigger: "manual_direct_pull",
                    durationMs: elapsedMs,
                    fields: ["deviceID": lower, "titleID": upper, "error": String(describing: err)]
                )
                switchSyncActionLog.error("pullToMac failed title=\(upper, privacy: .public) device=\(deviceID, privacy: .public): \(String(describing: err), privacy: .public)")
                self.lastSyncMessageByTitle[upper] = (self.describeError(err), false)
            }
        }
    }

    @discardableResult
    package func pushFromMac(
        deviceID: String,
        titleID: String,
        localSave: URL,
        cloudFile: URL?,
        slot: Int = 1,
        includeDevice: Bool,
        authorization: SwitchManualWriteAuthorization,
        isMacGameRunning: @escaping @Sendable () -> Bool
    ) -> Task<Void, Never> {
        let upper = titleID.uppercased()
        let lower = deviceID.lowercased()
        let key = "\(lower):\(upper)"
        guard !busyKeys.contains(key) else { return Task {} }

        let initialCheck = validateManualWriteEligibility(
            deviceID: deviceID,
            titleID: upper,
            authorization: authorization,
            requireFreshRow: true
        )
        let queuedSnapshot: (device: SwitchDeviceRecord, host: String, authGeneration: UInt64)
        switch initialCheck {
        case .success(let ok):
            queuedSnapshot = ok
        case .failure(let err):
            lastSyncMessageByTitle[upper] = (describeError(err), false)
            return Task {}
        }

        busyKeys.insert(key)
        invalidateReadRefresh(for: upper)
        lastSyncMessageByTitle.removeValue(forKey: upper)
        let rootDir = rootDirectory
        let transport = self.transport
        let nowDate = self.now()
        let resourceKeys = ["local:\(localSave.standardizedFileURL.path)"]

        return Task { @MainActor [weak self] in
            guard let self else { return }
            await self.acquireResourceLocks(keys: resourceKeys)
            defer {
                self.releaseResourceLocks(keys: resourceKeys)
                self.busyKeys.remove(key)
                self.flushPendingAutoRelayIfIdle(deviceID: lower)
            }
            // R2-04: Re-verify latest device, fresh row, auth generation, host, and running state after acquiring the lock.
            let postLockCheck = self.validateManualWriteEligibility(
                deviceID: deviceID,
                titleID: upper,
                authorization: authorization,
                requireFreshRow: true,
                expectedAuthGeneration: queuedSnapshot.authGeneration,
                expectedHost: queuedSnapshot.host
            )
            let target: (device: SwitchDeviceRecord, host: String, authGeneration: UInt64)
            switch postLockCheck {
            case .success(let ok):
                target = ok
            case .failure(let err):
                self.lastSyncMessageByTitle[upper] = (self.describeError(err), false)
                return
            }

            let opID = "push-\(UUID().uuidString.prefix(8))"
            let opStart = self.now()
            let diag = self.diagLog
            let result: Result<(hash: String, generation: UInt64), Error> = await Task.detached(priority: .userInitiated) {
                do {
                    let res = try await self.runSerializedDeviceSession(
                        deviceID: lower,
                        reason: "action.push.\(upper)"
                    ) {
                        let reg = try self.registryForSaveOperations(at: rootDir)
                        return try SwitchSyncBridge.pushMacLocalToSwitch(
                            device: target.device,
                            host: target.host,
                            titleID: upper,
                            localSave: localSave,
                            slot: slot,
                            includeDevice: includeDevice,
                            cloudFile: cloudFile,
                            authorization: authorization,
                            registry: reg,
                            transport: transport,
                            isMacGameRunning: isMacGameRunning,
                            now: nowDate,
                            diagLog: diag,
                            opID: opID
                        )
                    }
                    return .success(res)
                } catch {
                    return .failure(error)
                }
            }.value
            let elapsedMs = Int((self.now().timeIntervalSince(opStart) * 1000).rounded())

            switch result {
            case .success(let ok):
                self.recordAuthenticatedReachability(deviceID: lower, host: target.host, generation: ok.generation)
                self.recordSyncSuccessMessage(
                    titleID: upper,
                    text: String(format: self.localizer.t("switchSync.pushed"), target.device.deviceName)
                )
                self.diagLog.record(
                    component: "mac.actions",
                    event: "push_from_mac_ok",
                    opID: opID,
                    trigger: "manual_direct_push",
                    durationMs: elapsedMs,
                    fields: ["deviceID": lower, "titleID": upper, "hash": ok.hash]
                )
                _ = self.refreshTitle(upper, localSave: localSave, cloudFile: cloudFile, slot: slot, includeDevice: includeDevice)
            case .failure(let err):
                if let syncErr = err as? SwitchSyncError, let reason = syncErr.authFailureReason {
                    self.recordDeviceAuthFailure(deviceID: lower, message: self.describeError(err), reason: reason)
                }
                self.diagLog.record(
                    level: "error",
                    component: "mac.actions",
                    event: "push_from_mac_failed",
                    opID: opID,
                    trigger: "manual_direct_push",
                    durationMs: elapsedMs,
                    fields: ["deviceID": lower, "titleID": upper, "error": String(describing: err)]
                )
                switchSyncActionLog.error("pushFromMac failed title=\(upper, privacy: .public) device=\(deviceID, privacy: .public): \(String(describing: err), privacy: .public)")
                self.lastSyncMessageByTitle[upper] = (self.describeError(err), false)
            }
        }
    }

    // MARK: - Path B: Relay cloud sync (Switch <-> isolated local relay <-> iCloud save.dmsync)

    @discardableResult
    package func relaySyncWithCloud(
        deviceID: String,
        titleID: String,
        localSave: URL,
        cloudFolder: URL,
        slot: Int,
        includeDevice: Bool,
        isMacGameRunning: @escaping @Sendable () -> Bool,
        resolution: SwitchSyncConflictResolution? = nil,
        expectedSnapshots: SwitchSyncExpectedSnapshots? = nil,
        authorization: SwitchManualWriteAuthorization
    ) -> Task<Void, Never> {
        let upper = titleID.uppercased()
        let lower = deviceID.lowercased()
        let key = "\(lower):\(upper)"
        guard !busyKeys.contains(key) else { return Task {} }

        let initialCheck = validateManualWriteEligibility(
            deviceID: deviceID,
            titleID: upper,
            authorization: authorization,
            requireFreshRow: true
        )
        let queuedSnapshot: (device: SwitchDeviceRecord, host: String, authGeneration: UInt64)
        switch initialCheck {
        case .success(let ok):
            queuedSnapshot = ok
        case .failure(let err):
            lastSyncMessageByTitle[upper] = (describeError(err), false)
            return Task {}
        }

        busyKeys.insert(key)
        invalidateReadRefresh(for: upper)
        lastSyncMessageByTitle.removeValue(forKey: upper)
        let rootDir = rootDirectory
        let transport = self.transport
        let nowDate = self.now()
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: upper, slot: slot)
        let resourceKeys = [
            "local:\(localSave.standardizedFileURL.path)",
            "cloud:\(cloudFile.standardizedFileURL.path)",
        ]

        return Task { @MainActor [weak self] in
            guard let self else { return }
            await self.acquireResourceLocks(keys: resourceKeys)
            defer {
                self.releaseResourceLocks(keys: resourceKeys)
                self.busyKeys.remove(key)
                self.flushPendingAutoRelayIfIdle(deviceID: lower)
            }
            // R2-04: Re-verify latest device, fresh row, auth generation, host, and running state after acquiring the lock.
            let postLockCheck = self.validateManualWriteEligibility(
                deviceID: deviceID,
                titleID: upper,
                authorization: authorization,
                requireFreshRow: true,
                expectedAuthGeneration: queuedSnapshot.authGeneration,
                expectedHost: queuedSnapshot.host
            )
            let target: (device: SwitchDeviceRecord, host: String, authGeneration: UInt64)
            switch postLockCheck {
            case .success(let ok):
                target = ok
            case .failure(let err):
                self.lastSyncMessageByTitle[upper] = (self.describeError(err), false)
                return
            }

            // R2-09: Never read cloud archives synchronously on the main thread; let the background coordinator freeze and report frozenCloudHash.
            let diag = self.diagLog
            let result: Result<SwitchTitleSyncOutcome, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    let outcome = try await self.runSerializedDeviceSession(
                        deviceID: lower,
                        reason: "action.relay.\(upper)"
                    ) {
                        let reg = try self.registryForSaveOperations(at: rootDir)
                        return try SwitchSyncBridge.relaySyncWithCloud(
                            device: target.device,
                            host: target.host,
                            titleID: upper,
                            localSave: localSave,
                            cloudFolder: cloudFolder,
                            slot: slot,
                            includeDevice: includeDevice,
                            registry: reg,
                            transport: transport,
                            isMacGameRunning: isMacGameRunning,
                            resolution: resolution,
                            expectedSnapshots: expectedSnapshots,
                            authorization: authorization,
                            now: nowDate,
                            diagLog: diag
                        )
                    }
                    return .success(outcome)
                } catch {
                    return .failure(error)
                }
            }.value

            switch result {
            case .success(let outcome):
                self.recordAuthenticatedReachability(deviceID: lower, host: target.host)
                switch outcome {
                case .alreadyInStep:
                    self.recordSyncSuccessMessage(titleID: upper, text: self.localizer.t("switchSync.relaySame"))
                case .pulledFromSwitchToCloud(let newHash, let files):
                    self.recordProcessedCloudVersion(
                        cloudFile: cloudFile,
                        slot: slot,
                        deviceID: lower,
                        cloudHash: newHash
                    )
                    self.notifySaveChangedWithoutEcho()
                    self.recordSyncSuccessMessage(
                        titleID: upper,
                        text: String(format: self.localizer.t("switchSync.relayPulled"), target.device.deviceName, files)
                    )
                    // CODE-03: After device A pulls to cloud, explicitly queue pushes to other paired Switches without swallowing B.
                    self.propagateCloudUpdateToOtherSwitches(
                        excludingDeviceID: lower,
                        titleID: upper
                    )
                case .pushedFromCloudToSwitch(let pushedHash, let newGen, let frozenCloudHash):
                    self.recordAuthenticatedReachability(deviceID: lower, host: target.host, generation: newGen)
                    let processedHash = frozenCloudHash ?? pushedHash
                    self.recordProcessedCloudVersion(
                        cloudFile: cloudFile,
                        slot: slot,
                        deviceID: lower,
                        cloudHash: processedHash
                    )
                    self.recordSyncSuccessMessage(
                        titleID: upper,
                        text: String(format: self.localizer.t("switchSync.relayPushed"), target.device.deviceName)
                    )
                    self.rescanIfCloudChangedDuringPush(
                        titleID: upper,
                        cloudFile: cloudFile,
                        pushedHash: processedHash
                    )
                case .skippedBusy:
                    self.lastSyncMessageByTitle[upper] = (self.localizer.t("switchSync.errSwitchBusy"), false)
                case .skippedRemoteMissingContainer:
                    self.lastSyncMessageByTitle[upper] = (self.localizer.t("switchSync.errNotFound"), false)
                case .skippedLocalNewer:
                    self.recordSyncSuccessMessage(titleID: upper, text: self.localizer.t("switchSync.consistency.localNewer"))
                case .skippedRemoteNewer:
                    self.recordSyncSuccessMessage(titleID: upper, text: self.localizer.t("switchSync.consistency.switchNewer"))
                case .conflict:
                    self.lastSyncMessageByTitle[upper] = (self.localizer.t("switchSync.errConflict"), false)
                }
                _ = self.refreshTitle(upper, localSave: localSave, cloudFile: cloudFile, slot: slot, includeDevice: includeDevice)
            case .failure(let err):
                if let syncErr = err as? SwitchSyncError, let reason = syncErr.authFailureReason {
                    self.recordDeviceAuthFailure(deviceID: lower, message: self.describeError(err), reason: reason)
                }
                switchSyncActionLog.error("relaySyncWithCloud failed title=\(upper, privacy: .public) device=\(deviceID, privacy: .public): \(String(describing: err), privacy: .public)")
                self.lastSyncMessageByTitle[upper] = (self.describeError(err), false)
            }
        }
    }

    /// B02: Updates row metadata in place when a manual direct pull short-circuits on matching content;
    /// avoids forcing `consistency` to `.synced` in cloud-compare mode where Switch may still differ from cloud.
    func updateRowAfterNoOpDirectPull(
        deviceID lowerID: String,
        titleID upper: String,
        hash: String,
        files: Int,
        bytes: UInt64,
        saved: Date?
    ) {
        guard var rows = titleStatuses[upper],
              let idx = rows.firstIndex(where: { $0.deviceID.lowercased() == lowerID }) else { return }
        rows[idx].switchHash = hash
        rows[idx].switchFiles = files
        rows[idx].switchBytes = bytes
        if let saved, saved.timeIntervalSince1970 > 0 {
            rows[idx].switchSaved = saved
        } else if let prev = rows[idx].switchSaved, prev.timeIntervalSince1970 <= 0 {
            rows[idx].switchSaved = nil
        }
        rows[idx].isFreshQuery = true
        rows[idx].isFromOfflineCache = false
        rows[idx].isOnline = true
        if !rows[idx].cloudState.isCloudEnabled {
            if let localHash = rows[idx].localHash, !localHash.isEmpty, localHash == hash {
                rows[idx].consistency = .synced
            }
        }
        titleStatuses[upper] = rows
    }

    // MARK: - B02: Read-only fresh hash pre-check before confirmation sheets (no overwrite prompt, transfer, backup, or baseline change)

    package enum LiveSwitchHashCheckResult: Equatable, Sendable {
        case matched(hash: String, saved: Date?, files: Int, bytes: UInt64)
        case changed(hash: String?, saved: Date?, files: Int, bytes: UInt64)
        case failed(String)
    }

    package func verifyLiveSwitchHash(
        deviceID: String,
        titleID: String,
        includeDevice: Bool,
        expectedHash: String
    ) async -> LiveSwitchHashCheckResult {
        let upper = titleID.uppercased()
        let lower = deviceID.lowercased()
        guard let dev = devices.first(where: { $0.deviceID.lowercased() == lower }),
              authFailureMessageByID[lower] == nil,
              let online = onlineByID[lower] else {
            return .failed(localizer.t("switchSync.errStaleCache"))
        }
        if online.paused {
            return .failed(localizer.t("switchSync.errPaused"))
        }
        if !online.runningTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failed(localizer.t("switchSync.errSwitchBusy"))
        }
        let host = online.host.isEmpty ? (dev.lastHost ?? "") : online.host
        guard !host.isEmpty else {
            return .failed(localizer.t("switchSync.errNoHostOrKey"))
        }

        let transport = self.transport
        let rootDir = self.rootDirectory
        let startAuthGen = authGenerationByDevice[lower] ?? 0
        let startConfigGen = configGeneration
        let outcome: Result<(resolvedUID: String, response: QuerySavesResponse, item: SaveStatusItem), Error> =
            await Task.detached(priority: .userInitiated) {
                do {
                    let res = try await self.runSerializedDeviceSession(
                        deviceID: lower,
                        reason: "verifyLiveHash.\(upper)"
                    ) {
                        let reg = try? self.registryForSaveOperations(at: rootDir)
                        return try transport.queryTitleResolvingUID(
                            device: dev, host: host, titleID: upper, includeDevice: includeDevice, registry: reg
                        )
                    }
                    return .success(res)
                } catch {
                    return .failure(error)
                }
            }.value

        guard configGeneration == startConfigGen,
              (authGenerationByDevice[lower] ?? 0) == startAuthGen else {
            return .failed(localizer.t("switchSync.errAuthorizationStale"))
        }

        switch outcome {
        case .failure(let err):
            if let syncErr = err as? SwitchSyncError, let reason = syncErr.authFailureReason {
                recordDeviceAuthFailure(deviceID: lower, message: describeError(err), reason: reason)
            }
            return .failed(describeError(err))
        case .success(let queried):
            if queried.item.busy || queried.response.paused == true || !queried.response.runningTitle.isEmpty {
                return .failed(localizer.t(queried.response.paused == true ? "switchSync.errPaused" : "switchSync.errSwitchBusy"))
            }
            if !queried.item.error.isEmpty {
                return .failed(queried.item.error)
            }
            recordAuthenticatedReachability(deviceID: lower, host: host, generation: queried.response.generation, paused: queried.response.paused)
            let savedDate: Date? = queried.item.saved > 0
                ? Date(timeIntervalSince1970: TimeInterval(queried.item.saved))
                : nil
            let queriedHash = queried.item.hash.isEmpty ? nil : queried.item.hash
            if let queriedHash, queried.item.exists,
               queriedHash.caseInsensitiveCompare(expectedHash) == .orderedSame {
                return .matched(hash: queriedHash, saved: savedDate, files: Int(queried.item.files), bytes: queried.item.size)
            }
            if var rows = titleStatuses[upper],
               let idx = rows.firstIndex(where: { $0.deviceID.lowercased() == lower }) {
                rows[idx].switchHash = queriedHash
                rows[idx].switchFiles = Int(queried.item.files)
                rows[idx].switchBytes = queried.item.size
                rows[idx].switchSaved = savedDate
                rows[idx].isFreshQuery = true
                rows[idx].isFromOfflineCache = false
                rows[idx].isOnline = true
                titleStatuses[upper] = rows
            }
            return .changed(hash: queriedHash, saved: savedDate, files: Int(queried.item.files), bytes: queried.item.size)
        }
    }

    package func recordDirectAlreadySynced(
        deviceID: String,
        deviceName: String,
        titleID: String,
        hash: String,
        saved: Date?,
        files: Int,
        bytes: UInt64
    ) {
        let upper = titleID.uppercased()
        let lower = deviceID.lowercased()
        updateRowAfterNoOpDirectPull(
            deviceID: lower,
            titleID: upper,
            hash: hash,
            files: files,
            bytes: bytes,
            saved: saved
        )
        recordSyncSuccessMessage(
            titleID: upper,
            text: String(format: localizer.t("switchSync.pulledSame"), deviceName)
        )
        diagLog.record(
            component: "mac.actions",
            event: "direct_confirm_skipped_same_hash",
            trigger: "manual_direct_precheck",
            fields: ["deviceID": lower, "titleID": upper, "hash": hash, "files": String(files)]
        )
    }
}
