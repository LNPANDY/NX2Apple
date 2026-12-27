import Foundation
import os
import NXCore
import SwitchSaveSync

/// Passive UDP beacon listener, heartbeat TTL offline detection, and post-game-exit auto-relay sync on Mac.
@MainActor
extension SwitchSyncStore {
    /// Starts event-driven passive UDP 45871 beacon listening and the lightweight 3s in-memory TTL check.
    package func startLiveMonitoring() {
        if beaconListener?.running != true {
            let listener = LanBeaconListener { [weak self] beacon in
                Task { @MainActor [weak self] in
                    guard let self, self.beaconListener?.running == true else { return }
                    self.handleIncomingBeacon(beacon, at: beacon.discoveredAt)
                }
            }
            if listener.start() {
                beaconListener = listener
                switchSyncLog.info("Started passive Switch UDP beacon listener on port \(listener.udpPort)")
            } else {
                switchSyncLog.notice("Passive Switch UDP beacon listener could not bind port \(listener.udpPort); relying on active discovery")
            }
        }
        if presenceTimer == nil {
            let timer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.evaluatePresenceTimeouts()
                }
            }
            timer.tolerance = 0.5
            presenceTimer = timer
        }
    }

    /// Stops passive beacon listening, cloud directory watching, TTL timer, and all queued/active auto-sync tasks (CODE-11).
    package func stopLiveMonitoring() {
        beaconListener?.stop()
        beaconListener = nil
        presenceTimer?.invalidate()
        presenceTimer = nil
        discoverGeneration &+= 1
        if discovering { discovering = false }
        probingOfflineDeviceIDs.removeAll()
        for task in pendingAutoSyncTasks.values {
            task.cancel()
        }
        pendingAutoSyncTasks.removeAll()
        for task in deferredWakeRetryTaskByDevice.values {
            task.cancel()
        }
        deferredWakeRetryTaskByDevice.removeAll()
        pendingAutoSyncPolicyByKey.removeAll()
        pendingAutoSyncIntentByKey.removeAll()
        stopCloudWatchers()
    }

    /// Rebuilds/heals the passive UDP beacon listener on app foreground resume, triggers device manifest sync, and re-probes asynchronously.
    package func handleAppBecameActive() {
        startLiveMonitoring()
        _ = syncPairedDevicesWithCloudIfConfigured(triggerDiscoveryOnImport: true)
        guard !devices.isEmpty, !discovering else { return }
        _ = discoverNow(timeout: 0.8)
    }

    /// Handles one live UDP `NXSYNCB1` beacon (CODE-09: proves reachability only; never clears auth failures or flips cache rows fresh).
    package func handleIncomingBeacon(_ item: DiscoveredSwitch, at timestamp: Date? = nil) {
        let lower = item.deviceID.lowercased()
        let ts = timestamp ?? now()
        if let seen = lastSeenAtByID[lower], ts < seen { return }
        let previous = onlineByID[lower]
        lastSeenAtByID[lower] = ts
        guard !item.hasSameState(as: previous) else {
            if transientResetRetryCountByKey.keys.contains(where: { $0.hasPrefix(lower + ":") }) {
                refreshStaleVisibleRows(for: item)
            }
            return
        }
        var stamped = item
        stamped.discoveredAt = ts
        onlineByID[lower] = stamped

        if let idx = discovered.firstIndex(where: { $0.deviceID.caseInsensitiveCompare(item.deviceID) == .orderedSame }) {
            discovered[idx] = stamped
        } else {
            discovered.append(stamped)
            discovered.sort { $0.deviceID < $1.deviceID }
        }

        if let existing = devices.first(where: { $0.deviceID.lowercased() == lower }) {
            let needsPersist = existing.lastHost != item.host
                || existing.lastPort != item.tcpPort
                || existing.lastGeneration != item.generation
            if needsPersist, let reg = ensureRegistry() {
                do {
                    try reg.updateFromDiscovery(stamped)
                    devices = reg.allDevices()
                } catch {
                    switchSyncLog.error("Failed to persist Switch endpoint: \(error.localizedDescription)")
                }
            }
        }

        updateCachedTitleRows(forOnlineDevice: stamped)
        guard devices.contains(where: { $0.deviceID.lowercased() == lower }) else { return }
        let endpoint = "\(item.host):\(item.tcpPort)"
        let prevEndpoint = lastWakeSweepEndpointByDevice[lower]
        let endpointChanged = (prevEndpoint != nil && prevEndpoint != endpoint)
        // B03: Proceed immediately on real network/hotspot changes while cooling down flaps on the same recent endpoint.
        let lastAtForEndpoint = lastWakeSweepAttemptByEndpoint["\(lower)|\(endpoint)"]
        let endpointRecentlySwept: Bool = {
            guard let lastAtForEndpoint else { return false }
            let dt = ts.timeIntervalSince(lastAtForEndpoint)
            return dt >= 0 && dt < wakeSweepCooldownSeconds
        }()
        if endpointChanged && !endpointRecentlySwept {
            lastWakeSweepAtByDevice.removeValue(forKey: lower)
            lastWakeSweepGenByDevice.removeValue(forKey: lower)
            wakeSweepAbortReasonByDevice.removeValue(forKey: lower)
        }
        diagLog.record(
            component: "mac.presence",
            event: endpointChanged ? "beacon_endpoint_changed" : (previous == nil ? "beacon_online" : "beacon_state_changed"),
            trigger: "udp_beacon",
            fields: [
                "deviceID": lower,
                "gen": String(item.generation),
                "prevGen": previous.map { String($0.generation) } ?? "none",
                "paused": String(item.paused),
                "hasActiveTitle": String(item.activeTitle != nil),
                "endpointChanged": String(endpointChanged)
            ]
        )
        let hadPending = !(pendingAutoRelayIntentsByDevice[lower]?.isEmpty ?? true)
        let didIdleBump = item.hasUnobservedGenerationBump(after: previous)
        observeRunningStateChange(for: stamped)
        guard !item.paused, item.activeTitle == nil, authFailureMessageByID[lower] == nil else { return }
        if previous == nil || didIdleBump || endpointChanged {
            let withinCooldown: Bool = {
                if endpointChanged && !endpointRecentlySwept { return false }
                guard let lastAt = lastWakeSweepAtByDevice[lower] else { return false }
                let elapsed = ts.timeIntervalSince(lastAt)
                return elapsed >= 0 && elapsed < wakeSweepCooldownSeconds
            }()
            if withinCooldown {
                // B03: Do not drop generation_bump inside cooldown; record pending sweep and schedule a bounded retry after cooldown.
                if didIdleBump {
                    deferredWakeSweepNeededByDevice.insert(lower)
                    let elapsed = lastWakeSweepAtByDevice[lower].map { max(0, ts.timeIntervalSince($0)) } ?? 0
                    let remain = max(0.05, wakeSweepCooldownSeconds - elapsed)
                    scheduleDeferredWakeRetry(deviceID: lower, after: remain)
                }
                diagLog.record(
                    component: "mac.wake",
                    event: "wake_sweep_skipped_cooldown",
                    trigger: endpointChanged ? "endpoint_flap" : (previous == nil ? "beacon_online" : "generation_bump"),
                    fields: ["deviceID": lower, "gen": String(item.generation), "deferredRetry": String(didIdleBump)]
                )
            } else {
                // Provider not yet mounted on cold start: do not lock lastWakeSweep* or mark the initial wake sweep complete.
                let targets = activeVisibleTitleIDs.isEmpty ? Set(titleStatuses.keys) : activeVisibleTitleIDs
                let sortedTargets = targets.sorted()
                let scheduleReadOnlyRefresh: () -> Void = { [weak self] in
                    guard let self else { return }
                    // Delay the initial TCP refresh right after game exit or idle gen bump to avoid transient system/Wi-Fi contention.
                    if didIdleBump, self.gameExitSyncDelaySeconds > 0 {
                        let delayNs = UInt64(self.gameExitSyncDelaySeconds * 1_000_000_000)
                        Task { @MainActor [weak self] in
                            try? await Task.sleep(nanoseconds: delayNs)
                            guard !Task.isCancelled,
                                  let self,
                                  let online = self.onlineByID[lower],
                                  !online.paused,
                                  online.activeTitle == nil else { return }
                            self.refreshTrackedTitlesIfContextAvailable(onlyTitles: sortedTargets)
                        }
                    } else {
                        self.refreshTrackedTitlesIfContextAvailable(onlyTitles: sortedTargets)
                    }
                }
                let canScheduleWake = cloudEnabledContextsProvider != nil
                    || pendingAutoRelayIntentsByDevice[lower] != nil
                if !canScheduleWake {
                    deferredWakeSweepNeededByDevice.insert(lower)
                    diagLog.record(
                        component: "mac.wake",
                        event: "wake_sweep_deferred_no_provider",
                        trigger: endpointChanged ? "endpoint_flap" : (previous == nil ? "beacon_online" : "generation_bump"),
                        fields: ["deviceID": lower, "gen": String(item.generation)]
                    )
                    // B-4: Decouple read-only visible/tracked row refresh from cloudEnabledContextsProvider.
                    scheduleReadOnlyRefresh()
                } else if scheduleAutoPushOnSwitchWake(deviceID: lower, item: stamped) != nil {
                    deferredWakeSweepNeededByDevice.remove(lower)
                    lastWakeSweepAtByDevice[lower] = ts
                    lastWakeSweepGenByDevice[lower] = item.generation
                    lastWakeSweepEndpointByDevice[lower] = endpoint
                    lastWakeSweepAttemptByEndpoint["\(lower)|\(endpoint)"] = ts
                    scheduleReadOnlyRefresh()
                } else {
                    deferredWakeSweepNeededByDevice.insert(lower)
                    scheduleReadOnlyRefresh()
                }
            }
        } else if previous?.activeTitle == nil && hadPending {
            // On a steady heartbeat with pending game-exit bidirectional intent, recover safely respecting cooldown and retry caps.
            if pendingWakeSyncTasks[lower] == nil,
               deferredWakeRetryTaskByDevice[lower] == nil,
               !hasActiveAutoSyncTask(forDeviceID: lower) {
                let elapsed = lastWakeSweepAtByDevice[lower].map { max(0, ts.timeIntervalSince($0)) } ?? wakeSweepCooldownSeconds
                let used = deferredWakeRetryCountByDevice[lower] ?? 0
                if used < maxDeferredWakeRetries {
                    deferredWakeSweepNeededByDevice.insert(lower)
                    let delay = elapsed < wakeSweepCooldownSeconds ? max(0.05, wakeSweepCooldownSeconds - elapsed) : 0.05
                    diagLog.record(
                        component: "mac.wake",
                        event: "wake_pending_recovery_scheduled",
                        trigger: "steady_heartbeat",
                        fields: ["deviceID": lower, "gen": String(item.generation), "delayMs": String(Int((delay * 1000).rounded())), "attempt": String(used + 1)]
                    )
                    scheduleDeferredWakeRetry(deviceID: lower, after: delay)
                }
            }
        } else if previous?.activeTitle == nil && !hadPending {
            refreshStaleVisibleRows(for: item, at: ts)
        }
    }

    private func refreshStaleVisibleRows(for item: DiscoveredSwitch, at timestamp: Date? = nil) {
        let lower = item.deviceID.lowercased()
        guard item.activeTitle == nil, !item.paused, authFailureMessageByID[lower] == nil else { return }
        // B03: Apply cooldown backoff to stale-row refreshes during brief dark-wake intervals to avoid repeated library TCP timeouts.
        let ts = timestamp ?? now()
        if let lastAt = lastWakeSweepAtByDevice[lower] {
            let elapsed = ts.timeIntervalSince(lastAt)
            if elapsed >= 0 && elapsed < wakeSweepCooldownSeconds && wakeSweepAbortReasonByDevice[lower] != nil {
                diagLog.record(
                    component: "mac.wake",
                    event: "stale_refresh_skipped_cooldown",
                    trigger: "udp_beacon",
                    fields: ["deviceID": lower, "gen": String(item.generation)]
                )
                return
            }
        }
        let targets = activeVisibleTitleIDs.filter { title in
            inFlightReadRefreshByTitle[title] == nil && titleStatuses[title]?.contains {
                $0.deviceID.lowercased() == lower && !$0.authFailed && !$0.isFreshQuery
            } == true
        }
        refreshTrackedTitlesIfContextAvailable(onlyTitles: targets.sorted())
    }

    /// Checks whether online device heartbeats exceeded TTL (default 11s), marking offline if a lightweight unicast probe gets no reply.
    /// Devices with active traffic (`isBusy(deviceID:)`) are not marked offline for missing passive beacons.
    package func evaluatePresenceTimeouts(at currentDate: Date? = nil, probeBeforeOffline: Bool = true) {
        let current = currentDate ?? now()
        let expiredIDs: [(lowerID: String, host: String?)] = onlineByID.compactMap { lowerID, item in
            if isBusy(deviceID: lowerID) { return nil }
            let seen = lastSeenAtByID[lowerID] ?? item.discoveredAt
            guard current.timeIntervalSince(seen) > beaconTTL else { return nil }
            return (lowerID, item.host.isEmpty ? nil : item.host)
        }
        guard !expiredIDs.isEmpty else { return }

        for entry in expiredIDs {
            guard probeBeforeOffline, let host = entry.host else {
                markDeviceOffline(deviceID: entry.lowerID)
                continue
            }
            guard probingOfflineDeviceIDs.insert(entry.lowerID).inserted else { continue }
            let transport = self.transport
            let lowerID = entry.lowerID
            Task { @MainActor [weak self] in
                let found = await Task.detached(priority: .utility) {
                    transport.discover(knownHosts: [host], timeout: 0.5)
                }.value
                guard let self, self.probingOfflineDeviceIDs.remove(lowerID) != nil else { return }
                for item in found {
                    self.handleIncomingBeacon(item, at: item.discoveredAt)
                }
                if found.contains(where: { $0.deviceID.lowercased() == lowerID }) {
                    return
                } else if let latestSeen = self.lastSeenAtByID[lowerID],
                          self.now().timeIntervalSince(latestSeen) <= self.beaconTTL {
                    return
                } else {
                    self.markDeviceOffline(deviceID: lowerID)
                }
            }
        }
    }

    /// R2-03: Freezes a complete auto-sync intent snapshot bound to the current slot, path, UID, and config generation.
    func captureAutoSyncIntent(
        deviceID lowerID: String,
        titleID: String,
        host: String,
        policy: SwitchSyncDirectionPolicy,
        enqueuedConfigGeneration: UInt64? = nil
    ) -> PendingAutoSyncIntent {
        let upper = titleID.uppercased()
        let ctx = autoSyncContextProvider?(upper)
        let dev = devices.first(where: { $0.deviceID.lowercased() == lowerID })
        return PendingAutoSyncIntent(
            deviceID: lowerID,
            titleID: upper,
            fallbackHost: host.isEmpty ? (dev?.lastHost ?? "") : host,
            directionPolicy: policy,
            slot: ctx?.slot ?? 1,
            localSavePath: ctx?.localSave.standardizedFileURL.path ?? "",
            cloudFolderPath: ctx?.cloudFolder?.standardizedFileURL.path,
            expectedUserUID: dev?.preferredUserUID?.lowercased(),
            enqueuedConfigGeneration: enqueuedConfigGeneration ?? configGeneration
        )
    }

    func storePendingBidirectionalIntent(_ intent: PendingAutoSyncIntent) {
        let lower = intent.deviceID.lowercased()
        let upper = intent.titleID.uppercased()
        var byTitle = pendingAutoRelayIntentsByDevice[lower] ?? [:]
        byTitle[upper] = intent
        pendingAutoRelayIntentsByDevice[lower] = byTitle
    }

    /// Immediately marks a device offline and updates all cached game detail rows.
    /// CODE-04 + R2-03: Retains pending game-exit bidirectional intents across disconnects and re-validates generation on reconnect.
    package func markDeviceOffline(deviceID: String) {
        let lower = deviceID.lowercased()
        let hadOnline = (onlineByID[lower] != nil)
        let lastHost = onlineByID[lower]?.host ?? devices.first(where: { $0.deviceID.lowercased() == lower })?.lastHost ?? ""
        onlineByID.removeValue(forKey: lower)
        lastSeenAtByID.removeValue(forKey: lower)
        if hadOnline {
            diagLog.record(
                component: "mac.presence",
                event: "device_offline",
                trigger: "offline_transition",
                fields: ["deviceID": lower]
            )
        }
        if let prevRunning = lastRunningTitleByID.removeValue(forKey: lower), !prevRunning.isEmpty {
            let intent = captureAutoSyncIntent(deviceID: lower, titleID: prevRunning, host: lastHost, policy: .bidirectional)
            storePendingBidirectionalIntent(intent)
        }
        pendingAutoPushTitlesByDevice.removeValue(forKey: lower)
        cancelPendingAutoSyncs(forDeviceID: lower, preserveBidirectional: true)

        for titleID in Array(titleStatuses.keys) {
            guard var rows = titleStatuses[titleID] else { continue }
            var changed = false
            for idx in rows.indices where rows[idx].deviceID.lowercased() == lower {
                if rows[idx].isOnline || rows[idx].isGameBusy || rows[idx].isPaused || !rows[idx].isFromOfflineCache || rows[idx].isFreshQuery {
                    rows[idx].isOnline = false
                    rows[idx].isGameBusy = false
                    rows[idx].isPaused = false
                    rows[idx].runningTitle = ""
                    rows[idx].isFromOfflineCache = true
                    rows[idx].isFreshQuery = false
                    if !rows[idx].authFailed {
                        rows[idx].errorMessage = nil
                    }
                    changed = true
                }
            }
            if changed {
                titleStatuses[titleID] = rows
            }
        }
    }

    /// CODE-09: Beacons carry reachability and running state only; never clear `authFailed` or flip cached rows to writable fresh state.
    func updateCachedTitleRows(forOnlineDevice item: DiscoveredSwitch) {
        let lower = item.deviceID.lowercased()
        let busy = !item.runningTitle.isEmpty
        let hasAuthFailure = authFailureMessageByID[lower] != nil
        for titleID in Array(titleStatuses.keys) {
            guard var rows = titleStatuses[titleID] else { continue }
            var changed = false
            for idx in rows.indices where rows[idx].deviceID.lowercased() == lower {
                if !rows[idx].isOnline || rows[idx].isGameBusy != busy || rows[idx].isPaused != item.paused || rows[idx].runningTitle != item.runningTitle || rows[idx].host != item.host || rows[idx].port != item.tcpPort || (hasAuthFailure && !rows[idx].authFailed) {
                    rows[idx].isOnline = true
                    rows[idx].isGameBusy = busy
                    rows[idx].isPaused = item.paused
                    rows[idx].runningTitle = item.runningTitle
                    rows[idx].host = item.host
                    rows[idx].port = item.tcpPort
                    if hasAuthFailure {
                        rows[idx].authFailed = true
                        rows[idx].authFailureReason = authFailureReasonByID[lower]
                        rows[idx].errorMessage = authFailureMessageByID[lower]
                        rows[idx].isFromOfflineCache = true
                        rows[idx].isFreshQuery = false
                    }
                    // Never flip isFromOfflineCache to false or isFreshQuery to true on a beacon alone.
                    changed = true
                }
            }
            if changed {
                titleStatuses[titleID] = rows
            }
        }
    }

    /// Tracks foreground running games per paired Switch and schedules debounced auto-relay to iCloud on running -> exited transitions.
    func observeRunningStateChange(for item: DiscoveredSwitch) {
        let lower = item.deviceID.lowercased()
        let currentRunning = item.runningTitle.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let previousRunning = lastRunningTitleByID[lower] ?? ""
        lastRunningTitleByID[lower] = currentRunning

        if item.paused || !currentRunning.isEmpty {
            pendingWakeSyncTasks.removeValue(forKey: lower)?.cancel()
        }
        if !currentRunning.isEmpty {
            lastPlayedByID[lower] = currentRunning
            let pendingKey = "\(lower):\(currentRunning)"
            if let existing = pendingAutoSyncTasks.removeValue(forKey: pendingKey) {
                existing.cancel()
            }
            pendingAutoSyncPolicyByKey.removeValue(forKey: pendingKey)
            pendingAutoSyncIntentByKey.removeValue(forKey: pendingKey)
            pendingAutoRelayIntentsByDevice[lower]?.removeValue(forKey: currentRunning)
            pendingAutoPushTitlesByDevice[lower]?.remove(currentRunning)
        }

        guard devices.contains(where: { $0.deviceID.lowercased() == lower }) else {
            return
        }

        if !previousRunning.isEmpty && currentRunning != previousRunning {
            let intent = captureAutoSyncIntent(deviceID: lower, titleID: previousRunning, host: item.host, policy: .bidirectional)
            storePendingBidirectionalIntent(intent)
        }

        if currentRunning.isEmpty, !item.paused {
            let exitedGame = !previousRunning.isEmpty
            flushPendingAutoRelayIfIdle(deviceID: lower, fromGameExit: exitedGame)
        }
    }

    func cancelPendingAutoSyncs(forDeviceID lowerID: String, preserveBidirectional: Bool = true) {
        let prefix = lowerID + ":"
        for key in Array(pendingAutoSyncTasks.keys) where key.hasPrefix(prefix) {
            pendingAutoSyncTasks.removeValue(forKey: key)?.cancel()
            let policy = pendingAutoSyncPolicyByKey.removeValue(forKey: key)
            let savedIntent = pendingAutoSyncIntentByKey.removeValue(forKey: key)
            if preserveBidirectional, policy == .bidirectional {
                let title = String(key.dropFirst(prefix.count))
                if !title.isEmpty {
                    let host = savedIntent?.fallbackHost ?? onlineByID[lowerID]?.host ?? devices.first(where: { $0.deviceID.lowercased() == lowerID })?.lastHost ?? ""
                    let intent = savedIntent ?? captureAutoSyncIntent(deviceID: lowerID, titleID: title, host: host, policy: .bidirectional)
                    storePendingBidirectionalIntent(intent)
                }
            }
        }
        for key in Array(pendingAutoSyncRetryTasks.keys) where key.hasPrefix(prefix) {
            pendingAutoSyncRetryTasks.removeValue(forKey: key)?.cancel()
            autoSyncTransientRetryCountByKey.removeValue(forKey: key)
            if let retryIntent = pendingAutoSyncRetryIntentByKey.removeValue(forKey: key),
               preserveBidirectional,
               retryIntent.directionPolicy == .bidirectional {
                storePendingBidirectionalIntent(retryIntent)
            }
        }
        pendingWakeSyncTasks.removeValue(forKey: lowerID)?.cancel()
    }

    /// CODE-04 + R2-03: Ensures `.bidirectional` strictly outranks `.pushOnlyToSwitch` for the same key and binds the intent snapshot.
    @discardableResult
    func scheduleAutoRelaySyncAfterGameExit(
        deviceID lowerID: String,
        titleID: String,
        host: String,
        directionPolicy: SwitchSyncDirectionPolicy = .bidirectional,
        enqueuedConfigGeneration: UInt64? = nil,
        frozenIntent: PendingAutoSyncIntent? = nil,
        debounceOverride: TimeInterval? = nil
    ) -> Task<Void, Never> {
        let upper = titleID.uppercased()
        let taskKey = "\(lowerID):\(upper)"

        if let existingTask = pendingAutoSyncTasks[taskKey],
           let existingPolicy = pendingAutoSyncPolicyByKey[taskKey],
           existingPolicy == .bidirectional,
           directionPolicy == .pushOnlyToSwitch {
            // Do not let a later pushOnly cancel or downgrade an already-pending bidirectional task.
            return existingTask
        }

        pendingAutoSyncTasks.removeValue(forKey: taskKey)?.cancel()
        pendingAutoSyncPolicyByKey[taskKey] = directionPolicy
        let defaultDebounce = directionPolicy == .pushOnlyToSwitch ? wakeSyncDebounceSeconds : autoSyncDebounceSeconds
        let debounce = max(0, debounceOverride ?? defaultDebounce)
        let intent = frozenIntent ?? captureAutoSyncIntent(
            deviceID: lowerID,
            titleID: upper,
            host: host,
            policy: directionPolicy,
            enqueuedConfigGeneration: enqueuedConfigGeneration
        )
        pendingAutoSyncIntentByKey[taskKey] = intent
        let targetConfigGen = intent.enqueuedConfigGeneration

        let task = Task { @MainActor [weak self] in
            if debounce > 0 {
                try? await Task.sleep(nanoseconds: UInt64(debounce * 1_000_000_000))
            }
            guard !Task.isCancelled, let self else { return }
            self.pendingAutoSyncTasks.removeValue(forKey: taskKey)
            self.pendingAutoSyncPolicyByKey.removeValue(forKey: taskKey)
            self.pendingAutoSyncIntentByKey.removeValue(forKey: taskKey)
            await self.performAutoSync(
                deviceID: lowerID,
                titleID: upper,
                fallbackHost: host,
                directionPolicy: directionPolicy,
                enqueuedConfigGeneration: targetConfigGen,
                expectedIntent: intent
            )
        }
        pendingAutoSyncTasks[taskKey] = task
        return task
    }

    // MARK: - One-click DBI MTP deployment, read-only key sync, and ZIP fallback export (CODE-12: exact Result, block delete while deploying)

    func flushPendingAutoRelayIfIdle(deviceID lowerID: String, fromGameExit: Bool = false) {
        guard let online = onlineByID[lowerID],
              online.runningTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !online.paused else {
            return
        }
        let pendingRelayMap = pendingAutoRelayIntentsByDevice.removeValue(forKey: lowerID) ?? [:]
        let pendingRelayTitles = Set(pendingRelayMap.keys)
        // Add a short delay for the first post-game-exit auto-sync to avoid transient Wi-Fi contention; manual sync and heartbeats are unaffected.
        let relayDebounce = fromGameExit ? max(autoSyncDebounceSeconds, gameExitSyncDelaySeconds) : nil
        for tid in pendingRelayTitles.sorted() {
            guard let intent = pendingRelayMap[tid] else { continue }
            guard intent.enqueuedConfigGeneration == configGeneration else { continue }
            scheduleAutoRelaySyncAfterGameExit(
                deviceID: lowerID,
                titleID: tid,
                host: online.host,
                directionPolicy: .bidirectional,
                enqueuedConfigGeneration: intent.enqueuedConfigGeneration,
                frozenIntent: intent,
                debounceOverride: relayDebounce
            )
        }
        let pendingPush = (pendingAutoPushTitlesByDevice.removeValue(forKey: lowerID) ?? []).subtracting(pendingRelayTitles)
        for tid in pendingPush.sorted() {
            scheduleAutoRelaySyncAfterGameExit(deviceID: lowerID, titleID: tid, host: online.host, directionPolicy: .pushOnlyToSwitch)
        }
    }

    @discardableResult
    package func syncLinkKeyFromSwitchViaMTP(deviceID: String) -> Task<Result<SwitchDeviceRecord, Error>, Never> {
        let lower = deviceID.lowercased()
        guard let existing = devices.first(where: { $0.deviceID.lowercased() == lower }) else {
            return Task { .failure(SwitchBridgeFailure.missingHostOrKey) }
        }
        deploying = true
        deployingDeviceID = lower
        lastDeployMessage = nil
        let factory = self.mtpTransportFactory
        let rootDir = self.rootDirectory
        return Task { @MainActor [weak self] in
            let res: Result<SwitchDeviceRecord, Error> = await Task.detached(priority: .userInitiated) {
                Result {
                    let transport = factory()
                    let syncedKeyHex = try SwitchDeployer.readLinkKeyViaMTP(expectedDeviceID: existing.deviceID, transport: transport)
                    let reg = try SwitchDeviceRegistry(rootDirectory: rootDir)
                    return try reg.updateLinkKey(syncedKeyHex, forDeviceID: existing.deviceID)
                }
            }.value
            guard let self else { return res }
            self.deploying = false
            self.deployingDeviceID = nil
            switch res {
            case .success(let updated):
                if let reg = self.ensureRegistry() {
                    self.devices = reg.allDevices()
                }
                self.authGenerationByDevice[lower] = (self.authGenerationByDevice[lower] ?? 0) &+ 1
                self.authFailureMessageByID.removeValue(forKey: lower)
                self.authFailureReasonByID.removeValue(forKey: lower)
                self.lastDeployMessage = (
                    String(format: self.localizer.t("switchSync.syncKeyDone"), updated.deviceName),
                    true
                )
                _ = self.syncPairedDevicesWithCloudIfConfigured(triggerDiscoveryOnImport: false)
                self.refreshTrackedTitlesIfContextAvailable()
            case .failure(let err):
                self.lastDeployMessage = (self.describeError(err), false)
            }
            return res
        }
    }

    @discardableResult
    package func deployViaMTP(options: SwitchDeployOptions) -> Task<Result<SwitchDeployReport, Error>, Never> {
        deploying = true
        deployingDeviceID = options.deviceID?.lowercased()
        lastDeployMessage = nil
        let factory = self.mtpTransportFactory
        return Task { @MainActor [weak self] in
            let res: Result<SwitchDeployReport, Error> = await Task.detached(priority: .userInitiated) {
                Result {
                    let transport = factory()
                    return try SwitchDeployer.deployViaMTP(options: options, transport: transport)
                }
            }.value
            guard let self else { return res }
            self.deploying = false
            self.deployingDeviceID = nil
            switch res {
            case .success(let report):
                var msg = String(format: self.localizer.t("switchSync.deploy.done"), report.writtenPaths.count)
                if !report.skippedPaths.isEmpty {
                    msg += " " + self.localizer.t("switchSync.deploy.skippedExisting")
                }
                if report.missingUltrahandPackageHint {
                    msg += " " + self.localizer.t("switchSync.deploy.ultrahandMissingHint")
                }
                self.lastDeployMessage = (msg, true)
            case .failure(let err):
                self.lastDeployMessage = (self.describeError(err), false)
            }
            return res
        }
    }

    @discardableResult
    package func exportDeployZip(options: SwitchDeployOptions, to zipURL: URL) -> Task<Result<[String], Error>, Never> {
        deploying = true
        deployingDeviceID = options.deviceID?.lowercased()
        lastDeployMessage = nil
        return Task { @MainActor [weak self] in
            let res: Result<[String], Error> = await Task.detached(priority: .userInitiated) {
                Result { try SwitchDeployer.exportDeploymentZip(options: options, to: zipURL) }
            }.value
            guard let self else { return res }
            self.deploying = false
            self.deployingDeviceID = nil
            switch res {
            case .success(let files):
                self.lastDeployMessage = (
                    String(format: self.localizer.t("switchSync.deploy.zipDonePendingVerify"), files.count, zipURL.lastPathComponent),
                    true
                )
            case .failure(let err):
                self.lastDeployMessage = (self.describeError(err), false)
            }
            return res
        }
    }

    private func refreshTrackedTitlesIfContextAvailable(onlyTitles: [String]? = nil) {
        let targets = onlyTitles ?? (activeVisibleTitleIDs.isEmpty ? Array(titleStatuses.keys) : Array(activeVisibleTitleIDs))
        for titleID in targets {
            guard let ctx = autoSyncContextProvider?(titleID) else { continue }
            let cloudFile = ctx.cloudFolder.map {
                SwitchDeviceRegistry.cloudArchiveURL(in: $0, titleID: titleID, slot: ctx.slot)
            }
            _ = refreshTitle(
                titleID,
                localSave: ctx.localSave,
                cloudFile: cloudFile,
                slot: ctx.slot,
                includeDevice: ctx.includeDevice,
                coalesceIfInFlight: true
            )
        }
    }

    nonisolated static func isOfflineTransportError(_ error: Error) -> Bool {
        if let syncErr = error as? SwitchSyncError { return syncErr.isTransportFailure }
        if let bridge = error as? SwitchBridgeFailure, case .missingHostOrKey = bridge {
            return true
        }
        return false
    }

    nonisolated package static func formatError(_ error: Error, localizer: Localizer) -> String {
        if let bridge = error as? SwitchBridgeFailure {
            switch bridge {
            case .gameRunningOnMac: return localizer.t("switchSync.errMacBusy")
            case .gameRunningOnSwitch: return localizer.t("switchSync.errSwitchBusy")
            case .pendingPullJournal: return localizer.t("cloud.sync.pendingPull")
            case .saveLocked: return localizer.t("switchSync.errLocked")
            case .missingHostOrKey: return localizer.t("switchSync.errNoHostOrKey")
            case .emptyLocalSave: return localizer.t("saves.noMacSave")
            case .switchSaveNotFound: return localizer.t("switchSync.errNotFound")
            case .conflict: return localizer.t("switchSync.errConflict")
            case .authorizationStale: return localizer.t("switchSync.errAuthorizationStale")
            case .deviceNotReady(let msg): return msg
            case .corruptArchive: return localizer.t("switchSync.errCorrupt")
            case .ioFailed(let s): return s
            }
        }
        if let syncErr = error as? SwitchSyncError {
            if let reason = syncErr.authFailureReason {
                switch reason {
                case .deviceIDMismatch: return localizer.t("switchSync.errAuthDeviceMismatch")
                case .missingLinkKey: return localizer.t("switchSync.errAuthMissingKey")
                case .keyMismatch, .serverProofMismatch: return localizer.t("switchSync.errAuthKeyMismatch")
                }
            }
            switch syncErr {
            case .unauthorized, .serverAuthenticationFailed: return localizer.t("switchSync.errAuthKeyMismatch")
            case .gameBusy: return localizer.t("switchSync.errSwitchBusy")
            case .paused: return localizer.t("switchSync.errPaused")
            case .quotaExceeded: return localizer.t("switchSync.errQuota")
            case .hashMismatch: return localizer.t("switchSync.errConflict")
            case .authorizationStale: return localizer.t("switchSync.errAuthorizationStale")
            case .notFound: return localizer.t("switchSync.errNotFound")
            case .corruptArchive: return localizer.t("switchSync.errCorrupt")
            default: return String(format: localizer.t("saves.failed"), "\(syncErr)")
            }
        }
        if let dep = error as? SwitchDeployFailure {
            switch dep {
            case .invalidLinkKey: return localizer.t("switchSync.errInvalidKey")
            case .missingSysmoduleNSP: return localizer.t("switchSync.deploy.missingNsp")
            case .mtpLibraryUnavailable: return localizer.t("switchSync.deploy.noOpenMTP")
            case .targetIdentityMismatch(let expected, let found):
                return String(format: localizer.t("switchSync.deploy.identityMismatch"), String(found.suffix(4)).uppercased(), String(expected.suffix(4)).uppercased())
            case .targetAlreadyProvisioned(let existing):
                let tag = existing.map { String($0.suffix(4)).uppercased() } ?? "----"
                return String(format: localizer.t("switchSync.deploy.alreadyProvisioned"), tag)
            case .targetNotProvisioned(let expected):
                return String(format: localizer.t("switchSync.deploy.notProvisioned"), String(expected.suffix(4)).uppercased())
            case .mtpConnectionFailed(let m), .mtpOperationFailed(let m), .exportFailed(let m): return m
            }
        }
        return error.localizedDescription
    }
}
