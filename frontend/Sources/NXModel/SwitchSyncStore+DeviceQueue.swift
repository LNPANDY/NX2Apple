import Foundation
import NXCore
import SwitchSaveSync

/// Per-device TCP session serializer (strict FIFO per `deviceID`, parallel across different devices, cancellation-safe).
///
/// Lock ordering: `resourceKeys` (if held) -> `deviceSessionCoordinator(deviceID)` -> `SaveStoreLockHandle`.
/// Never invoke `refreshTitle` or re-acquire the same `deviceID` lock while held.
actor SwitchDeviceSessionCoordinator {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var lockedDevices: Set<String> = []
    private var waitersByDevice: [String: [Waiter]] = [:]

    func acquire(deviceID: String) async -> Bool {
        let key = deviceID.lowercased()
        if !lockedDevices.contains(key) {
            lockedDevices.insert(key)
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                var queue = waitersByDevice[key] ?? []
                queue.append(Waiter(id: waiterID, continuation: continuation))
                waitersByDevice[key] = queue
            }
        } onCancel: {
            Task { await self.cancelWaiter(deviceID: key, waiterID: waiterID) }
        }
    }

    private func cancelWaiter(deviceID key: String, waiterID: UUID) {
        guard var queue = waitersByDevice[key],
              let idx = queue.firstIndex(where: { $0.id == waiterID }) else { return }
        let removed = queue.remove(at: idx)
        if queue.isEmpty {
            waitersByDevice.removeValue(forKey: key)
        } else {
            waitersByDevice[key] = queue
        }
        removed.continuation.resume(returning: false)
    }

    func release(deviceID: String) {
        let key = deviceID.lowercased()
        while var queue = waitersByDevice[key], !queue.isEmpty {
            let next = queue.removeFirst()
            if queue.isEmpty {
                waitersByDevice.removeValue(forKey: key)
            } else {
                waitersByDevice[key] = queue
            }
            next.continuation.resume(returning: true)
            return
        }
        lockedDevices.remove(key)
    }

    func withLock<T: Sendable>(
        deviceID: String,
        reason: String,
        diagLog: SyncDiagnosticLog? = nil,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        let key = deviceID.lowercased()
        let tWaitStart = Date()
        let acquired = await acquire(deviceID: key)
        guard acquired else {
            throw SwitchSyncError.operationCancelled("Cancelled while waiting for Switch session lock (\(reason)).")
        }
        let waitedMs = Int((Date().timeIntervalSince(tWaitStart) * 1000).rounded())
        if waitedMs >= 5 {
            diagLog?.record(
                component: "mac.session",
                event: "device_session_queued",
                trigger: reason,
                durationMs: waitedMs,
                fields: ["deviceID": key, "waitMs": String(waitedMs)]
            )
        }
        defer {
            self.release(deviceID: key)
        }
        let tRunStart = Date()
        let result = try await operation()
        let runMs = Int((Date().timeIntervalSince(tRunStart) * 1000).rounded())
        if waitedMs >= 5 || runMs >= 1000 {
            diagLog?.record(
                component: "mac.session",
                event: "device_session_released",
                trigger: reason,
                durationMs: runMs,
                fields: ["deviceID": key, "waitMs": String(waitedMs), "runMs": String(runMs)]
            )
        }
        return result
    }

    /// Non-blocking snapshot reporting whether a session is currently active before cancellation.
    func isLocked(deviceID: String) -> Bool {
        lockedDevices.contains(deviceID.lowercased())
    }
}

@MainActor
extension SwitchSyncStore {
    /// Returns a redacted hash prefix (at most 12 chars) so diagnostic logs never record full digests.
    nonisolated static func shortHashPrefix(_ hash: String?) -> String {
        guard let hash, !hash.isEmpty else { return "none" }
        return String(hash.prefix(12))
    }

    /// Safely queues a `.bidirectional` follow-up when a one-way `pushOnlyToSwitch` discovers a newer Switch save.
    /// Respects disabled auto-sync and explicit policies and still re-checks game state, user, changes, locks, and conflicts.
    func scheduleBidirectionalRecheckIfAllowed(
        deviceID lowerID: String,
        titleID upper: String,
        host: String,
        switchHash: String?,
        enqueuedConfigGeneration: UInt64,
        context: SwitchAutoSyncContext,
        cloudFolder: URL,
        expectedUserUID: String?
    ) {
        guard allowAutoBidirectionalRecheck,
              autoSyncContextProvider != nil,
              enqueuedConfigGeneration == configGeneration,
              authFailureMessageByID[lowerID] == nil,
              devices.contains(where: { $0.deviceID.lowercased() == lowerID }) else {
            return
        }
        let intent = PendingAutoSyncIntent(
            deviceID: lowerID,
            titleID: upper,
            fallbackHost: host,
            directionPolicy: .bidirectional,
            slot: context.slot,
            localSavePath: context.localSave.standardizedFileURL.path,
            cloudFolderPath: cloudFolder.standardizedFileURL.path,
            expectedUserUID: expectedUserUID,
            enqueuedConfigGeneration: enqueuedConfigGeneration
        )
        let dedupKey = "\(lowerID):\(upper):\(Self.shortHashPrefix(switchHash))"
        if lastRemoteNewerRecheckKey == dedupKey,
           let lastAt = lastRemoteNewerRecheckAt,
           now().timeIntervalSince(lastAt) < wakeSweepCooldownSeconds {
            diagLog.record(
                component: "mac.autosync",
                event: "remote_newer_recheck_skipped_cooldown",
                trigger: "pushOnlyToSwitch",
                fields: ["deviceID": lowerID, "titleID": upper, "switchHash": Self.shortHashPrefix(switchHash)]
            )
            return
        }
        lastRemoteNewerRecheckKey = dedupKey
        lastRemoteNewerRecheckAt = now()
        storePendingBidirectionalIntent(intent)
        diagLog.record(
            component: "mac.autosync",
            event: "remote_newer_recheck_enqueued",
            trigger: "pushOnlyToSwitch",
            fields: ["deviceID": lowerID, "titleID": upper, "switchHash": Self.shortHashPrefix(switchHash)]
        )
        if let online = onlineByID[lowerID], !online.paused, online.runningTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            deferredWakeSweepNeededByDevice.insert(lowerID)
            scheduleDeferredWakeRetry(deviceID: lowerID, after: max(0.05, min(2.0, wakeSyncDebounceSeconds)))
        }
    }

    /// Drains queued intents in idle state after releasing resource locks and schedules bounded follow-up sweeps if pending items remain.
    func completeAutoSyncRound(
        deviceID lowerID: String,
        titleID upper: String,
        context: SwitchAutoSyncContext,
        cloudFile: URL,
        skipRedundantRefresh: Bool
    ) {
        if !skipRedundantRefresh {
            _ = refreshTitle(upper, localSave: context.localSave, cloudFile: cloudFile, slot: context.slot, includeDevice: context.includeDevice)
        }
        flushPendingAutoRelayIfIdle(deviceID: lowerID)
    }

    /// Runs one sync closure under `SwitchDeviceSessionCoordinator` (never call `refreshTitle` inside the closure).
    nonisolated func runSerializedDeviceSession<T: Sendable>(
        deviceID: String,
        reason: String,
        operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await deviceSessionCoordinator.withLock(
            deviceID: deviceID,
            reason: reason,
            diagLog: diagLog
        ) {
            try Task.checkCancellation()
            return try await Task.detached(priority: .userInitiated) {
                try operation()
            }.value
        }
    }

    /// Immediately runs wake sweeps for already-online devices once `cloudEnabledContextsProvider` is mounted.
    package func notifyProvidersReady() {
        guard cloudEnabledContextsProvider != nil else { return }
        for (lowerID, online) in onlineByID {
            guard !online.paused,
                  online.activeTitle == nil,
                  authFailureMessageByID[lowerID] == nil,
                  devices.contains(where: { $0.deviceID.lowercased() == lowerID }) else { continue }
            guard lastWakeSweepGenByDevice[lowerID] != online.generation else { continue }
            guard pendingWakeSyncTasks[lowerID] == nil else { continue }
            guard scheduleAutoPushOnSwitchWake(deviceID: lowerID, item: online) != nil else { continue }
            let ts = now()
            let endpoint = "\(online.host):\(online.tcpPort)"
            deferredWakeSweepNeededByDevice.remove(lowerID)
            lastWakeSweepAtByDevice[lowerID] = ts
            lastWakeSweepGenByDevice[lowerID] = online.generation
            lastWakeSweepEndpointByDevice[lowerID] = endpoint
            lastWakeSweepAttemptByEndpoint["\(lowerID)|\(endpoint)"] = ts
            diagLog.record(
                component: "mac.wake",
                event: "wake_sweep_triggered_after_provider_ready",
                trigger: "provider_ready",
                fields: ["deviceID": lowerID, "gen": String(online.generation)]
            )
        }
    }

    /// Reports whether any auto-sync task is currently active for the device (prevents racing during steady-heartbeat recovery).
    func hasActiveAutoSyncTask(forDeviceID lowerID: String) -> Bool {
        let prefix = lowerID + ":"
        return activeAutoSyncTasks.keys.contains { $0.hasPrefix(prefix) }
    }

    /// CODE-03: Records the exact cloud archive hash handled for `(cloudPath, slot, deviceID)`.
    func recordProcessedCloudVersion(cloudFile: URL, slot: Int, deviceID lowerID: String, cloudHash: String) {
        guard !cloudHash.isEmpty else { return }
        let key = CloudRelayTargetKey(
            cloudPath: cloudFile.standardizedFileURL.path,
            slot: max(1, slot),
            deviceID: lowerID.lowercased()
        )
        processedCloudHashByTarget[key] = cloudHash
    }

    func recordMacBusyDeferred(
        deviceID lowerID: String,
        titleID upper: String,
        host: String,
        policy: SwitchSyncDirectionPolicy,
        context: SwitchAutoSyncContext? = nil,
        enqueuedConfigGeneration: UInt64? = nil
    ) {
        let key = "\(lowerID):\(upper)"
        let targetGen = enqueuedConfigGeneration ?? configGeneration
        let resolvedCtx = context ?? autoSyncContextProvider?(upper)
        let dev = devices.first(where: { $0.deviceID.lowercased() == lowerID })
        let baseIntent = PendingAutoSyncIntent(
            deviceID: lowerID,
            titleID: upper,
            fallbackHost: host,
            directionPolicy: policy,
            slot: resolvedCtx?.slot ?? 1,
            localSavePath: resolvedCtx?.localSave.standardizedFileURL.path ?? "",
            cloudFolderPath: resolvedCtx?.cloudFolder?.standardizedFileURL.path,
            expectedUserUID: dev?.preferredUserUID?.lowercased(),
            enqueuedConfigGeneration: targetGen
        )
        if let existing = pendingMacBusyByKey[key], existing.enqueuedConfigGeneration == targetGen {
            let mergedPolicy: SwitchSyncDirectionPolicy = (existing.directionPolicy == .bidirectional || policy == .bidirectional)
                ? .bidirectional : policy
            pendingMacBusyByKey[key] = PendingAutoSyncIntent(
                deviceID: lowerID, titleID: upper, fallbackHost: host, directionPolicy: mergedPolicy,
                slot: existing.slot,
                localSavePath: existing.localSavePath.isEmpty ? baseIntent.localSavePath : existing.localSavePath,
                cloudFolderPath: existing.cloudFolderPath ?? baseIntent.cloudFolderPath,
                expectedUserUID: existing.expectedUserUID ?? baseIntent.expectedUserUID,
                enqueuedConfigGeneration: targetGen
            )
        } else {
            pendingMacBusyByKey[key] = baseIntent
        }
    }
}
