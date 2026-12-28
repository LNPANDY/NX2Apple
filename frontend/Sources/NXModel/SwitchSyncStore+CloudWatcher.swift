import Foundation
import os
import NXCore
import SwitchSaveSync

@MainActor
extension SwitchSyncStore {
    /// Exposes active watched cloud path count and unclosed FD count for tests (CODE-11).
    package var activeCloudWatchedDirectoryCount: Int {
        cloudWatcher.watchedPathCount
    }

    package var activeCloudWatcherOpenFDCount: Int {
        cloudWatcher.activeOpenFDCount
    }

    package var isCloudWatcherDegraded: Bool {
        cloudWatcher.isDegradedToFallbackScan
    }

    /// Rebuilds cloud directory watches from games with iCloud sync enabled (CODE-11: stops and frees all FDs when no Switch is paired and no global folder is set).
    package func reconfigureCloudWatchers(synchronousForTesting: Bool = false) {
        let deviceCloudFolders = resolvedDeviceSyncCloudFolders()
        deviceManifestRetry.updateFolders(deviceCloudFolders)
        guard !devices.isEmpty || !deviceCloudFolders.isEmpty else {
            cloudWatcher.stop()
            return
        }
        var watchPaths: Set<String> = []
        var titleByPath: [String: String] = [:]
        var devicePaths: [String] = []
        for folder in deviceCloudFolders {
            let current = SwitchSyncedDeviceManifest.cloudFileURL(in: folder)
            let legacy = SwitchSyncedDeviceManifest.legacyCloudFileURL(in: folder)
            devicePaths += [folder.path, current.path, legacy.path,
                            DMSyncArchive.iCloudPlaceholderURL(for: current).path,
                            DMSyncArchive.iCloudPlaceholderURL(for: legacy).path]
        }
        if !devices.isEmpty {
            let contexts = cloudEnabledContextsProvider?() ?? []
            for ctx in contexts {
                guard let cloudFolder = ctx.cloudFolder else { continue }
                let upper = ctx.titleID.uppercased()
                let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: upper, slot: ctx.slot)
                watchPaths.insert(cloudFolder.path)
                watchPaths.insert(cloudFile.deletingLastPathComponent().path)
                watchPaths.insert(cloudFile.path)
                titleByPath[cloudFile.standardizedFileURL.path] = upper
                titleByPath[cloudFile.deletingLastPathComponent().standardizedFileURL.path] = upper
            }
        }

        if watchPaths.isEmpty && devicePaths.isEmpty {
            cloudWatcher.stop()
            return
        }

        let manifestPaths = Set(devicePaths.map {
            URL(fileURLWithPath: $0.trimmingCharacters(in: .whitespacesAndNewlines)).standardizedFileURL.path
        })
        cloudWatcher.updateWatchedPaths(watchPaths, prioritizedPaths: devicePaths,
                                        synchronousForTesting: synchronousForTesting) { [weak self, titleByPath] change in
            let titles = Set(change.paths.compactMap { titleByPath[$0] })
            Task { @MainActor [weak self] in
                guard let self, self.cloudWatcher.currentGeneration == change.generation else { return }
                if !manifestPaths.isDisjoint(with: change.paths) { self.syncPairedDevicesFromCloudWatcherIfNeeded() }
                guard !self.devices.isEmpty, let first = titles.first else { return }
                self.pendingDirtyCloudTitles.formUnion(titles)
                self.scheduleDebouncedCloudDirectoryScan(onlyTitleID: first)
            }
        }
    }

    package func stopCloudWatchers() {
        deviceManifestRetry.reset()
        cloudWatcher.stop()
        pendingCloudWatcherScanTask?.cancel()
        pendingCloudWatcherScanTask = nil
        pendingDirtyCloudTitles.removeAll()
        pendingForceCloudTitles.removeAll()
        pendingFullCloudScan = false
        for task in pendingWakeSyncTasks.values {
            task.cancel()
        }
        pendingWakeSyncTasks.removeAll()
        for task in activeAutoSyncTasks.values {
            task.cancel()
        }
        activeAutoSyncTasks.removeAll()
        activeAutoSyncTokens.removeAll()
        for task in pendingAutoSyncRetryTasks.values {
            task.cancel()
        }
        pendingAutoSyncRetryTasks.removeAll()
        pendingAutoSyncRetryIntentByKey.removeAll()
        autoSyncTransientRetryCountByKey.removeAll()
    }

    /// Coalesces dirty titles and debounces safe pushes to idle online Switches after local changes, game exits, or test triggers.
    @discardableResult
    package func notifyCloudOrLocalSaveChanged(titleID: String? = nil) -> Task<Void, Never> {
        if isNotifyingOwnSaveChange {
            return Task {}
        }
        let targetUpper = titleID?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let effectiveTitle = (targetUpper?.isEmpty == false) ? targetUpper : nil
        return scheduleDebouncedCloudDirectoryScan(onlyTitleID: effectiveTitle, forceCheck: effectiveTitle != nil)
    }

    /// CODE-04: Merges dirty title sets (full scan subsumes subsets) instead of letting a new title cancel pending scans.
    @discardableResult
    func scheduleDebouncedCloudDirectoryScan(onlyTitleID: String? = nil, forceCheck: Bool = false) -> Task<Void, Never> {
        if let onlyTitleID {
            let upper = onlyTitleID.uppercased()
            pendingDirtyCloudTitles.insert(upper)
            if forceCheck {
                pendingForceCloudTitles.insert(upper)
            }
        } else {
            pendingFullCloudScan = true
        }

        pendingCloudWatcherScanTask?.cancel()
        let debounce = max(0, cloudChangeDebounceSeconds)
        let task = Task { @MainActor [weak self] in
            if debounce > 0 {
                try? await Task.sleep(nanoseconds: UInt64(debounce * 1_000_000_000))
            }
            guard !Task.isCancelled, let self else { return }
            self.pendingCloudWatcherScanTask = nil
            let fullScan = self.pendingFullCloudScan
            let dirtyTitles = self.pendingDirtyCloudTitles
            let forcedTitles = self.pendingForceCloudTitles
            self.pendingFullCloudScan = false
            self.pendingDirtyCloudTitles.removeAll()
            self.pendingForceCloudTitles.removeAll()
            await self.performMergedCloudChangeAutoPushScan(
                fullScan: fullScan,
                dirtyTitles: dirtyTitles,
                forcedTitles: forcedTitles
            )
        }
        pendingCloudWatcherScanTask = task
        return task
    }

    /// Executes deferred Mac-busy intents after validating their original enqueue generation and context (CODE-04 + R2-03).
    /// Drops stale intents if config generation, slot, path, or UID changed instead of re-tagging for another player.
    @discardableResult
    package func flushPendingMacBusySyncs() -> Task<Void, Never> {
        let intents = Array(pendingMacBusyByKey.values)
        guard !intents.isEmpty else { return Task {} }
        return Task { @MainActor [weak self] in
            guard let self else { return }
            for intent in intents {
                guard !Task.isCancelled else { return }
                let pairKey = "\(intent.deviceID):\(intent.titleID)"
                self.pendingMacBusyByKey.removeValue(forKey: pairKey)
                guard intent.enqueuedConfigGeneration == self.configGeneration else {
                    switchSyncLog.info("Drop stale Mac-busy intent for \(intent.titleID, privacy: .public): config generation changed")
                    continue
                }
                await self.performAutoSync(
                    deviceID: intent.deviceID,
                    titleID: intent.titleID,
                    fallbackHost: intent.fallbackHost,
                    directionPolicy: intent.directionPolicy,
                    enqueuedConfigGeneration: intent.enqueuedConfigGeneration,
                    expectedIntent: intent
                )
            }
        }
    }

    /// Trigger 1: Pushes updated `save.dmsync` files via `.pushOnlyToSwitch` to idle, unpaused, online Switches that have not processed that version.
    func performMergedCloudChangeAutoPushScan(
        fullScan: Bool,
        dirtyTitles: Set<String>,
        forcedTitles: Set<String>
    ) async {
        guard !devices.isEmpty else { return }

        // Drain deferred Mac-busy items first using their original enqueue generation (R2-03: never re-stamp self.configGeneration).
        var flushedInThisPass: Set<String> = []
        if !pendingMacBusyByKey.isEmpty {
            let queued = Array(pendingMacBusyByKey.values)
            for intent in queued {
                guard !Task.isCancelled else { return }
                let pairKey = "\(intent.deviceID):\(intent.titleID)"
                if intent.enqueuedConfigGeneration != configGeneration {
                    pendingMacBusyByKey.removeValue(forKey: pairKey)
                    continue
                }
                guard let freshCtx = autoSyncContextProvider?(intent.titleID),
                      !freshCtx.isMacGameRunning(),
                      !CloudSaveCheck.hasPendingPullJournal(save: freshCtx.localSave) else {
                    continue
                }
                pendingMacBusyByKey.removeValue(forKey: pairKey)
                flushedInThisPass.insert(pairKey)
                await performAutoSync(
                    deviceID: intent.deviceID,
                    titleID: intent.titleID,
                    fallbackHost: intent.fallbackHost,
                    directionPolicy: intent.directionPolicy,
                    enqueuedConfigGeneration: intent.enqueuedConfigGeneration,
                    expectedIntent: intent
                )
            }
        }

        let contexts = fullScan || autoSyncContextProvider == nil ? (cloudEnabledContextsProvider?() ?? []) : []
        let targetTitles: [String] = {
            if fullScan {
                var all = contexts.map { $0.titleID.uppercased() }
                for t in dirtyTitles where !all.contains(t) { all.append(t) }
                return all
            }
            return dirtyTitles.sorted()
        }()
        guard !targetTitles.isEmpty else { return }

        let scanConfigGen = configGeneration
        for upper in targetTitles {
            guard !Task.isCancelled, scanConfigGen == configGeneration else { return }
            guard let ctx = autoSyncContextProvider?(upper) ?? contexts.first(where: { $0.titleID.uppercased() == upper }),
                  let cloudFolder = ctx.cloudFolder else {
                continue
            }
            let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: upper, slot: ctx.slot)
            let cloudHash = await Task.detached(priority: .utility) {
                DMSyncArchive.readArchive(at: cloudFile, into: nil)?.snapshot.hash
            }.value
            guard !Task.isCancelled, scanConfigGen == configGeneration else { return }
            guard let cloudHash, !cloudHash.isEmpty else { continue }

            // The actual write path checks Mac/cloud conflict under the resource locks.
            let isForced = forcedTitles.contains(upper)
            for dev in devices {
                let lowerID = dev.deviceID.lowercased()
                guard authFailureMessageByID[lowerID] == nil else { continue }
                let targetKey = CloudRelayTargetKey(
                    cloudPath: cloudFile.standardizedFileURL.path,
                    slot: ctx.slot,
                    deviceID: lowerID
                )
                // CODE-03: Track processed cloud versions per `(cloudPath, slot, deviceID)` so device A never suppresses device B;
                // also skip duplicates just handled by draining pendingMacBusyByKey in the same pass.
                let pairKey = "\(lowerID):\(upper)"
                if processedCloudHashByTarget[targetKey] == cloudHash,
                   (!isForced || flushedInThisPass.contains(pairKey)) {
                    continue
                }
                guard let online = onlineByID[lowerID] else { continue }

                if ctx.isMacGameRunning() || CloudSaveCheck.hasPendingPullJournal(save: ctx.localSave) {
                    recordMacBusyDeferred(
                        deviceID: lowerID,
                        titleID: upper,
                        host: online.host,
                        policy: .pushOnlyToSwitch,
                        context: ctx,
                        enqueuedConfigGeneration: scanConfigGen
                    )
                    continue
                }
                if online.paused || !online.runningTitle.isEmpty || isBusy(deviceID: lowerID, titleID: upper) {
                    var pending = pendingAutoPushTitlesByDevice[lowerID] ?? []
                    pending.insert(upper)
                    pendingAutoPushTitlesByDevice[lowerID] = pending
                    continue
                }
                await performAutoSync(
                    deviceID: lowerID,
                    titleID: upper,
                    fallbackHost: online.host,
                    directionPolicy: .pushOnlyToSwitch,
                    enqueuedConfigGeneration: scanConfigGen,
                    forceCheck: isForced
                )
            }
        }
    }

    /// CODE-03: Explicitly queues pushes to other paired Switches after device A pulls to cloud.
    func propagateCloudUpdateToOtherSwitches(excludingDeviceID sourceLowerID: String, titleID upper: String) {
        let enqueuedGen = configGeneration
        for dev in devices {
            let otherID = dev.deviceID.lowercased()
            if otherID == sourceLowerID { continue }
            if authFailureMessageByID[otherID] != nil { continue }
            if let online = onlineByID[otherID] {
                if online.paused || !online.runningTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy(deviceID: otherID, titleID: upper) {
                    var pending = pendingAutoPushTitlesByDevice[otherID] ?? []
                    pending.insert(upper)
                    pendingAutoPushTitlesByDevice[otherID] = pending
                } else {
                    scheduleAutoRelaySyncAfterGameExit(
                        deviceID: otherID,
                        titleID: upper,
                        host: online.host,
                        directionPolicy: .pushOnlyToSwitch,
                        enqueuedConfigGeneration: enqueuedGen
                    )
                }
            } else {
                var pending = pendingAutoPushTitlesByDevice[otherID] ?? []
                pending.insert(upper)
                pendingAutoPushTitlesByDevice[otherID] = pending
            }
        }
    }

    /// CODE-03: If the cloud changed from V1 to V2 during a frozen V1 push, do not mark V2 processed and trigger a rescan.
    func rescanIfCloudChangedDuringPush(titleID upper: String, cloudFile: URL, pushedHash: String) {
        Task { @MainActor [weak self] in
            let currentHash = await Task.detached(priority: .utility) {
                DMSyncArchive.readArchive(at: cloudFile, into: nil)?.snapshot.hash
            }.value
            guard let self, let currentHash, !currentHash.isEmpty, currentHash != pushedHash else { return }
            _ = self.scheduleDebouncedCloudDirectoryScan(onlyTitleID: upper, forceCheck: true)
        }
    }

    func notifySaveChangedWithoutEcho() {
        isNotifyingOwnSaveChange = true
        onSaveChanged()
        isNotifyingOwnSaveChange = false
    }

    /// Unified auto-relay entrypoint (CODE-03 + CODE-04 + CODE-05 + CODE-09 + PLAN-02 + R2-03 + R2-09):
    /// - Serializes by normalized `localSavePath` and `cloudPath`, re-resolving context and validating original intent after dequeue.
    /// - Drops stale intents on generation drift or disabled cloud.
    /// - Pauses auto-push writes during unresolved Mac <-> iCloud conflicts (keeping read-only checks).
    /// - Retries busy external locks with bounded retries and re-checks generation/online identity around each attempt.
    func performAutoSync(
        deviceID lowerID: String,
        titleID upper: String,
        fallbackHost: String,
        directionPolicy: SwitchSyncDirectionPolicy,
        enqueuedConfigGeneration: UInt64? = nil,
        expectedIntent: PendingAutoSyncIntent? = nil,
        forceCheck: Bool = false
    ) async {
        let targetConfigGen = expectedIntent?.enqueuedConfigGeneration ?? enqueuedConfigGeneration ?? configGeneration
        let activeKey = "\(lowerID):\(upper)"
        while let active = activeAutoSyncTasks[activeKey] {
            await active.value
            guard !Task.isCancelled, targetConfigGen == configGeneration else { return }
            if directionPolicy == .bidirectional && !forceCheck && !active.isCancelled { return }
        }
        let runToken = UUID()
        let runner = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeAutoSyncTokens[activeKey] == runToken {
                    self.activeAutoSyncTokens.removeValue(forKey: activeKey)
                    self.activeAutoSyncTasks.removeValue(forKey: activeKey)
                }
            }
            await self.executeAutoSyncBody(
                deviceID: lowerID,
                titleID: upper,
                fallbackHost: fallbackHost,
                directionPolicy: directionPolicy,
                enqueuedConfigGeneration: targetConfigGen,
                expectedIntent: expectedIntent,
                forceCheck: forceCheck
            )
        }
        activeAutoSyncTokens[activeKey] = runToken
        activeAutoSyncTasks[activeKey] = runner
        await runner.value
    }

    private func executeAutoSyncBody(
        deviceID lowerID: String,
        titleID upper: String,
        fallbackHost: String,
        directionPolicy: SwitchSyncDirectionPolicy,
        enqueuedConfigGeneration: UInt64,
        expectedIntent: PendingAutoSyncIntent?,
        forceCheck: Bool
    ) async {
        guard !Task.isCancelled else { return }
        guard enqueuedConfigGeneration == configGeneration else {
            switchSyncLog.info("Drop stale auto sync for \(upper, privacy: .public): config generation changed")
            return
        }
        guard authFailureMessageByID[lowerID] == nil else { return }
        guard devices.contains(where: { $0.deviceID.lowercased() == lowerID }) else { return }
        func deferForSwitchState(context: SwitchAutoSyncContext? = nil) {
            if directionPolicy == .pushOnlyToSwitch {
                var pending = pendingAutoPushTitlesByDevice[lowerID] ?? []
                pending.insert(upper)
                pendingAutoPushTitlesByDevice[lowerID] = pending
            } else {
                let intent = expectedIntent ?? captureAutoSyncIntent(
                    deviceID: lowerID,
                    titleID: upper,
                    host: fallbackHost,
                    policy: .bidirectional,
                    enqueuedConfigGeneration: enqueuedConfigGeneration
                )
                storePendingBidirectionalIntent(intent)
            }
            _ = context
        }
        guard let online = onlineByID[lowerID] else {
            if directionPolicy == .bidirectional {
                deferForSwitchState()
            }
            return
        }

        if online.paused || !online.runningTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            deferForSwitchState()
            return
        }

        // Pre-check context to pick resource lock keys, then acquire and re-resolve latest context and generation after dequeue (CODE-05 + R2-03).
        guard let initialContext = autoSyncContextProvider?(upper) else { return }
        if let expectedIntent {
            if expectedIntent.slot != initialContext.slot { return }
            if !expectedIntent.localSavePath.isEmpty,
               initialContext.localSave.standardizedFileURL.path != expectedIntent.localSavePath { return }
            if let expCloud = expectedIntent.cloudFolderPath,
               initialContext.cloudFolder?.standardizedFileURL.path != expCloud { return }
        }
        guard let initialCloudFolder = initialContext.cloudFolder else {
            _ = refreshTitle(upper, localSave: initialContext.localSave, cloudFile: nil, slot: initialContext.slot, includeDevice: initialContext.includeDevice)
            return
        }
        let initialCloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: initialCloudFolder, titleID: upper, slot: initialContext.slot)
        let resourceKeys = [
            "local:\(initialContext.localSave.standardizedFileURL.path)",
            "cloud:\(initialCloudFile.standardizedFileURL.path)",
        ]

        await acquireResourceLocks(keys: resourceKeys)
        defer { releaseResourceLocks(keys: resourceKeys) }

        guard !Task.isCancelled else { return }
        guard enqueuedConfigGeneration == configGeneration else {
            switchSyncLog.info("Drop queued auto sync for \(upper, privacy: .public): config generation changed while waiting for lock")
            return
        }
        guard authFailureMessageByID[lowerID] == nil else { return }
        guard let latestDev = devices.first(where: { $0.deviceID.lowercased() == lowerID }) else { return }
        if let expectedUID = expectedIntent?.expectedUserUID, !expectedUID.isEmpty,
           let currentUID = latestDev.preferredUserUID?.lowercased(), !currentUID.isEmpty,
           expectedUID != currentUID {
            switchSyncLog.info("Drop queued auto sync for \(upper, privacy: .public): Switch user UID changed")
            return
        }
        guard let latestOnline = onlineByID[lowerID] else {
            if directionPolicy == .bidirectional {
                deferForSwitchState()
            }
            return
        }
        if latestOnline.paused || !latestOnline.runningTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            deferForSwitchState()
            return
        }

        // Re-resolve current player, cloud folder, and toggles after dequeue (CODE-05 + R2-03).
        guard let context = autoSyncContextProvider?(upper) else { return }
        guard let cloudFolder = context.cloudFolder else {
            switchSyncLog.info("Drop queued auto sync for \(upper, privacy: .public): cloud sync turned off")
            return
        }
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: upper, slot: context.slot)
        // Drop stale intent immediately if slot or path changed while waiting for the lock.
        guard context.slot == initialContext.slot,
              context.localSave.standardizedFileURL.path == initialContext.localSave.standardizedFileURL.path,
              cloudFile.standardizedFileURL.path == initialCloudFile.standardizedFileURL.path else {
            switchSyncLog.info("Drop queued auto sync for \(upper, privacy: .public): save or cloud path changed")
            return
        }

        // CODE-04 + R2-03: Retain Mac-busy items with their original generation instead of dropping them silently.
        if context.isMacGameRunning() || CloudSaveCheck.hasPendingPullJournal(save: context.localSave) {
            recordMacBusyDeferred(
                deviceID: lowerID,
                titleID: upper,
                host: latestOnline.host,
                policy: directionPolicy,
                context: context,
                enqueuedConfigGeneration: enqueuedConfigGeneration
            )
            switchSyncLog.info("Defer auto sync for \(upper, privacy: .public): Mac game running or pending pull")
            return
        }

        // PLAN-02 + R2-06 + R3-06: Pause auto-write on Mac <-> iCloud conflict (evaluated off the main thread) and refresh read-only status only.
        let conflictCheck = context.hasPendingMacCloudConflict
        let hasMacConflict = await Task.detached(priority: .utility) { conflictCheck() }.value
        guard !Task.isCancelled, enqueuedConfigGeneration == configGeneration else { return }
        if hasMacConflict {
            switchSyncLog.info("Pause auto sync write for \(upper, privacy: .public): unresolved Mac-iCloud conflict")
            _ = refreshTitle(upper, localSave: context.localSave, cloudFile: cloudFile, slot: context.slot, includeDevice: context.includeDevice)
            return
        }

        let host = latestOnline.host.isEmpty ? (latestDev.lastHost ?? fallbackHost) : latestOnline.host
        guard !host.isEmpty else { return }

        let key = "\(lowerID):\(upper)"
        guard !busyKeys.contains(key) else {
            deferForSwitchState(context: context)
            return
        }
        busyKeys.insert(key)
        invalidateReadRefresh(for: upper)
        let rootDir = rootDirectory
        let transport = self.transport
        let nowDate = self.now()
        let maxAttempts = max(1, lockRetryAttempts)
        let retryDelayNs = UInt64(max(0.01, lockRetryDelaySeconds) * 1_000_000_000)

        let cloudHashBefore: String?
        if directionPolicy == .pushOnlyToSwitch && !forceCheck {
            cloudHashBefore = await Task.detached(priority: .utility) {
                DMSyncArchive.readArchive(at: cloudFile, into: nil)?.snapshot.hash
            }.value
        } else {
            cloudHashBefore = nil
        }

        // R2-03: Re-check config generation and online identity after awaiting cloudHashBefore.
        func isStillValidBeforeAttempt() -> (device: SwitchDeviceRecord, host: String)? {
            guard !Task.isCancelled,
                  enqueuedConfigGeneration == configGeneration,
                  authFailureMessageByID[lowerID] == nil,
                  let devNow = devices.first(where: { $0.deviceID.lowercased() == lowerID }),
                  let onlineNow = onlineByID[lowerID],
                  !onlineNow.paused,
                  onlineNow.runningTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            let h = onlineNow.host.isEmpty ? (devNow.lastHost ?? fallbackHost) : onlineNow.host
            return h.isEmpty ? nil : (devNow, h)
        }

        guard isStillValidBeforeAttempt() != nil else {
            busyKeys.remove(key)
            return
        }

        // CODE-03 + R2-09: Deduplicate non-forced auto-pushes already processed for this version; never suppress forceCheck scans.
        if directionPolicy == .pushOnlyToSwitch, !forceCheck, let cloudHashBefore, !cloudHashBefore.isEmpty {
            let targetKey = CloudRelayTargetKey(
                cloudPath: cloudFile.standardizedFileURL.path,
                slot: max(1, context.slot),
                deviceID: lowerID
            )
            if processedCloudHashByTarget[targetKey] == cloudHashBefore {
                busyKeys.remove(key)
                return
            }
        }

        var finalResult: Result<SwitchTitleSyncOutcome, Error> = .failure(SwitchBridgeFailure.saveLocked)
        var effectiveHostUsed = host
        for attempt in 0..<maxAttempts {
            // R2-03: Re-check generation, device presence, auth state, online state, and idle state before every attempt.
            guard let attemptTarget = isStillValidBeforeAttempt() else {
                busyKeys.remove(key)
                return
            }
            effectiveHostUsed = attemptTarget.host
            let diag = self.diagLog
            let worker = Task.detached(priority: .utility) { () -> Result<SwitchTitleSyncOutcome, Error> in
                do {
                    let outcome = try await self.runSerializedDeviceSession(
                        deviceID: lowerID,
                        reason: "autosync.\(directionPolicy).\(upper)"
                    ) {
                        let reg = try self.registryForSaveOperations(at: rootDir)
                        return try SwitchSyncBridge.relaySyncWithCloud(
                            device: attemptTarget.device,
                            host: attemptTarget.host,
                            titleID: upper,
                            localSave: context.localSave,
                            cloudFolder: cloudFolder,
                            slot: context.slot,
                            includeDevice: context.includeDevice,
                            registry: reg,
                            transport: transport,
                            isMacGameRunning: context.isMacGameRunning,
                            resolution: nil,
                            directionPolicy: directionPolicy,
                            now: nowDate,
                            diagLog: diag
                        )
                    }
                    return .success(outcome)
                } catch {
                    return .failure(error)
                }
            }
            let attemptResult = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            finalResult = attemptResult
            if case .failure(let err) = attemptResult,
               case SwitchBridgeFailure.saveLocked = err,
               attempt + 1 < maxAttempts {
                try? await Task.sleep(nanoseconds: retryDelayNs)
                continue
            }
            break
        }

        busyKeys.remove(key)
        guard !Task.isCancelled else { return }

        switch finalResult {
        case .success(let outcome):
            // Refresh lastSeen/onlineByID and reset transient retry counters on any successful exchange.
            autoSyncTransientRetryCountByKey.removeValue(forKey: key)
            pendingAutoSyncRetryTasks.removeValue(forKey: key)?.cancel()
            pendingAutoSyncRetryIntentByKey.removeValue(forKey: key)
            recordAuthenticatedReachability(deviceID: lowerID, host: effectiveHostUsed)
            switch outcome {
            case .pulledFromSwitchToCloud(let newHash, let files):
                recordProcessedCloudVersion(cloudFile: cloudFile, slot: context.slot, deviceID: lowerID, cloudHash: newHash)
                diagLog.record(component: "mac.autosync", event: "auto_sync_pulled_to_cloud", trigger: String(describing: directionPolicy), fields: ["deviceID": lowerID, "titleID": upper, "hash": newHash, "files": String(files)])
                switchSyncLog.info("Auto relay synced \(upper, privacy: .public) from \(latestDev.deviceName, privacy: .public) to iCloud (\(files) files)")
                notifySaveChangedWithoutEcho()
                recordSyncSuccessMessage(
                    titleID: upper,
                    text: String(format: localizer.t("switchSync.autoRelayPulled"), latestDev.deviceName, files)
                )
                // CODE-03: After device A pulls to cloud, queue pushes to other online Switches.
                propagateCloudUpdateToOtherSwitches(excludingDeviceID: lowerID, titleID: upper)
            case .pushedFromCloudToSwitch(let pushedHash, let newGen, let frozenCloudHash):
                recordAuthenticatedReachability(deviceID: lowerID, host: effectiveHostUsed, generation: newGen)
                // R2-09: Deduplicate using the exact raw cloud hash frozen and sent by SyncCoordinator.
                let recordedHash = frozenCloudHash ?? cloudHashBefore ?? pushedHash
                recordProcessedCloudVersion(cloudFile: cloudFile, slot: context.slot, deviceID: lowerID, cloudHash: recordedHash)
                diagLog.record(component: "mac.autosync", event: "auto_sync_pushed_to_switch", trigger: String(describing: directionPolicy), fields: ["deviceID": lowerID, "titleID": upper, "hash": recordedHash, "gen": String(newGen)])
                switchSyncLog.info("Auto pushed iCloud save for \(upper, privacy: .public) to \(latestDev.deviceName, privacy: .public)")
                recordSyncSuccessMessage(
                    titleID: upper,
                    text: String(format: localizer.t("switchSync.autoRelayPushed"), latestDev.deviceName)
                )
                rescanIfCloudChangedDuringPush(titleID: upper, cloudFile: cloudFile, pushedHash: recordedHash)
            case .alreadyInStep(_, let verifiedCloudRawHash):
                // R3-06: Cache only the coordinator-verified raw cloud hash; skip caching when nil so stale V1 never marks V2.
                if let verifiedCloudRawHash, !verifiedCloudRawHash.isEmpty {
                    recordProcessedCloudVersion(cloudFile: cloudFile, slot: context.slot, deviceID: lowerID, cloudHash: verifiedCloudRawHash)
                }
                // B07/B17: Clear stale warnings only when all other devices for this title are also online, fresh, and consistent.
                let otherRows = (titleStatuses[upper] ?? []).filter { $0.deviceID.lowercased() != lowerID }
                let allOthersClear = otherRows.count + 1 >= devices.count && otherRows.allSatisfy { $0.isOnline && $0.isFreshQuery && !$0.isFromOfflineCache && !$0.authFailed && ($0.errorMessage ?? "").isEmpty && $0.consistency == .synced }
                if allOthersClear, let prevMsg = lastSyncMessageByTitle[upper], !prevMsg.ok { lastSyncMessageByTitle.removeValue(forKey: upper) }
                diagLog.record(component: "mac.autosync", event: "auto_sync_already_in_step", trigger: String(describing: directionPolicy), fields: ["deviceID": lowerID, "titleID": upper])
                switchSyncLog.debug("Auto sync check for \(upper, privacy: .public): already in step")
            case .skippedLocalNewer(let cHash, let sHash):
                diagLog.record(component: "mac.autosync", event: "auto_sync_skipped_direction", trigger: String(describing: directionPolicy), fields: ["deviceID": lowerID, "titleID": upper, "reason": "skippedLocalNewer", "cloudHash": Self.shortHashPrefix(cHash), "switchHash": Self.shortHashPrefix(sHash)])
                switchSyncLog.info("Auto sync skipped local newer for \(upper, privacy: .public)")
            case .skippedRemoteNewer(let cHash, let sHash):
                diagLog.record(component: "mac.autosync", event: "auto_sync_skipped_direction", trigger: String(describing: directionPolicy), fields: ["deviceID": lowerID, "titleID": upper, "reason": "skippedRemoteNewer", "cloudHash": Self.shortHashPrefix(cHash), "switchHash": Self.shortHashPrefix(sHash)])
                switchSyncLog.info("Auto sync skipped remote newer for \(upper, privacy: .public)")
                if directionPolicy == .pushOnlyToSwitch {
                    scheduleBidirectionalRecheckIfAllowed(
                        deviceID: lowerID, titleID: upper, host: effectiveHostUsed,
                        switchHash: sHash, enqueuedConfigGeneration: enqueuedConfigGeneration,
                        context: context, cloudFolder: cloudFolder,
                        expectedUserUID: latestDev.preferredUserUID?.lowercased()
                    )
                }
            case .skippedRemoteMissingContainer:
                diagLog.record(component: "mac.autosync", event: "auto_sync_skipped_missing_container", trigger: String(describing: directionPolicy), fields: ["deviceID": lowerID, "titleID": upper])
                switchSyncLog.debug("Auto sync skipped \(upper, privacy: .public): Switch has no save container yet")
            case .skippedBusy:
                diagLog.record(component: "mac.autosync", event: "auto_sync_skipped_busy", trigger: String(describing: directionPolicy), fields: ["deviceID": lowerID, "titleID": upper])
                deferForSwitchState(context: context)
                return
            case .conflict:
                diagLog.record(level: "warning", component: "mac.autosync", event: "auto_sync_conflict", trigger: String(describing: directionPolicy), fields: ["deviceID": lowerID, "titleID": upper])
                switchSyncLog.warning("Auto sync conflict for \(upper, privacy: .public): both Switch and iCloud changed; waiting for user choice")
                lastSyncMessageByTitle[upper] = (localizer.t("switchSync.autoRelayConflict"), false)
            }
        case .failure(let err):
            if let syncErr = err as? SwitchSyncError, let reason = syncErr.authFailureReason {
                recordDeviceAuthFailure(deviceID: lowerID, message: describeError(err), reason: reason)
                autoSyncTransientRetryCountByKey.removeValue(forKey: key)
                pendingAutoSyncRetryTasks.removeValue(forKey: key)?.cancel()
                pendingAutoSyncRetryIntentByKey.removeValue(forKey: key)
            } else if case SwitchBridgeFailure.saveLocked = err {
                recordMacBusyDeferred(
                    deviceID: lowerID,
                    titleID: upper,
                    host: effectiveHostUsed,
                    policy: directionPolicy,
                    context: context,
                    enqueuedConfigGeneration: enqueuedConfigGeneration
                )
            } else if Self.isRetryableAutoSyncTransportError(err) {
                if case SwitchSyncError.connectionFailed = err {
                    // B03: Trip the wake sweep circuit breaker on connection failure to avoid queuing 4s SYN timeouts for remaining titles.
                    wakeSweepAbortReasonByDevice[lowerID] = "connection_failed"
                }
                diagLog.record(
                    level: "error",
                    component: "mac.autosync",
                    event: "auto_sync_transport_failed",
                    trigger: String(describing: directionPolicy),
                    fields: ["deviceID": lowerID, "titleID": upper, "error": String(describing: err)]
                )
                let preservedIntent = expectedIntent ?? PendingAutoSyncIntent(
                    deviceID: lowerID,
                    titleID: upper,
                    fallbackHost: effectiveHostUsed,
                    directionPolicy: directionPolicy,
                    slot: context.slot,
                    localSavePath: context.localSave.standardizedFileURL.path,
                    cloudFolderPath: cloudFolder.standardizedFileURL.path,
                    expectedUserUID: latestDev.preferredUserUID?.lowercased(),
                    enqueuedConfigGeneration: enqueuedConfigGeneration
                )
                handleTransientAutoSyncFailure(
                    error: err,
                    key: key,
                    intent: preservedIntent
                )
                switchSyncLog.error("Auto sync failed title=\(upper, privacy: .public) device=\(lowerID, privacy: .public): \(String(describing: err), privacy: .public)")
                return
            } else {
                autoSyncTransientRetryCountByKey.removeValue(forKey: key)
                pendingAutoSyncRetryTasks.removeValue(forKey: key)?.cancel()
                pendingAutoSyncRetryIntentByKey.removeValue(forKey: key)
            }
            switchSyncLog.error("Auto sync failed title=\(upper, privacy: .public) device=\(lowerID, privacy: .public): \(String(describing: err), privacy: .public)")
        }

        // Skip a redundant second refreshTitle TCP request for invisible titles that are synced, skipped, or notFound on Switch.
        let skipRedundantRefresh: Bool = {
            if titleStatuses[upper] == nil && !activeVisibleTitleIDs.contains(upper) { return true }
            guard !activeVisibleTitleIDs.contains(upper) else { return false }
            switch finalResult {
            case .success(let outcome):
                switch outcome {
                case .alreadyInStep, .skippedLocalNewer, .skippedRemoteNewer, .skippedRemoteMissingContainer:
                    return true
                case .pulledFromSwitchToCloud, .pushedFromCloudToSwitch, .skippedBusy, .conflict:
                    return false
                }
            case .failure(let err):
                if case SwitchSyncError.notFound = err {
                    return true
                }
                return false
            }
        }()
        completeAutoSyncRound(deviceID: lowerID, titleID: upper, context: context, cloudFile: cloudFile, skipRedundantRefresh: skipRedundantRefresh)
    }
}
