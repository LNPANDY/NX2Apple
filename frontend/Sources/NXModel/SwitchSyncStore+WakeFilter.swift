import Foundation
import NXCore
import SwitchSaveSync

@MainActor
extension SwitchSyncStore {
    struct WakeSweepCandidateInput: Sendable {
        let index: Int
        let titleID: String
        let cloudFolder: URL
        let slot: Int
        let includeDevice: Bool
    }

    struct WakeSweepCandidate: Sendable {
        let titleID: String
        let cloudFile: URL
        let hasCloudOrPlaceholder: Bool
        let hasBaseline: Bool
    }

    /// Trigger 2: After a paired Switch wakes from offline, run deferred game-exit `.bidirectional` intents first, then pre-filtered active cloud candidates.
    @discardableResult
    func scheduleAutoPushOnSwitchWake(deviceID lowerID: String, item: DiscoveredSwitch) -> Task<Void, Never>? {
        guard !item.paused, item.activeTitle == nil, authFailureMessageByID[lowerID] == nil,
              devices.contains(where: { $0.deviceID.lowercased() == lowerID }),
              cloudEnabledContextsProvider != nil || pendingAutoRelayIntentsByDevice[lowerID] != nil else { return nil }
        let enqueuedGen = configGeneration
        pendingWakeSyncTasks.removeValue(forKey: lowerID)?.cancel()
        let debounce = max(0, wakeSyncDebounceSeconds)
        let host = item.host
        let task = Task { @MainActor [weak self] in
            if debounce > 0 {
                try? await Task.sleep(nanoseconds: UInt64(debounce * 1_000_000_000))
            }
            guard !Task.isCancelled, let self else { return }
            await self.performWakeAutoPushSweep(deviceID: lowerID, fallbackHost: host, enqueuedConfigGeneration: enqueuedGen)
            if !Task.isCancelled { self.pendingWakeSyncTasks.removeValue(forKey: lowerID) }
        }
        pendingWakeSyncTasks[lowerID] = task
        return task
    }

    private func makeWakeFilterInputs(
        contexts: [SwitchAutoSyncContext],
        deviceID lowerID: String,
        excluding pendingBidirectional: Set<String>
    ) -> [WakeSweepCandidateInput] {
        var inputs: [WakeSweepCandidateInput] = []
        inputs.reserveCapacity(contexts.count)
        for (idx, ctx) in contexts.enumerated() {
            let upper = ctx.titleID.uppercased()
            if pendingBidirectional.contains(upper) { continue }
            // CODE-04: Do not race ahead of an already-queued `.bidirectional` game-exit check for this title.
            if pendingAutoSyncPolicyByKey["\(lowerID):\(upper)"] == .bidirectional { continue }
            guard let cloudFolder = ctx.cloudFolder else { continue }
            inputs.append(WakeSweepCandidateInput(
                index: idx,
                titleID: upper,
                cloudFolder: cloudFolder,
                slot: ctx.slot,
                includeDevice: ctx.includeDevice
            ))
        }
        return inputs
    }

    private func performWakeAutoPushSweep(
        deviceID lowerID: String,
        fallbackHost: String,
        enqueuedConfigGeneration: UInt64
    ) async {
        guard let devRecord = devices.first(where: { $0.deviceID.lowercased() == lowerID }) else { return }
        guard authFailureMessageByID[lowerID] == nil else { return }


        let sweepOpID = "wake-\(UUID().uuidString.prefix(8))"
        let sweepStart = now()
        let initialEndpoint = onlineByID[lowerID].map { "\($0.host):\($0.tcpPort)" } ?? fallbackHost
        if let online = onlineByID[lowerID] {
            lastWakeSweepAtByDevice[lowerID] = sweepStart
            lastWakeSweepGenByDevice[lowerID] = online.generation
            lastWakeSweepEndpointByDevice[lowerID] = initialEndpoint
        }
        wakeSweepAbortReasonByDevice.removeValue(forKey: lowerID)
        diagLog.record(
            component: "mac.wake",
            event: "wake_sweep_started",
            opID: sweepOpID,
            trigger: "switch_wake",
            fields: ["deviceID": lowerID, "gen": onlineByID[lowerID].map { String($0.generation) } ?? "unknown"]
        )

        // CODE-04 + R2-03: Re-validate deferred game-exit intents against their original generation and context before running `.bidirectional`.
        let pendingBidirectionalMap = pendingAutoRelayIntentsByDevice.removeValue(forKey: lowerID) ?? [:]
        let pendingBidirectional = Set(pendingBidirectionalMap.keys)
        var remainingBidirectional = pendingBidirectionalMap
        func restoreRemainingBidirectional() {
            guard !remainingBidirectional.isEmpty else { return }
            var current = pendingAutoRelayIntentsByDevice[lowerID] ?? [:]
            for (k, v) in remainingBidirectional where current[k] == nil {
                current[k] = v
            }
            pendingAutoRelayIntentsByDevice[lowerID] = current
        }
        for upper in pendingBidirectional.sorted() {
            guard !Task.isCancelled else {
                restoreRemainingBidirectional()
                return
            }
            if let abortReason = wakeSweepAbortReasonByDevice.removeValue(forKey: lowerID) {
                restoreRemainingBidirectional()
                deferredWakeSweepNeededByDevice.insert(lowerID)
                scheduleDeferredWakeRetry(deviceID: lowerID, after: wakeSweepCooldownSeconds)
                diagLog.record(
                    level: "warning",
                    component: "mac.wake",
                    event: "wake_sweep_circuit_broken",
                    opID: sweepOpID,
                    trigger: abortReason,
                    durationMs: Int((now().timeIntervalSince(sweepStart) * 1000).rounded()),
                    fields: ["deviceID": lowerID, "restoredPending": String(remainingBidirectional.count)]
                )
                return
            }
            guard let intent = remainingBidirectional.removeValue(forKey: upper) else { continue }
            guard intent.enqueuedConfigGeneration == configGeneration else { continue }
            await performAutoSync(
                deviceID: lowerID,
                titleID: upper,
                fallbackHost: fallbackHost,
                directionPolicy: .bidirectional,
                enqueuedConfigGeneration: intent.enqueuedConfigGeneration,
                expectedIntent: intent,
                forceCheck: true
            )
        }

        let contexts = (cloudEnabledContextsProvider?() ?? []).filter { $0.cloudFolder != nil }
        let filterInputs = makeWakeFilterInputs(contexts: contexts, deviceID: lowerID, excluding: pendingBidirectional)
        let preferredUID = devRecord.preferredUserUID ?? ""
        let rootDir = rootDirectory
        let visibleSnapshot = activeVisibleTitleIDs
        let recent = lastPlayedByID[lowerID]
        let processedSnapshot = processedCloudHashByTarget
        let filteredCandidates = await Task.detached(priority: .utility) {
            SwitchSyncStore.filterAndPrioritizeWakeCandidates(
                deviceID: lowerID,
                preferredUserUID: preferredUID,
                rootDirectory: rootDir,
                candidates: filterInputs,
                activeVisibleTitleIDs: visibleSnapshot,
                processedCloudHashByTarget: processedSnapshot,
                skipProcessedCloudHash: false,
                recentTitleID: recent
            )
        }.value

        guard !Task.isCancelled, enqueuedConfigGeneration == configGeneration else { return }

        var checkedCount = 0
        for candidate in filteredCandidates {
            let upper = candidate.titleID
            if pendingAutoSyncPolicyByKey["\(lowerID):\(upper)"] == .bidirectional { continue }
            guard !Task.isCancelled, enqueuedConfigGeneration == configGeneration else { return }
            if let abortReason = wakeSweepAbortReasonByDevice.removeValue(forKey: lowerID) {
                deferredWakeSweepNeededByDevice.insert(lowerID)
                scheduleDeferredWakeRetry(deviceID: lowerID, after: wakeSweepCooldownSeconds)
                diagLog.record(
                    level: "warning",
                    component: "mac.wake",
                    event: "wake_sweep_circuit_broken",
                    opID: sweepOpID,
                    trigger: abortReason,
                    durationMs: Int((now().timeIntervalSince(sweepStart) * 1000).rounded()),
                    fields: ["deviceID": lowerID, "checked": String(checkedCount), "total": String(filteredCandidates.count)]
                )
                return
            }
            guard let online = onlineByID[lowerID] else {
                diagLog.record(
                    level: "warning",
                    component: "mac.wake",
                    event: "wake_sweep_stopped_offline",
                    opID: sweepOpID,
                    trigger: "device_went_offline",
                    durationMs: Int((now().timeIntervalSince(sweepStart) * 1000).rounded()),
                    fields: ["deviceID": lowerID, "checked": String(checkedCount), "total": String(filteredCandidates.count)]
                )
                return
            }
            // A game start invalidates the general wake sweep. Only actual exits
            // and independently observed cloud edits may be deferred until idle.
            guard !online.paused, online.activeTitle == nil else { return }
            if isBusy(deviceID: lowerID, titleID: upper) { continue }
            checkedCount += 1
            await performAutoSync(
                deviceID: lowerID,
                titleID: upper,
                fallbackHost: online.host.isEmpty ? fallbackHost : online.host,
                directionPolicy: .bidirectional,
                enqueuedConfigGeneration: enqueuedConfigGeneration,
                forceCheck: true
            )
        }
        let hasPendingNow = !(pendingAutoRelayIntentsByDevice[lowerID]?.isEmpty ?? true)
        if !hasPendingNow && !deferredWakeSweepNeededByDevice.contains(lowerID) {
            deferredWakeRetryCountByDevice.removeValue(forKey: lowerID)
        }
        diagLog.record(
            component: "mac.wake",
            event: "wake_sweep_finished",
            opID: sweepOpID,
            trigger: "switch_wake",
            durationMs: Int((now().timeIntervalSince(sweepStart) * 1000).rounded()),
            fields: ["deviceID": lowerID, "checked": String(checkedCount), "total": String(filteredCandidates.count), "hasPending": String(hasPendingNow)]
        )

    }

    /// B03: Schedules a bounded single-device follow-up sweep after a cooldown `generation_bump` or `connection_failed` circuit break.
    func scheduleDeferredWakeRetry(deviceID lowerID: String, after delay: TimeInterval) {
        guard deferredWakeRetryTaskByDevice[lowerID] == nil else { return }
        let used = deferredWakeRetryCountByDevice[lowerID] ?? 0
        guard used < maxDeferredWakeRetries else {
            diagLog.record(
                level: "warning",
                component: "mac.wake",
                event: "wake_deferred_retry_exhausted",
                trigger: "retry_cap",
                fields: ["deviceID": lowerID, "attempts": String(used)]
            )
            return
        }
        deferredWakeRetryCountByDevice[lowerID] = used + 1
        let sleepNs = UInt64(max(0.05, delay) * 1_000_000_000)
        deferredWakeRetryTaskByDevice[lowerID] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: sleepNs)
            guard !Task.isCancelled, let self else { return }
            self.deferredWakeRetryTaskByDevice.removeValue(forKey: lowerID)
            guard self.deferredWakeSweepNeededByDevice.remove(lowerID) != nil,
                  self.authFailureMessageByID[lowerID] == nil,
                  let online = self.onlineByID[lowerID],
                  !online.paused,
                  online.activeTitle == nil else { return }
            self.lastWakeSweepAtByDevice.removeValue(forKey: lowerID)
            self.diagLog.record(
                component: "mac.wake",
                event: "wake_deferred_retry_fired",
                trigger: "cooldown_elapsed",
                fields: ["deviceID": lowerID, "attempt": String(used + 1)]
            )
            _ = self.scheduleAutoPushOnSwitchWake(deviceID: lowerID, item: online)
        }
    }

    /// Background pre-filter and priority sort for wake auto-sync (zero main-thread disk I/O):
    /// - Skips games with no local `save*.dmsync`, no `.icloud` placeholder, and no `lastSyncedHash` baseline to prevent 100+ empty TCP connects.
    /// - Keeps titles that previously had a baseline even when the cloud save disappeared (PLAN-07 deletion conflict detection).
    /// - Bidirectional wake mode (`skipProcessedCloudHash == false`) never skips active games just because the cloud hash is unchanged.
    /// - Priority: `activeVisibleTitleIDs` -> titles with baseline or prior Switch save -> other titles with cloud saves/placeholders.
    nonisolated static func filterAndPrioritizeWakeCandidates(
        deviceID lowerID: String,
        preferredUserUID: String,
        rootDirectory: URL,
        candidates: [WakeSweepCandidateInput],
        activeVisibleTitleIDs: Set<String>,
        processedCloudHashByTarget: [CloudRelayTargetKey: String],
        skipProcessedCloudHash: Bool = false,
        recentTitleID: String? = nil,
        fileManager fm: FileManager = .default
    ) -> [WakeSweepCandidate] {
        guard !candidates.isEmpty else { return [] }
        let reg = try? SwitchDeviceRegistry(rootDirectory: rootDirectory, fileManager: fm)
        var kept: [(tier: Int, size: UInt64, index: Int, candidate: WakeSweepCandidate)] = []
        kept.reserveCapacity(min(candidates.count, 16))

        for item in candidates {
            let upper = item.titleID.uppercased()
            let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: item.cloudFolder, titleID: upper, slot: item.slot)
            let hasCloudFile = fm.fileExists(atPath: cloudFile.path)
            let hasPlaceholder = !hasCloudFile
                && fm.fileExists(atPath: DMSyncArchive.iCloudPlaceholderURL(for: cloudFile).path)

            let scope = SwitchSyncScope(
                deviceID: lowerID,
                titleID: upper,
                userUID: preferredUserUID,
                slot: item.slot,
                includeDevice: item.includeDevice,
                cloudFileURL: cloudFile
            )
            let meta = reg?.loadRelayMetadata(scope: scope)
            var hasBaseline = !(meta?.lastSyncedHash ?? "").isEmpty
            if !hasBaseline, preferredUserUID.isEmpty, let reg {
                hasBaseline = hasAnyPersistedBaseline(
                    registry: reg,
                    deviceID: lowerID,
                    titleID: upper,
                    fileManager: fm
                )
            }

            // Skip with 0 TCP calls when there is no cloud file, no .icloud placeholder, and no lastSyncedHash baseline.
            guard hasCloudFile || hasPlaceholder || hasBaseline else {
                continue
            }

            // Deduplicate processed cloud hashes only when requested; wake bidirectional scans must still check the Switch side.
            if skipProcessedCloudHash,
               hasCloudFile,
               let currentCloudHash = DMSyncArchive.readArchive(at: cloudFile, into: nil)?.snapshot.hash,
               !currentCloudHash.isEmpty {
                let targetKey = CloudRelayTargetKey(
                    cloudPath: cloudFile.standardizedFileURL.path,
                    slot: max(1, item.slot),
                    deviceID: lowerID
                )
                if processedCloudHashByTarget[targetKey] == currentCloudHash,
                   meta?.lastSwitchHash == currentCloudHash {
                    continue
                }
            }

            let knownOnSwitch = hasBaseline || (meta?.files ?? 0) > 0 || !(meta?.lastSwitchHash ?? "").isEmpty
            let tier: Int = {
                if upper == recentTitleID { return -1 }
                if activeVisibleTitleIDs.contains(upper) { return 0 }
                if knownOnSwitch { return 1 }
                return 2
            }()
            kept.append((
                tier: tier,
                size: (try? fm.attributesOfItem(atPath: cloudFile.path)[.size] as? NSNumber)?.uint64Value ?? UInt64.max,
                index: item.index,
                candidate: WakeSweepCandidate(
                    titleID: upper,
                    cloudFile: cloudFile,
                    hasCloudOrPlaceholder: hasCloudFile || hasPlaceholder,
                    hasBaseline: hasBaseline
                )
            ))
        }

        // Preserve catalogue order within the same 64 KiB transfer block.
        kept.sort { ($0.tier, $0.size >> 16, $0.index) < ($1.tier, $1.size >> 16, $1.index) }
        return kept.map(\.candidate)
    }

    private nonisolated static func hasAnyPersistedBaseline(
        registry: SwitchDeviceRegistry,
        deviceID lowerID: String,
        titleID upper: String,
        fileManager fm: FileManager
    ) -> Bool {
        let scopesDir = registry.relayDirectory(deviceID: lowerID, titleID: upper)
            .appendingPathComponent("scopes", isDirectory: true)
        guard let subdirs = try? fm.contentsOfDirectory(atPath: scopesDir.path), !subdirs.isEmpty else {
            return false
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for name in subdirs {
            let metaURL = scopesDir
                .appendingPathComponent(name, isDirectory: true)
                .appendingPathComponent("meta.json", isDirectory: false)
            guard let data = try? Data(contentsOf: metaURL),
                  let meta = try? decoder.decode(RelayTitleMetadata.self, from: data),
                  !(meta.lastSyncedHash ?? "").isEmpty else {
                continue
            }
            return true
        }
        return false
    }

    /// Classifies retryable transient transport errors (`ioFailed` / `connectionFailed`); never retries auth, `notFound`, conflict, busy, or stale auth.
    nonisolated static func isRetryableAutoSyncTransportError(_ error: Error) -> Bool {
        guard let syncErr = error as? SwitchSyncError else { return false }
        if case .invalidAddress = syncErr { return false }
        return syncErr.isTransportFailure
    }

    /// Handles bounded backoff retries or pending retention on transient transport errors (R2-03: never re-stamp configGeneration).
    func handleTransientAutoSyncFailure(
        error: Error,
        key: String,
        intent: PendingAutoSyncIntent
    ) {
        let lowerID = intent.deviceID.lowercased()
        let upper = intent.titleID.uppercased()
        guard intent.enqueuedConfigGeneration == configGeneration,
              authFailureMessageByID[lowerID] == nil,
              devices.contains(where: { $0.deviceID.lowercased() == lowerID }) else {
            autoSyncTransientRetryCountByKey.removeValue(forKey: key)
            pendingAutoSyncRetryTasks.removeValue(forKey: key)?.cancel()
            pendingAutoSyncRetryIntentByKey.removeValue(forKey: key)
            return
        }

        let isConnectionFailed: Bool = {
            if case SwitchSyncError.connectionFailed = error { return true }
            return false
        }()

        // Offline or connection failed (timeout/refused): keep the original-generation bidirectional intent.
        // Schedule a bounded follow-up if the device is still online via active beacons.
        if onlineByID[lowerID] == nil || isConnectionFailed {
            autoSyncTransientRetryCountByKey.removeValue(forKey: key)
            pendingAutoSyncRetryTasks.removeValue(forKey: key)?.cancel()
            pendingAutoSyncRetryIntentByKey.removeValue(forKey: key)
            if intent.directionPolicy == .bidirectional {
                storePendingBidirectionalIntent(intent)
                if let online = onlineByID[lowerID], !online.paused, online.activeTitle == nil {
                    deferredWakeSweepNeededByDevice.insert(lowerID)
                    scheduleDeferredWakeRetry(deviceID: lowerID, after: wakeSweepCooldownSeconds)
                    diagLog.record(
                        component: "mac.wake",
                        event: "wake_deferred_retry_scheduled",
                        trigger: isConnectionFailed ? "connection_failed" : "offline_pending",
                        fields: ["deviceID": lowerID, "titleID": upper, "delayMs": String(Int((wakeSweepCooldownSeconds * 1000).rounded()))]
                    )
                }
            } else {
                var pending = pendingAutoPushTitlesByDevice[lowerID] ?? []
                pending.insert(upper)
                pendingAutoPushTitlesByDevice[lowerID] = pending
            }
            return
        }

        // Device still actively online (e.g. ioFailed("recv() failed: 54")): run bounded backoff retries (default up to 3x: 2s / 4s / 8s).
        let attemptIndex = autoSyncTransientRetryCountByKey[key] ?? 0
        guard attemptIndex < autoSyncTransientRetryDelays.count else {
            autoSyncTransientRetryCountByKey.removeValue(forKey: key)
            pendingAutoSyncRetryTasks.removeValue(forKey: key)?.cancel()
            pendingAutoSyncRetryIntentByKey.removeValue(forKey: key)
            if intent.directionPolicy == .bidirectional {
                storePendingBidirectionalIntent(intent)
                if let online = onlineByID[lowerID], !online.paused, online.activeTitle == nil {
                    deferredWakeSweepNeededByDevice.insert(lowerID)
                    scheduleDeferredWakeRetry(deviceID: lowerID, after: wakeSweepCooldownSeconds)
                }
            }
            return
        }

        let delay = max(0.01, autoSyncTransientRetryDelays[attemptIndex])
        autoSyncTransientRetryCountByKey[key] = attemptIndex + 1
        pendingAutoSyncRetryTasks.removeValue(forKey: key)?.cancel()
        pendingAutoSyncRetryIntentByKey[key] = intent
        let retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.pendingAutoSyncRetryTasks.removeValue(forKey: key)
            self.pendingAutoSyncRetryIntentByKey.removeValue(forKey: key)
            guard intent.enqueuedConfigGeneration == self.configGeneration,
                  self.authFailureMessageByID[lowerID] == nil,
                  self.devices.contains(where: { $0.deviceID.lowercased() == lowerID }) else {
                self.autoSyncTransientRetryCountByKey.removeValue(forKey: key)
                return
            }
            guard let online = self.onlineByID[lowerID] else {
                if intent.directionPolicy == .bidirectional {
                    self.storePendingBidirectionalIntent(intent)
                }
                return
            }
            await self.performAutoSync(
                deviceID: lowerID,
                titleID: upper,
                fallbackHost: online.host.isEmpty ? intent.fallbackHost : online.host,
                directionPolicy: intent.directionPolicy,
                enqueuedConfigGeneration: intent.enqueuedConfigGeneration,
                expectedIntent: intent,
                forceCheck: true
            )
        }
        pendingAutoSyncRetryTasks[key] = retryTask
    }
}
